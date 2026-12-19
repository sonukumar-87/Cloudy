import AppKit
import AssistantCore
import AssistantControl
import Observation

/// Each background window is bound to its own independently chosen planner.
/// MCP clients use the same window operations, never the app's model keys.
@MainActor @Observable final class AgentHub {
    let activity = RecentWork()
    let codexAccess = CodexAvailability()
    let profiles:AgentProfiles
    let store:SettingsStore
    let owner:UUID
    var openPanel=0
    @ObservationIgnored var onPinLost:(()->Void)?
    var pinned:WindowWorkspace.Choice? {
        didSet {
            if let oldValue,oldValue != pinned {onPinLost?()}
        }
    }
    // An automatic job is a voice-control target, never a permanent pin. A
    // second, unrelated request must not replace a running background task.
    private(set) weak var latestAutomatic:WindowAgent?
    var controlledTask:WindowAgent? {
        if pinned != nil {return pinnedTask}
        // Newest first. Completing a task restores the previous live owner,
        // without making it the newest result shown in the composer.
        return tasks.first { $0.active && $0.automatic }
    }
    @ObservationIgnored var foregroundPID:()->pid_t? = {NSWorkspace.shared.frontmostApplication?.processIdentifier}
    @ObservationIgnored var runningApps:()->[(pid:pid_t,name:String)] = {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, !app.isTerminated, !app.isHidden,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  let name=app.localizedName else {return nil}
            return (app.processIdentifier,name)
        }
    }
    @ObservationIgnored var openBackgroundTab:(@MainActor (NativeShortcut.Host,pid_t) async throws ->MacActions.Result)?
    @ObservationIgnored var findTarget:@MainActor (WindowDispatch) async throws -> WindowWorkspace.Choice = {request in
        try await request.resolve()
    }

    @discardableResult func submitAutomatic(_ goal:String,to target:WindowWorkspace.Choice) throws -> WindowAgent {
        let job=try submit(goal,to:target,using:profiles.selectedID,automatic:true)
        MicTrace.shared.event("background_started",running)
        return job
    }
    private(set) var tasks:[WindowAgent]=[]
    @ObservationIgnored private var bridge:AgentBridge?
    private(set) var mcpIssue:MCPIssue? = InstallLocations.packaged ? .checking : nil
    @ObservationIgnored private var checkingMCP=false
    @ObservationIgnored private var exitObserver:NSObjectProtocol?
    @ObservationIgnored private let directory:URL
    @ObservationIgnored private let factory:(WindowWorkspace.Choice)->any WindowSurface
    var onChange:()->Void={}
    // Revoke dependent work synchronously, before completion waiters resume.
    // A nil ID stops all window work, including target resolution.
    @ObservationIgnored var onWindowStop:((UUID?)->Void)?
    // The main bar and Settings can both launch work in the pinned window.
    // The hub owns completion so callers cannot omit or duplicate delivery.
    @ObservationIgnored var onPinnedFinish:((WindowAgent)->Void)?
    var running:Int {tasks.filter(\.active).count}
    private(set) var watchMotion:Bool
    var route:AgentRoute {AgentRoute(store:store,profiles:profiles,custom:profiles.selected)}
    var selectedName:String {profiles.selected?.name ?? "OpenAI"}
    var destination:String {
        if let pinned {return "Window · "+pinned.name}
        return selectedName
    }

    init(store:SettingsStore,directory:URL?=nil,profiles:AgentProfiles?=nil,
         factory:@escaping (WindowWorkspace.Choice)->any WindowSurface = {WindowMenuSurface($0)}) {
        self.store=store
        owner=store.profile
        self.profiles=profiles ?? AgentProfiles(owner:store.profile)
        self.factory=factory
        let parent=Bundle.main.bundleURL.deletingLastPathComponent()
        let root=parent.lastPathComponent=="Build" && !InstallLocations.packaged ? parent :
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Cloudy")
        self.directory=directory ?? root.appendingPathComponent("AgentSessions")
        watchMotion=UserDefaults.standard.bool(forKey:"Cloudy.motionContext."+store.profile.uuidString)
        self.profiles.speechSettings = store
        let applicationKey=NSWorkspace.applicationUserInfoKey
        exitObserver=NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didTerminateApplicationNotification,object:nil,queue:.main
        ) { [weak self] note in
            guard let app=note.userInfo?[applicationKey] as? NSRunningApplication else {return}
            let pid=app.processIdentifier, bundle=app.bundleIdentifier, launched=app.launchDate
            MainActor.assumeIsolated {
                self?.processDidExit(pid:pid,bundle:bundle,launched:launched)
            }
        }
    }

    isolated deinit {
        if let exitObserver {NSWorkspace.shared.notificationCenter.removeObserver(exitObserver)}
    }

    func processDidExit(pid:pid_t,bundle:String?,launched:Date?,
                        isRunning:(pid_t)->Bool = {NSRunningApplication(processIdentifier:$0)?.isTerminated == false}) {
        guard pid>0 else {return}
        func matches(_ target:WindowWorkspace.Choice)->Bool {
            guard target.pid==pid else {return false}
            // A delayed exit can arrive after the same app has reused the PID.
            // Choice equality includes the bundle and launch date saved by the picker.
            // If the notification lacks metadata, never retire a live PID on that evidence alone.
            guard let bundle,let launched else {return !isRunning(pid)}
            return target == .init(id:target.id,pid:pid,name:target.name,bundle:bundle,launched:launched)
        }
        if let pinned,matches(pinned) {self.pinned=nil}
        tasks.first(where:{$0.active && matches($0.target)})?.finish(false,"The app quit.")
    }

    func motion(_ enabled:Bool) {
        watchMotion=enabled
        UserDefaults.standard.set(enabled,forKey:"Cloudy.motionContext."+owner.uuidString)
    }
    func active(for target:WindowWorkspace.Choice)->WindowAgent? {
        tasks.first {$0.active && $0.target.pid==target.pid}
    }
    var pinnedTask:WindowAgent? {
        guard let pinned,let item=active(for:pinned),item.target==pinned,!item.external else {return nil}
        return item
    }

    func checkedRoute(using id:UUID?) throws -> AgentRoute {
        let profile=profiles.entries.first {$0.id==id}
        guard id==nil || profile != nil else {throw WindowPlanError.missing}
        let route=AgentRoute(store:store,profiles:profiles,custom:profile)
        try route.checkDispatch()
        return route
    }

    var restrictedMode:Bool {["Guide","Private"].contains(store.value("workMode"))}
    func permits(_ target:WindowWorkspace.Choice)->Bool {
        !restrictedMode || (store.value("workMode")=="Private" && target==pinned)
    }
    func redirect(_ goal:String,to job:WindowAgent) throws {
        guard permits(job.target) else {throw WindowPlanError.revised}
        _ = try checkedRoute(using:job.profileID)
        guard job.redirect(goal) else {throw WindowPlanError.invalid}
        activity.redirectWindow(job.id,action:RecentAction.goal(job.request))
    }

    func submit(_ goal:String,to target:WindowWorkspace.Choice,using id:UUID?,automatic:Bool=false) throws -> WindowAgent {
        guard permits(target) else {throw WindowPlanError.revised}
        let request=goal.trimmingCharacters(in:.whitespacesAndNewlines)
        guard store.profile==owner,!request.isEmpty,request.utf8.count<=8192,LogRedactor.clean(request)==request else {
            throw WindowPlanError.invalid
        }
        let route=try checkedRoute(using:id)
        let job=try attach(target,name:route.title,profile:id,external:false,vision:route.vision,
                           automatic:automatic,smartBinding:route.smartHelper != nil,action:RecentAction.goal(request))
        job.run(request) { text,instructions,image in
            try await route.runWindow(text,instructions:instructions,image:image)
        }
        return job
    }
    nonisolated enum MCPIssue:String,LocalizedError,Sendable {
        case checking = "Checking Python for MCP…"
        case tools = "MCP needs Python 3.9 or later from Apple’s Command Line Tools or Xcode. Check that the tools are installed and selected, then try again."
        case adapter = "Cloudy’s MCP adapter is missing. Check your copy of Cloudy."
        var errorDescription:String? {rawValue}
    }

    func checkMCP(_ probe:@escaping @Sendable () -> MCPIssue? = { AgentHub.mcpPreflight() }) async {
        guard !checkingMCP else {return}
        checkingMCP=true
        mcpIssue = .checking
        mcpIssue=await Task.detached(priority:.userInitiated) {probe()}.value
        checkingMCP=false
    }

    // Both single and grouped clients use /usr/bin/python3. That shim can
    // prompt to install tools, so probe the selected interpreter directly.
    nonisolated static func mcpPreflight(
        adapter:URL? = Bundle.main.url(forResource:"cloudy-mcp",withExtension:nil),
        executable:(String)->Bool = FileManager.default.isExecutableFile(atPath:),
        run:(String,[String])->String? = toolOutput
    ) -> MCPIssue? {
        guard let adapter,FileManager.default.isReadableFile(atPath:adapter.path) else {return .adapter}
        guard executable("/usr/bin/python3"),
              let developer=run("/usr/bin/xcode-select",["--print-path"])?.trimmingCharacters(in:.whitespacesAndNewlines),
              developer.hasPrefix("/"),developer != "/" else {return .tools}
        let python=URL(fileURLWithPath:developer,isDirectory:true).appendingPathComponent("usr/bin/python3",isDirectory:false).path
        let check="""
        import ctypes, socket, sys
        ctypes.CDLL(None).getpeereid
        print(sys.version_info >= (3, 9))
        """
        guard executable(python),run(python,["-I","-B","-c",check]) == "True\n" else {return .tools}
        return nil
    }

    func share(_ target:WindowWorkspace.Choice) throws -> WindowAgent {
        guard !restrictedMode else {throw WindowPlanError.revised}
        guard store.profile==owner,active(for:target)==nil else {throw WindowPlanError.inUse}
        guard running<4 else {throw WindowPlanError.capacity}
        if let mcpIssue {throw mcpIssue}
        if bridge==nil {
            bridge=try AgentBridge(directory:directory) { [weak self] request in
                guard let self, self.owner==self.store.profile,
                      let agent=self.tasks.first(where:{$0.id==request.arguments.workspace && $0.external && $0.active})
                else {return .failed}
                return await agent.call(request)
            }
        }
        let job=try attach(target,name:"MCP",profile:nil,external:true,vision:true)
        if sharedWindows.count==2 {
            // Warm the lazy lookup while the user reviews the group, outside SwiftUI rendering.
            DispatchQueue.global(qos:.utility).async { _=AgentHub.nodePath }
        }
        return job
    }

    private func attach(_ target:WindowWorkspace.Choice,name:String,profile:UUID?,external:Bool,vision:Bool,
                        automatic:Bool=false,smartBinding:Bool=false,action:RecentAction?=nil) throws -> WindowAgent {
        guard active(for:target)==nil else {throw WindowPlanError.inUse}
        guard running<4 else {throw WindowPlanError.capacity}
        let surface=factory(target)
        if restrictedMode {(surface as? WindowMenuSurface)?.excludeApplicationMenus()}
        let task=WindowAgent(target:target,surface:surface,provider:name,profileID:profile,external:external,
                             automatic:automatic,vision:vision,smartBinding:smartBinding,
                             limit:Int(Double(store.value("steps")) ?? 100))
        activity.begin(task.id, external ? .shared : .window, action:action)
        task.pauseChanged={ [weak activity, id=task.id] paused in
            activity?.pauseWindow(id,paused:paused)
        }
        task.ended={ [weak self, weak task] in
            guard let self, let task else {return}
            let result:RecentWork.State
            if task.conclusion == .ask {result = .question}
            else if task.status == "Stopped" {result = .stopped}
            else if task.complete {result = .finished}
            else {result = .failed}
            if !task.complete && task.conclusion != .ask {onWindowStop?(task.id)}
            activity.finish(task.id,result,steps:task.steps,calls:task.calls,issue:task.issue)
            if !task.external && !task.automatic && pinned==task.target {onPinnedFinish?(task)}
            if !tasks.contains(where:{$0.external && $0.active}) {bridge?.stop();bridge=nil}
            onChange()
        }
        while tasks.count>=8,let prior=tasks.lastIndex(where:{!$0.active}) {tasks.remove(at:prior)}
        tasks.insert(task,at:0)
        if automatic {latestAutomatic=task}
        onChange()
        return task
    }
    func config(_ item:WindowAgent)->String? {
        guard store.profile==owner,tasks.contains(where:{$0 === item}),
              item.active,item.external,let socket=bridge?.url.path else {return nil}
        let bundled = Bundle.main.url(forResource:"cloudy-mcp",withExtension:nil)
        #if CLOUDY_STANDALONE
        guard let tool=bundled else {return nil}
        #else
        let tool=bundled ?? Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tools/cloudy-mcp")
        #endif
        let object:[String:Any]=["mcpServers":["cloudy-"+String(item.id.uuidString.prefix(6)).lowercased():[
            "command":"/usr/bin/python3","args":["-I",tool.path,"--workspace",item.id.uuidString,"--socket",socket]]]]
        guard let data=try? JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else {return nil}
        return String(data:data,encoding:.utf8)
    }
    var sharedWindows:[WindowAgent] {tasks.reversed().filter{$0.external && $0.active}}
    #if DEBUG
    func previewSharedWindows(_ targets:[WindowWorkspace.Choice]) throws {
        guard CommandLine.arguments.contains("--preview-agent-controls"),tasks.isEmpty else {throw WindowPlanError.invalid}
        for target in targets {
            _=try attach(target,name:"MCP",profile:nil,external:true,vision:true)
        }
    }
    #endif

    /// The aliases are descriptive enough to select an app without putting
    /// its document title in a process argument or the client's tool schema.
    static func alias(_ item:WindowAgent,at index:Int)->String {
        let app=item.target.name.components(separatedBy:" · ").first ?? ""
        let title=app.unicodeScalars.filter {CharacterSet.letters.contains($0)
            || CharacterSet.decimalDigits.contains($0) || " ._-".unicodeScalars.contains($0)}
        let short=String(String.UnicodeScalarView(title.prefix(48))).trimmingCharacters(in:.whitespaces)
        return "\(index+1) "+(short.isEmpty ? "Window":short)
    }
    nonisolated static let nodePath:String? = {
        let home=FileManager.default.homeDirectoryForCurrentUser
        let candidates=["/opt/homebrew/bin/node","/usr/local/bin/node",
                        home.appendingPathComponent(".local/node/bin/node").path]
        return supportedNode(in:candidates) {toolOutput($0,["--version"])}
    }()

    nonisolated static func supportedNode(in candidates:[String],version:(String)->String?)->String? {
        candidates.first { path in
            guard let output=version(path)?.trimmingCharacters(in:.whitespacesAndNewlines),
                  let match=output.wholeMatch(of: /v([0-9]+)\.[0-9]+\.[0-9]+/),
                  let major=Int(match.1) else {return false}
            return major>=20
        }
    }

    private nonisolated static func toolOutput(_ path:String,_ arguments:[String])->String? {
        guard FileManager.default.isExecutableFile(atPath:path) else {return nil}
        let process=Process(), output=Pipe(), exited=DispatchSemaphore(value:0)
        process.executableURL=URL(fileURLWithPath:path)
        process.arguments=arguments
        process.environment=["PATH":"/usr/bin:/bin"]
        process.standardInput=FileHandle.nullDevice
        process.standardError=FileHandle.nullDevice
        process.standardOutput=output
        process.terminationHandler={ _ in exited.signal() }
        do {try process.run()} catch {return nil}
        guard exited.wait(timeout:.now()+1) == .success else {
            if process.isRunning {process.terminate()}
            return nil
        }
        guard process.terminationReason == .exit,process.terminationStatus==0,
              let data=try? output.fileHandleForReading.read(upToCount:4096) else {return nil}
        return String(data:data,encoding:.utf8)
    }

    /// Capture only previously shared windows. Reject any change between the
    /// copy dialog opening and confirmation. New sessions need a new config.
    func groupedConfig(_ ids:[UUID],node:@autoclosure ()->String?=AgentHub.nodePath)->String? {
        let items=sharedWindows
        guard store.profile==owner,(2...4).contains(items.count),items.map(\.id)==ids,
              let socket=bridge?.url.path else {return nil}
        var servers=[String:Any]()
        if let node=node() {
            let resource=Bundle.main.url(forResource:"cloudy-windows",withExtension:"mjs")
            #if SWIFT_PACKAGE && !CLOUDY_STANDALONE
            let checkout=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            let path=resource ?? checkout.appendingPathComponent("tools/WindowMCP/cloudy-windows.mjs")
            #else
            guard let path=resource else {return nil}
            #endif
            var args=[path.path,"--socket",socket]
            for (index,item) in items.enumerated() {
                args+=["--app",Self.alias(item,at:index),item.id.uuidString]
            }
            servers["cloudy-windows"]=["command":node,"args":args]
        } else {
            // Without a supported Node, emit independent stdio entries in one config.
            for (i,item) in items.enumerated() {
                guard let json=config(item),let base=try? JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any],
                      let entries=base["mcpServers"] as? [String:Any],let single=entries.values.first else {return nil}
                servers["cloudy-window-\(i+1)"]=single
            }
        }
        guard let data=try? JSONSerialization.data(withJSONObject:["mcpServers":servers],
                                  options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else {return nil}
        return String(data:data,encoding:.utf8)
    }
    func remove(_ job:WindowAgent) {
        job.stop()
        tasks.removeAll{$0.id==job.id}
    }
    func shutdown() {
        onWindowStop?(nil)
        latestAutomatic=nil
        pinned=nil
        for task in tasks {task.stop()}
        bridge?.stop()
        bridge=nil
    }
}

