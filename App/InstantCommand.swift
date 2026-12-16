import AppKit
import AssistantControl
import AssistantCore
import AssistantScreenText

/// Parse a complete, single operation. Extra clauses go to the visual agent.
enum InstantCommand:Equatable {
    case open(String), quit(String), shortcut(NativeShortcut,target:NativeShortcut.Host? = nil), up, down, again
    static let newTab = Self.shortcut(.newTab), closeTab = Self.shortcut(.closeTab)
    static let nextTab = Self.shortcut(.nextTab), previousTab = Self.shortcut(.previousTab)
    static let back = Self.shortcut(.back)

    /// Only before dispatch. A failed or uncertain key event must never be replayed.
    enum Fallback:Error { case needsAgent }

    static func parse(_ raw:String) -> Self? {
        guard var words = NativeShortcut.words(raw) else {return nil}
        if let request=NativeShortcut.request(raw) {
            guard !request.action.needsObservation else {return nil}
            if let host=request.app,!request.action.supports(host) {return nil}
            return .shortcut(request.action,target:request.app)
        }
        switch words.joined(separator:" ") {
        case "again","do that again","do it again","repeat that":return .again
        case "scroll up":return .up
        case "scroll down":return .down
        default:break
        }
        guard let verb = words.first, ["quit","open","start","launch"].contains(verb) else {return nil}
        words.removeFirst()
        if words.first == "up" {words.removeFirst()}
        if words.first == "the" {words.removeFirst()}
        if words.last == "app" {words.removeLast()}
        guard !words.isEmpty,words.count <= 6,!words.contains(where:{["and","then","with","using","after","in","for","on","or","my","not","instead","tab","tabs"].contains($0)}) else {return nil}
        let query = words.joined(separator:" ")
        guard query.allSatisfy({ $0.isLetter || $0.isNumber || " -+".contains($0) }) else {return nil}
        let camera = ["camera","webcam","web cam","photo booth","photobooth"].contains(query)
        let name = camera ? "Photo Booth" : query
        guard let match = InstalledApp.resolve(name) ?? (verb != "quit" && words.count == 1 ? fuzzy(name) : nil),
              let id = Bundle(url:match)?.bundleIdentifier,
              allowed(id) else {return nil}
        let title = match.deletingPathExtension().lastPathComponent
        return verb == "quit" ? .quit(title) : .open(title)
    }
    static func allowed(_ id:String) -> Bool {
        !["com.apple.Terminal","com.googlecode.iterm2","com.apple.Passwords","com.apple.keychainaccess","com.apple.ScriptEditor2","com.apple.SecurityAgent","com.apple.loginwindow","local.desktopassistant.app"].contains(id)
    }
    static func nearest(_ query:String,in candidates:[String]) -> String? {
        let a = Array(query.lowercased().filter { !$0.isWhitespace })
        guard a.count >= 5 else {return nil}
        let cutoff = a.count >= 9 ? 2 : 1
        var best = cutoff+1, choice:String?
        for name in candidates {
            let b = Array(name.lowercased().filter { !$0.isWhitespace })
            guard abs(a.count-b.count) <= cutoff, a.first == b.first else {continue}
            var prev = Array(0...b.count), prior = prev
            for i in 1...a.count {
                var line = [i]
                for j in 1...b.count {
                    var value = min(prev[j]+1,line[j-1]+1,prev[j-1]+(a[i-1] == b[j-1] ? 0 : 1))
                    if i>1,j>1,a[i-1]==b[j-2],a[i-2]==b[j-1] {value = min(value,prior[j-2]+1)}
                    line.append(value)
                }
                prior = prev;prev = line
            }
            let score = prev[b.count]
            if score < best {best = score;choice = name}
            else if score == best {choice = nil}
        }
        return choice
    }
    private static func fuzzy(_ name:String) -> URL? {
        let fm = FileManager.default
        let places = ["/System/Applications","/System/Applications/Utilities","/Applications","/Applications/Utilities",fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        let names = places.flatMap { (try? fm.contentsOfDirectory(atPath:$0)) ?? [] }
            .filter { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
        guard let match = nearest(name,in:names+["Chrome","VS Code"]) else {return nil}
        return InstalledApp.resolve(match)
    }
    var lines:String? {
        switch self {
        case .shortcut(let shortcut,_):shortcut.lines
        case .up:"scroll 460"
        case .down:"scroll -460"
        default:nil
        }
    }
    @MainActor func run() async throws -> MacActions.Result {
        try Task.checkCancellation()
        switch self {
        case let .open(name),let .quit(name):
            guard let app = InstalledApp.resolve(name),let id = Bundle(url:app)?.bundleIdentifier,
                  Self.allowed(id) else {throw AgentFailure.blocked}
            if case .quit = self {
                let targets = NSRunningApplication.runningApplications(withBundleIdentifier:id).filter{ $0.bundleURL?.standardizedFileURL == app.standardizedFileURL }
                guard targets.count <= 1 else {throw AgentFailure.stale}
                guard let target = targets.first else {return .init(name+" is already closed")}
                guard target.terminate() else {throw AgentFailure.inactive}
                return .init("Asked "+name+" to quit")
            }
            let result = try await NSWorkspace.shared.openApplication(at:app,configuration:.init())
            guard result.bundleIdentifier == id,!result.isTerminated else {throw AgentFailure.inactive}
            return .init("Opened "+name,chromePID:id == "com.google.Chrome" ? result.processIdentifier : nil)
        default:break
        }
        let app:NSRunningApplication
        do {app = try AgentCapture.foreground()}
        catch AgentFailure.inactive {
            // The typed composer may still be yielding focus. The visual
            // path waits for activation and resolves the target again.
            if case .shortcut = self {throw Fallback.needsAgent}
            throw AgentFailure.inactive
        }
        guard let id = app.bundleIdentifier,Self.allowed(id),let lines else {throw AgentFailure.blocked}
        let lease:FocusLease?
        let point:CGPoint
        var catalog:[LiveMenu.Item]=[]
        var observed:LiveMenu.Item?
        var tabCheck:(NativeShortcut,BrowserTabState)?
        if case .shortcut(let shortcut,let requested) = self {
            if let requested,requested.rawValue != id {throw Fallback.needsAgent}
            let pid=app.processIdentifier
            async let discovery=LiveMenu.scan(pid:pid,budget:.milliseconds(85),goal:shortcut.key)
            async let before=BrowserTabState.relevant(shortcut) ? BrowserTabState.read(pid:pid) : nil
            let target = try await shortcut.target(pid:app.processIdentifier,bundleID:id)
            guard let rect = target.bounds else {throw Fallback.needsAgent}
            let scan=await discovery
            catalog=scan.items
            if let tabs=await before,tabs.window==target.window,tabs.canCheck(shortcut) {
                tabCheck=(shortcut,tabs)
            }
            guard scan.complete else {throw Fallback.needsAgent}
            if let index=LiveMenu.index(of:shortcut,in:catalog,pid:pid) {observed=catalog[index]}
            else if !scan.defaultAvailable(shortcut,pid:pid) {throw Fallback.needsAgent}
            lease = target
            point = CGPoint(x:rect.midX,y:rect.midY)
        } else {
            guard let mouse = CGEvent(source:nil)?.location else {throw AgentFailure.blocked}
            lease = nil
            point = mouse
        }
        guard let screen = NSScreen.screens.compactMap(AgentCapture.displayID).first(where:{CGDisplayBounds($0).contains(point)}) else {throw AgentFailure.stale}
        let bounds = CGDisplayBounds(screen)
        let space = PictureSpace(displayID:screen,bounds:bounds,size:bounds.size)
        let start = space.picture(point)
        var parser = CommandStream()
        try parser.append(lines)
        let commands = try parser.finish(size:space.size,pointer:start)
        let validate:@MainActor ()throws->Void = {
            guard try AgentCapture.foreground().processIdentifier == app.processIdentifier else {throw AgentFailure.stale}
            if let lease,try WindowReader.lease(pid:lease.pid) != lease {throw AgentFailure.stale}
        }
        let device = DesktopInput(space:space,pointer:start,motion:"Balanced",keyDelay:0,pressMS:15,symbolic:false,guardTarget:validate,cursor:{_,_,_ in})
        defer {device.stop()}
        if observed==nil,case .shortcut(let request,_)=self,
           !device.supportsMenuKey(request.key,virtualKey:nil,shift:request.usesShift) {
            throw Fallback.needsAgent
        }
        try device.start()
        var uncertain=false
        if let observed,let lease {
            let detail=try await LiveMenu.perform(observed,in:catalog,lease:lease,input:device,validate:validate)
            uncertain=detail.contains("unconfirmed")
        } else {
            for command in commands {try await device.execute(command)}
        }
        if let (action,tabs)=tabCheck {
            let verified=try await tabs.verify(action) {
                guard !device.interrupted,try AgentCapture.foreground().processIdentifier==app.processIdentifier else {
                    throw AgentFailure.interrupted
                }
            }
            MicTrace.shared.event("tab_verified",verified ? 1:0)
            return .init(verified ? "Tab change verified" : "Couldn’t verify the tab change",problem:!verified)
        }
        if uncertain {return .init("Couldn’t verify that menu action",problem:true)}
        return .init("Shortcut sent")
    }
}