/// Choose a workspace, never an action. The full goal goes to WindowAgent.
/// App matches use complete words. A document title alone is not permission
/// to guess between multiple windows or to launch an arbitrary application.
struct WindowDispatch {
    typealias Choice = WindowWorkspace.Choice
    let terms:[String]
    private let recipientTerms:[String]
    private let addressWords:[String]
    private var playDestination:[String]?
    let game:URL?
    private(set) var expectedProcess:pid_t?
    private enum Recipient {
        case contextual, tab(NativeShortcut.Host), site(NativeShortcut.Host?), launch(String)
    }
    private var recipient:Recipient = .contextual
    private static let backgroundPhrases=[["in","the","background"],["in","background"],["while","i","work"],
                                          ["while","i","keep","working"],["without","taking","over"],["as","a","background","task"]]

    private static func command(_ words:[String])->[String] {
        guard let suffix=backgroundPhrases.first(where:{words.suffix($0.count).elementsEqual($0)}) else {return words}
        return Array(words.dropLast(suffix.count))
    }
    // Pass the original punctuation to the site parser, including the comma
    // in "Open Chrome, visit ...". Only remove a trailing background modifier.
    private static func site(_ text:String,background:Bool)->BrowserDestination? {
        guard background,text.contains("."),let direct=LocalRequest.directCommand(text) else {
            return BrowserDestination.parse(text)
        }
        let parts=direct.split(separator:" ")
        let count=command(tokens(parts)).count
        return BrowserDestination.parse(parts.prefix(count).joined(separator:" "))
    }
    static func shortcut(_ text:String)->NativeShortcut.Request? {
        guard let words=NativeShortcut.words(text) else {return nil}
        return NativeShortcut.request(command(words).joined(separator:" "))
    }

    // A correction may carry over only a proven New Tab action. Keep a
    // missing or unsupported destination on the window path to fail closed.
    static func correctedTab(_ text:String,previous:String)->String? {
        let instruction=SpokenInstruction(text)
        guard instruction.correction || instruction.body.last=="instead",
              !instruction.reported,let tokens=NativeShortcut.words(text),
              tokens.suffix(instruction.body.count).elementsEqual(instruction.body) else {return nil}
        var words=instruction.body
        if words.last=="instead" {words.removeLast()}
        let goal=words.joined(separator:" ")
        if let action=shortcut(goal) {return action.action == .newTab && action.app != nil ? goal:nil}
        guard shortcut(previous)?.action == .newTab else {return nil}
        if ["in","on"].contains(words.first) {return goal+" open a new tab"}
        guard let i=words.firstIndex(of:"in"),NativeShortcut.parse(Array(words[..<i])) == .newTab else {return nil}
        return goal
    }

    // Only infer a destination from an explicit app qualifier. A reference
    // to text, a document title or the name of the front app isn't enough.
    func independent(in apps:[(pid:pid_t,name:String)],front:pid_t?, browserTab:Bool=false) -> Self? {
        guard let front, front>0, game==nil,
              !recipientTerms.contains(where:{["then","while","instead","using","between","foreground","desktop"].contains($0)}) else {return nil}
        // Reuse the complete shortcut parser, including aliases and fronted
        // locations. A miss here would otherwise activate an inactive browser.
        if browserTab {
            guard case .tab(let browser)=recipient else {return nil}
            let targets=apps.filter {browser.names.contains($0.name.lowercased())}
            guard targets.count==1,let target=targets.first,target.pid>0,target.pid != front else {return nil}
            var scoped=self
            scoped.expectedProcess=target.pid
            return scoped
        }
        // Automatic mode cannot infer an inactive app from a URL or the
        // contents of a typing request. Explicit background work uses choose.
        switch recipient {
        case .site,.launch:return nil
        case .contextual,.tab:break
        }
        let targets=apps.filter { app in
            let tokens=SpeechPhrase.terms(app.name)
            guard !tokens.isEmpty else {return false}
            return Self.contains(recipientTerms,tokens) ||
                (tokens.first=="google" && tokens.count>1 && Self.contains(recipientTerms,Array(tokens.dropFirst())))
        }
        guard targets.count==1,let target=targets.first,target.pid>0,target.pid != front else {return nil}
        // Apply the same exclusions on either side of the app address.
        // "In Preview, close ..." still asks to close a document.
        guard let body=addressedBody(for:target.name),
              let verb=SpokenInstruction(body.joined(separator:" ")).body.first,
              !["open","quit","close","launch","switch","show","activate","play","type","write","dictate","draw"].contains(verb)
        else {return nil}
        var scoped=self
        scoped.expectedProcess=target.pid
        return scoped
    }

    enum Failure:LocalizedError {
        case choose, missing, boardUnavailable
        var errorDescription:String? {
            switch self {
            case .choose: "More than one window matches. Choose one in Agents & MCP."
            case .missing: "Name an open app, or choose Automatic in Settings → General."
            case .boardUnavailable: "Bring the game window to this desktop and keep it open. You can work in another app."
            }
        }
    }

    static func contains(_ words:[String],_ phrase:[String])->Bool {
        !phrase.isEmpty && words.indices.contains {words[$0...].starts(with:phrase)}
    }

    // SpeechPhrase drops quotes and apostrophes. Use the original token
    // boundaries for an address so a quoted search term cannot bind a window.
    private static func tokens(_ parts:[Substring])->[String] {
        let punctuation=CharacterSet(charactersIn:",.!?")
        return parts.map {$0.lowercased().trimmingCharacters(in:punctuation)}
    }
    // Keep one position per original token. Removing a literal outright
    // could join the words on either side into an app name or qualifier.
    private static let literal:Substring="\"\""
    private static func routingParts(_ parts:[Substring],quotes:RangeSet<String.Index>)->[Substring] {
        return parts.map { part in
            if !quotes.isEmpty,part.indices.contains(where:{quotes.contains($0)}) {return literal}
            // Even when the whole request is contextual, an address is data.
            if part.dropLast().contains("."),LocalRequest.directAddress(String(part)) != nil {return literal}
            return part
        }
    }
    // Use the spoken command's verb, but keep punctuation and quoted spans
    // when locating the second clause. "Open file type settings" has only one.
    private static func typingTarget(_ parts:[Substring],verb:String?)->String? {
        guard let verb,["open","launch","start"].contains(verb) else {return nil}
        let words=parts.map {$0.lowercased()}
        guard let start=words.firstIndex(of:verb) else {return nil}
        for i in words.indices.dropFirst(start+2) where words[i]=="type" || words[i]=="type:" {
            var name=words[(start+1)..<i]
            if name.last=="please" {name=name.dropLast()}
            guard let last=name.last,last=="and" || last=="then" || last==literal || last.hasSuffix(",") ||
                  last.hasSuffix(".") || last.hasSuffix(";") else {continue}
            if name.contains(where:{$0==literal}) {return ""}
            if name.last=="then" {name=name.dropLast()}
            if name.last=="and" {name=name.dropLast()}
            if name.first=="up" {name=name.dropFirst()}
            if name.first=="the" {name=name.dropFirst()}
            var app=name.joined(separator:" ")
            if let last=app.last,",.;".contains(last) {app.removeLast()}
            if app.hasSuffix(" app") {app.removeLast(4)}
            return app
        }
        return nil
    }
    private static func address(in body:ArraySlice<String>,name:[String])->ArraySlice<String>? {
        let width=name.count+1
        guard !name.isEmpty,body.count>width else {return nil}
        if let lead=body.first,["in","inside"].contains(lead),body.dropFirst().starts(with:name) {
            return body.dropFirst(width)
        }
        let tail=body.last=="please" ? body.dropLast():body
        if tail.count>width,let lead=tail.suffix(width).first,["in","inside"].contains(lead),
           tail.suffix(name.count).elementsEqual(name) {
            return tail.dropLast(width)
        }
        return nil
    }
    private func addressedBody(for app:String)->ArraySlice<String>? {
        let name=Self.tokens(app.split(whereSeparator:\.isWhitespace))
        if let body=Self.address(in:addressWords[...],name:name) {return body}
        guard name.first=="google",name.count>1 else {return nil}
        return Self.address(in:addressWords[...],name:Array(name.dropFirst()))
    }

    /// Only for automatically routed requests, after binding the exact window.
    /// Keep the user's original casing, quotes and interior whitespace. Never
    /// treat a document title or a word inside a quoted value as the address.
    static func scopedGoal(_ raw:String, for target:Choice) -> String {
        let parts=raw.split(whereSeparator:\.isWhitespace)
        let routing=routingParts(parts,quotes:SpeechPhrase.quotedRanges(raw))
        let tokens=Self.tokens(routing)
        var body=tokens[...]
        if let suffix=backgroundPhrases.first(where:{body.suffix($0.count).elementsEqual($0)}) {
            body=body.dropLast(suffix.count)
        }
        if typingTarget(routing,verb:SpokenInstruction(raw).body.first)==nil {
            let app=target.name.components(separatedBy:" · ").first ?? ""
            let names=[app]+(target.shortcutHost?.names ?? [])
            for label in names {
                let name=label.lowercased().split(whereSeparator:\.isWhitespace).map(String.init)
                if let content=address(in:body,name:name) {
                    body=content
                    break
                }
            }
        }
        guard !body.isEmpty,body.count != tokens.count else {return raw}
        let start=parts[body.startIndex].startIndex
        let end=parts[body.endIndex-1].endIndex
        return String(raw[start..<end])
    }

    static func installedGame(_ name:String)->URL? {
        guard let url=InstalledApp.resolve(name),let app=Bundle(url:url),let id=app.bundleIdentifier,
              let category=app.object(forInfoDictionaryKey:"LSApplicationCategoryType") as? String,
              category.hasSuffix("-games") || category=="public.app-category.games",
              InstantCommand.allowed(id) else {return nil}
        return url
    }

    init?(_ text:String, automatic:Bool = false, lookup:(String)->URL? = Self.installedGame) {
        let command=SpokenInstruction(text)
        guard !command.body.isEmpty,!command.reported else {return nil}
        let quotes=SpeechPhrase.quotedRanges(text)
        let parts=Self.routingParts(text.split(whereSeparator:\.isWhitespace),quotes:quotes)
        let masked=parts.contains(Self.literal)
        let routing=masked ? parts.joined(separator:" ") : text
        let addressWords=NativeShortcut.words(routing) ?? Self.tokens(parts)
        let words=masked ? addressWords.flatMap { word in
            word==Self.literal ? [""] : SpeechPhrase.terms(word)
        } : command.body
        guard !Self.contains(words,["in","the","foreground"]),
              !Self.contains(words,["on","my","desktop"]) else {return nil}
        let requested=Self.backgroundPhrases.contains { Self.contains(addressWords,$0) }
        self.addressWords=Self.command(addressWords)
        if automatic || requested {
            if let site=Self.site(text,background:requested) {
                recipient = .site(site.browser)
            } else if let shortcut=NativeShortcut.request(self.addressWords.joined(separator:" ")),
                      shortcut.action == .newTab,let host=shortcut.app,host.browser {
                recipient = .tab(host)
            } else if let name=Self.typingTarget(parts,verb:command.body.first) {
                recipient = .launch(name)
            }
        }
        var installed:URL?
        // "Play <installed game>" should have its own agent. Music,
        // videos and unrelated mentions of a game keep normal routing.
        if words.first=="play",words.count>1 {
            let name=words.dropFirst().prefix(while:{!["and","while","until","in","inside","for","on","using","with"].contains($0)})
            let tail=words.dropFirst(name.count+1)
            // A game mentioned inside another app is not authorization
            // to launch or restore an installed game on this desktop.
            let location=tail.indices.first { index in
                ["in","inside","using","on"].contains(tail[index]) &&
                !Self.backgroundPhrases.contains {tail[index...].starts(with:$0)} &&
                !tail[index...].starts(with:["on","my","mac"]) && !tail[index...].starts(with:["on","your","own"])
            }
            if let location {
                let destination=tail[(location+1)...]
                let end=destination.indices.first { i in Self.backgroundPhrases.contains {destination[i...].starts(with:$0)} }
                playDestination=Array(destination[..<(end ?? destination.endIndex)])
            } else if (1...5).contains(name.count),!name.contains("") {
                installed=lookup(name.joined(separator:" "))
            }
        }
        guard automatic || requested || installed != nil else {return nil}
        terms=command.body
        recipientTerms=words
        game=installed
    }

    func choose(_ choices:[Choice],isDocument:(Choice)->Bool = {_ in true}) throws -> Choice {
        let addressed=addressWords.indices.contains { index in
            ["in","inside"].contains(addressWords[index]) &&
            !Self.backgroundPhrases.contains {addressWords[index...].starts(with:$0)}
        }
        let hits=choices.filter { item in
            guard expectedProcess == nil || expectedProcess == item.pid else {return false}
            let name=item.name.components(separatedBy:" · ").first ?? ""
            switch recipient {
            case .tab(let browser),.site(let browser?):
                // App names can collide. Verify the bundle after the async lookup.
                return item.shortcutHost==browser
            case .site(nil):return false
            case .launch(let app):
                return !app.isEmpty && (name.lowercased()==app || item.shortcutHost?.names.contains(app)==true)
            case .contextual:break
            }
            let tokens=name.lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber}).map(String.init)
            guard !tokens.isEmpty else {return false}
            if let playDestination {
                return playDestination==tokens || item.shortcutHost?.names.contains(playDestination.joined(separator:" "))==true
            }
            if Self.contains(recipientTerms,tokens) {return true}
            // Installed aliases such as Chrome for Google Chrome.
            return tokens.count>1 && tokens.first=="google" && Self.contains(recipientTerms,Array(tokens.dropFirst()))
        }.filter(isDocument)
        guard hits.count<2 else {throw Failure.choose}
        guard let item=hits.first else {throw Failure.missing}
        // Preserve ambiguity checks even when one name looks like an
        // address. A named control cannot stand in for a missing app.
        if addressed,case .contextual=recipient,playDestination==nil {
            let name=item.name.components(separatedBy:" · ").first ?? ""
            guard addressedBody(for:name) != nil else {throw Failure.missing}
        }
        return item
    }

    @MainActor static func isDocument(_ choice:Choice)->Bool {
        guard let list=CGWindowListCopyWindowInfo(.optionIncludingWindow,choice.id) as? [[String:Any]],
              list.count==1,let rect=list[0][kCGWindowBounds as String] as? NSDictionary,
              let bounds=CGRect(dictionaryRepresentation:rect) else {return false}
        let app=AXUIElementCreateApplication(choice.pid)
        var values:CFTypeRef?
        guard AXUIElementSetMessagingTimeout(app,0.15) == .success,
              AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&values) == .success,
              let windows=values as? [AXUIElement] else {return false}
        return windows.filter { window in
            var raw:CFArray?
            let keys=[kAXSubroleAttribute,kAXPositionAttribute,kAXSizeAttribute]
            guard AXUIElementCopyMultipleAttributeValues(window,keys as CFArray,[],&raw) == .success,
                  let fields=raw as? [Any],fields.count==3,fields[0] as? String==kAXStandardWindowSubrole,
                  CFGetTypeID(fields[1] as CFTypeRef)==AXValueGetTypeID(),
                  CFGetTypeID(fields[2] as CFTypeRef)==AXValueGetTypeID() else {return false}
            var point=CGPoint.zero, size=CGSize.zero
            guard AXValueGetValue(fields[1] as! AXValue,.cgPoint,&point),
                  AXValueGetValue(fields[2] as! AXValue,.cgSize,&size) else {return false}
            return WindowWorkspacePolicy.matches(CGRect(origin:point,size:size),bounds)
        }.count==1
    }
    /// A minimized game disappears from ScreenCaptureKit's on-screen set.
    /// Restore only the sole standard window of the requested game. No
    /// activation, global input, Space switch or fallback to a different app.
    @MainActor static func minimizedGame(_ app:NSRunningApplication) throws -> AXUIElement? {
        guard !app.isTerminated,!app.isHidden,AXIsProcessTrusted() else {return nil}
        var value:CFTypeRef?
        let owner=AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(owner,0.14) == .success,
              AXUIElementCopyAttributeValue(owner,kAXWindowsAttribute as CFString,&value) == .success,
              let windows=value as? [AXUIElement],!windows.isEmpty else {return nil}
        var documents=[(AXUIElement,Bool)]()
        for window in windows {
            var fields:CFArray?
            guard AXUIElementSetMessagingTimeout(window,0.10) == .success,
                  AXUIElementCopyMultipleAttributeValues(window,[kAXSubroleAttribute,kAXMinimizedAttribute,kAXModalAttribute,kAXRoleAttribute] as CFArray,[],&fields) == .success,
                  let row=fields as? [Any],row.count==4,let subrole=row[0] as? String,
                  let role=row[3] as? String,role==kAXWindowRole,
                  row[2] as? Bool == false else {return nil}
            // Chess presents a docked game as a nonmodal AXDialog until it
            // is restored. It still has to resolve as a standard document.
            let dockedBoard=app.bundleIdentifier=="com.apple.Chess" &&
                app.bundleURL?.standardizedFileURL.path=="/System/Applications/Chess.app" &&
                WindowWorkspacePolicy.inDock(role:role,subrole:subrole,modal:row[2] as? Bool,minimized:row[1] as? Bool)
            if subrole==kAXStandardWindowSubrole || dockedBoard {
                guard let minimized=row[1] as? Bool else {return nil}
                documents.append((window,minimized))
            }
        }
        if documents.count>1,documents.allSatisfy({$0.1}) {throw Failure.choose}
        guard documents.count==1,let (window,minimized)=documents.first,minimized else {return nil}
        return window
    }
    @MainActor func resolve(restoreGame:Bool=true) async throws -> Choice {
        if case .site(nil)=recipient {throw Failure.missing}
        if let game,let identifier=Bundle(url:game)?.bundleIdentifier {
            let running=NSRunningApplication.runningApplications(withBundleIdentifier:identifier)
            guard running.count<2 else {throw Failure.choose}
            let app:NSRunningApplication
            if let existing=running.first {app=existing}
            else {
                try Task.checkCancellation()
                let config=NSWorkspace.OpenConfiguration()
                config.activates=false
                config.addsToRecentItems=false
                app=try await NSWorkspace.shared.openApplication(at:game,configuration:config)
            }
            guard app.bundleURL?.standardizedFileURL==game.standardizedFileURL else {throw Failure.missing}
            if !running.isEmpty && app.isHidden {throw Failure.boardUnavailable}
            if restoreGame,!running.isEmpty,let window=try Self.minimizedGame(app) {
                try Task.checkCancellation()
                guard AXUIElementSetAttributeValue(window,kAXMinimizedAttribute as CFString,kCFBooleanFalse) == .success
                else {throw Failure.boardUnavailable}
            }
            for attempt in 0..<20 {
                try Task.checkCancellation()
                // Games can have separate, tiny title widgets at layer zero.
                // Match a standard document window, never the largest rectangle.
                let matches=try await WindowWorkspace.choices().filter {
                    $0.pid==app.processIdentifier && Self.isDocument($0)
                }
                guard matches.count<2 else {throw Failure.choose}
                if let item=matches.first {return item}
                if attempt != 19 {try await Task.sleep(for:.milliseconds(160))}
            }
            throw Failure.boardUnavailable
        }
        return try choose(await WindowWorkspace.choices(),isDocument:{Self.isDocument($0)})
    }
}
