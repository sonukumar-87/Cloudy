import AppKit
import ApplicationServices
import AssistantControl
import AssistantCore
import AssistantScreenText

/// Check a named browser's running instance before and after activation.
/// No tab command may be delivered to a replacement process.
@MainActor protocol ShortcutApplication {
    var processIdentifier:pid_t {get}
    var bundleIdentifier:String? {get}
    func activateForShortcut() -> Bool
    func activateForNewTab() async throws -> Bool
}

extension ShortcutApplication {
    func activateForNewTab() async throws -> Bool {activateForShortcut()}
}

extension NSRunningApplication:ShortcutApplication {
    func activateForShortcut() -> Bool {
        !isTerminated && isFinishedLaunching && activationPolicy == .regular && activate(options:[])
    }
    /// AXFrontmost can acknowledge without changing focus across Spaces.
    /// Use Launch Services, as for a direct "Open app" request. This is
    /// exclusively for an explicitly foreground, standalone action.
    func activateForNewTab() async throws -> Bool {
        guard !isTerminated,isFinishedLaunching,activationPolicy == .regular,
              let id=bundleIdentifier,NativeShortcut.Host(rawValue:id)?.browser==true,
              let url=bundleURL,Bundle(url:url)?.bundleIdentifier==id else {return false}
        if isActive {return true}
        try Task.checkCancellation()
        let config=NSWorkspace.OpenConfiguration()
        config.activates=true
        config.addsToRecentItems=false
        config.createsNewApplicationInstance=false
        let active=try await NSWorkspace.shared.openApplication(at:url,configuration:config)
        try Task.checkCancellation()
        guard !isTerminated,active.processIdentifier==processIdentifier,active.bundleIdentifier==id
        else {throw AgentFailure.stale}
        return true
    }
}

extension NativeShortcut.Request {
    @MainActor func recipient<App:ShortcutApplication>(
        allowActivation:Bool, focused:() throws -> App, running:(NativeShortcut.Host) -> [App],
        wait:(Int) async throws -> Void = {try await Task.sleep(for:.milliseconds($0))}
    ) async throws -> App {
        try await destination(allowActivation:allowActivation,focused:focused,running:running,
                              lookup:{_ in .uncertain},registered:{nil},wait:wait).app
    }

    /// An explicit target wins. For a fresh unqualified tab, prefer the
    /// current app's own menu, then the registered browser or a sole browser.
    @MainActor func destination<App:ShortcutApplication>(
        allowActivation:Bool, focused:() throws -> App, running:(NativeShortcut.Host) -> [App],
        lookup:(pid_t) async throws -> LiveMenu.TabLookup, registered:() -> NativeShortcut.Host?,
        launch:(NativeShortcut.Host) async throws -> App = {_ in throw InstantCommand.Fallback.needsAgent},
        wait:(Int) async throws -> Void = {try await Task.sleep(for:.milliseconds($0))}
    ) async throws -> (app:App,menu:LiveMenu.Item?) {
        // Resigning the typed composer is asynchronous. Only an inactive
        // read can be retried here. Secure input and cancellation stop now.
        func current() throws -> App? {
            try Task.checkCancellation()
            do {return try focused()} catch AgentFailure.inactive {return nil}
        }
        @MainActor func settled() async throws -> App? {
            var front=try current()
            for delay in [12,24,48,80] where front == nil {
                try await wait(delay)
                front=try current()
            }
            return front
        }
        if action == .newTab {ShortcutTrace.mark(.destination)}
        guard let front=try await settled() else {throw InstantCommand.Fallback.needsAgent}
        guard let id=front.bundleIdentifier,!id.isEmpty,front.processIdentifier>0,
              InstantCommand.allowed(id) else {throw AgentFailure.blocked}
        guard !action.needsObservation else {throw InstantCommand.Fallback.needsAgent}
        if plan(for:NativeShortcut.Host(rawValue:id)) != nil {return (front,nil)}
        var destination=app
        var solePID:pid_t?
        if allowActivation,app==nil,action == .newTab {
            let menu=try await lookup(front.processIdentifier)
            ShortcutTrace.mark(.destination)
            guard let active=try await settled(),active.processIdentifier==front.processIdentifier,
                  active.bundleIdentifier==id else {throw AgentFailure.stale}
            switch menu {
            case .found(let item):
                guard LiveMenu.isNewTabCommand(item,pid:front.processIdentifier) else {
                    throw InstantCommand.Fallback.needsAgent
                }
                return (front,item)
            case .uncertain:throw InstantCommand.Fallback.needsAgent
            case .absent:
                if let preferred=registered(),preferred.browser {
                    destination=preferred
                } else {
                    for host in NativeShortcut.Host.allCases where host.browser {
                        for candidate in running(host) where candidate.bundleIdentifier==host.rawValue && candidate.processIdentifier>0 {
                            guard solePID==nil else {throw InstantCommand.Fallback.needsAgent}
                            destination=host
                            solePID=candidate.processIdentifier
                        }
                    }
                }
            }
        }

        // Only independent commands can change apps. A relative action
        // such as closing this tab still needs its original context.
        guard allowActivation,let app=destination,app.browser,action.supports(app),
              [.newTab,.location,.find,.findPage].contains(action) else {
            throw InstantCommand.Fallback.needsAgent
        }
        let matches=running(app).filter{$0.bundleIdentifier==app.rawValue && $0.processIdentifier>0}
        if let solePID,matches.first?.processIdentifier != solePID {throw AgentFailure.stale}
        guard matches.count<=1 else {throw AgentFailure.inactive}
        let currentApp:App?
        if action == .newTab {currentApp=try await settled()} else {currentApp=try current()}
        guard let prior=currentApp else {throw AgentFailure.inactive}
        if let target=matches.first,prior.processIdentifier==target.processIdentifier,
           prior.bundleIdentifier==app.rawValue {return (prior,nil)}
        guard prior.processIdentifier==front.processIdentifier,prior.bundleIdentifier==id else {throw AgentFailure.stale}
        if action == .newTab {ShortcutTrace.mark(.activation)}
        let target:App
        if let live=matches.first {
            target=live
            let requested=action == .newTab ? try await live.activateForNewTab() : live.activateForShortcut()
            guard requested else {throw AgentFailure.inactive}
        } else {
            guard action == .newTab else {throw InstantCommand.Fallback.needsAgent}
            target=try await launch(app)
            guard target.processIdentifier>0,target.bundleIdentifier==app.rawValue else {throw AgentFailure.stale}
        }
        let delays = action == .newTab ? [0,15,25,40,60,90,120,160,220,300] : [0,15,25,40,60,90,120]
        for delay in delays {
            if delay>0 {try await wait(delay)}
            guard let active=try current() else {continue}
            if active.processIdentifier==front.processIdentifier {continue}
            guard active.processIdentifier==target.processIdentifier,active.bundleIdentifier==app.rawValue
            else {throw AgentFailure.stale}
            return (active,nil)
        }
        throw AgentFailure.inactive
    }
}

/// Extract a browser and the exact words left for one operation. Only
/// match on folded tokens. Paths and query strings keep their original case.
private struct BrowserInstruction {
    let browser:NativeShortcut.Host?
    let pieces:[Substring]
    let tail:ArraySlice<String>
    // An explicit generic browser authorizes a web search, but still uses
    // the system URL handler. Keep that distinct from an unscoped search.
    let hasRecipient:Bool
    private static let names:[([String],NativeShortcut.Host?)] = {
        var entries:[([String],NativeShortcut.Host?)] = []
        for host in NativeShortcut.Host.allCases where host.browser {
            for name in host.names {entries.append((name.components(separatedBy:" "),host))}
        }
        for name in ["browser","web browser","default browser"] {
            let words=name.components(separatedBy:" ")
            entries += [(words,nil),(["the"]+words,nil),(["my"]+words,nil)]
        }
        return entries.sorted { $0.0.count > $1.0.count }
    }()

    init?(_ raw:String) {
        guard var text=LocalRequest.directCommand(raw) else {return nil}
        // Strip the spoken sign-off only outside a literal address.
        if text.lowercased().hasSuffix(", thanks"), text.contains(".") {
            text.removeLast(", thanks".count)
        }
        let pieces=text.split(separator:" ")
        let tokens=pieces.map{$0.lowercased()}
        var rest=tokens[...]
        var target:NativeShortcut.Host?
        var addressed=false
        var start=rest
        if let verb=start.first,["open","launch","start","in"].contains(verb) {
            start=start.dropFirst()
            if verb != "in",start.first=="up" {start=start.dropFirst()}
            if let (name,host)=Self.names.first(where:{ alias in
                let parts=alias.0
                guard let last=parts.last,start.starts(with:parts.dropLast()),
                      let token=start.dropFirst(parts.count-1).first else {return false}
                return token==last || token==last+","
            }) {
                let comma=start.prefix(name.count).last?.hasSuffix(",")==true
                start=start.dropFirst(name.count)
                // "In Chrome, open …" names the recipient directly. Keep
                // it attached to the URL instead of losing it to local launch.
                if verb != "in" {
                    if start.first=="and" {
                        start=start.dropFirst()
                        if start.first=="then" {start=start.dropFirst()}
                    } else if start.first=="then" {start=start.dropFirst()}
                    else if !comma {return nil}
                }
                rest=start
                target=host
                addressed=true
            }
        }
        for (name,host) in Self.names where rest.count>name.count && rest.suffix(name.count).elementsEqual(name) {
            var address=rest.dropLast(name.count)
            if host != nil && (address.last=="my" || address.last=="the") {address=address.dropLast()}
            if let prep=address.last,["in","using","with","on"].contains(prep) {
                guard !addressed else {return nil}
                target=host
                addressed=true
                rest=address.dropLast()
                break
            }
        }
        guard !rest.isEmpty else {return nil}
        self.pieces=pieces
        tail=rest
        browser=target
        hasRecipient=addressed
    }
}

/// Navigate to one explicit address. Never type into the focused field.
struct BrowserDestination:Equatable {
    let browser:NativeShortcut.Host?
    let url:URL

    static func parse(_ raw:String) -> Self? {
        guard raw.contains("."),let instruction=BrowserInstruction(raw) else {return nil}
        var tail=instruction.tail
        if tail.starts(with:["go","to"]) {tail=tail.dropFirst(2)}
        else if tail.first=="visit" || tail.first=="open" {tail=tail.dropFirst()}
        else {return nil}
        guard tail.count==1 else {return nil}
        let address=String(instruction.pieces[tail.startIndex])
        guard let link=LocalRequest.directAddress(address) else {return nil}
        return Self(browser:instruction.browser,url:link)
    }

    @MainActor func open(_ success:String="Opened website") async throws -> MacActions.Result {
        let workspace=NSWorkspace.shared
        let link=url
        let recipient:URL?
        if let browser {
            recipient=workspace.urlForApplication(withBundleIdentifier:browser.rawValue)
        } else {recipient=workspace.urlForApplication(toOpen:link)}
        guard let recipient,let id=Bundle(url:recipient)?.bundleIdentifier,
              browser==nil || browser?.rawValue==id,InstantCommand.allowed(id) else {
            return .init("I couldn’t find the requested browser.",problem:true)
        }
        try Task.checkCancellation()
        let app=try await workspace.open([link],withApplicationAt:recipient,configuration:.init())
        try Task.checkCancellation()
        guard !app.isTerminated,app.bundleIdentifier==id else {
            return .init("I couldn’t verify which browser received the link.",problem:true)
        }
        // Launch Services confirms handoff only. It cannot prove the page loaded.
        return .init(success,
                     chromePID:id==NativeShortcut.Host.chrome.rawValue ? app.processIdentifier:nil)
    }
}

struct BrowserSearch:Equatable {
    let browser:NativeShortcut.Host?
    let query:String
    let video:Bool
    var url:URL {LocalRequest.searchURL(query,video:video)}

    @MainActor func open() async throws -> MacActions.Result {
        try await BrowserDestination(browser:browser,url:url).open(video ? "Opened YouTube search":"Opened Google search")
    }

    static func parse(_ raw:String)->Self? {
        guard raw.localizedCaseInsensitiveContains("search"),
              let instruction=BrowserInstruction(raw),instruction.tail.first=="search" else {return nil}
        let pieces=instruction.pieces,target=instruction.browser
        var tail=instruction.tail.dropFirst()
        func take(_ phrase:String...)->Bool {
            guard tail.starts(with:phrase) else {return false}
            tail=tail.dropFirst(phrase.count)
            return true
        }
        // A bare search can refer to the current document or an app.
        // Require an explicit browser or a public search provider.
        let video=take("youtube") || take("you","tube")
        let explicit=video || take("google") || take("the","web")
        let hasFor=take("for")
        let onYouTube=tail.suffix(2).elementsEqual(["on","youtube"])
        let suffix=onYouTube || tail.suffix(2).elementsEqual(["on","google"])
        if suffix {
            guard !explicit else {return nil}
            tail=tail.dropLast(2)
        }
        guard explicit || suffix || instruction.hasRecipient,!tail.isEmpty else {return nil}
        let phrase=pieces[tail.indices].joined(separator:" ")
        guard let query=LocalRequest.searchSubject(phrase,bareSearch:!hasFor) else {return nil}
        return Self(browser:target,query:query,video:video || onYouTube)
    }
}

/// Parse a complete, single operation. Extra clauses go to the visual agent.
enum InstantCommand:Equatable {
    case search(BrowserSearch), website(BrowserDestination)

    var opensURL:Bool {
        switch self {
        case .search,.website:true
        default:false
        }
    }
    case open(String), quit(String), shortcut(NativeShortcut,target:NativeShortcut.Host? = nil), up, down, again
    static let newTab = Self.shortcut(.newTab), closeTab = Self.shortcut(.closeTab)
    static let nextTab = Self.shortcut(.nextTab), previousTab = Self.shortcut(.previousTab)
    static let back = Self.shortcut(.back)

    /// Only before dispatch. A failed or uncertain key event must never be replayed.
    enum Fallback:Error { case needsAgent }

    static func parse(_ raw:String) -> Self? {
        if let site=BrowserDestination.parse(raw) {return .website(site)}
        if let search=BrowserSearch.parse(raw) {return .search(search)}
        guard var words = NativeShortcut.words(raw) else {return nil}
        if let request=NativeShortcut.request(raw) {
            guard !request.action.needsObservation else {return nil}
            if let host=request.app,!request.action.supports(host) {return nil}
            return .shortcut(request.action,target:request.app)
        }
        // Reuse the agent's whole-request and destination checks. Never take
        // just the first action of a multi-step goal or a relative navigation.
        if words.contains("and") || words.contains("then"),
           let transfer=AgentEvidence.transfer(raw),transfer.host.browser,
           let action=NativeShortcut.request(transfer.remaining)?.plan(for:transfer.host) {
            return .shortcut(action,target:transfer.host)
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
    /// Only the foreground caller can authorize switching apps. Background
    /// requests must stay with the window router if the named app is inactive.
    @MainActor func run(allowBrowserActivation:Bool = false,repeatingTarget:FocusLease? = nil) async throws -> MacActions.Result {
        try Task.checkCancellation()
        switch self {
        case .website(let site):
            guard allowBrowserActivation,repeatingTarget==nil else {throw AgentFailure.blocked}
            return try await site.open()
        case .search(let search):
            guard allowBrowserActivation,repeatingTarget==nil else {throw AgentFailure.blocked}
            return try await search.open()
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
            return try await MacActions.openForeground(app,id:id,name:name)
        case .again:throw AgentFailure.blocked
        default:break
        }
        return try await routeInput(allowBrowserActivation:allowBrowserActivation,repeatingTarget:repeatingTarget) {
            try await sendInput(allowBrowserActivation:allowBrowserActivation,repeatingTarget:repeatingTarget)
        }
    }

    /// A failed New Tab preflight cannot be repaired by guessing a menu or
    /// another browser from a screenshot. Never re-enter the desktop agent.
    @MainActor func routeInput(allowBrowserActivation:Bool,repeatingTarget:FocusLease?,
                               send:@MainActor () async throws -> MacActions.Result) async throws -> MacActions.Result {
        try Task.checkCancellation()
        do {return try await send()}
        catch Fallback.needsAgent {
            try Task.checkCancellation()
            guard case .shortcut(.newTab,let host)=self else {throw Fallback.needsAgent}
            if host==nil,allowBrowserActivation,repeatingTarget==nil {
                return .init("I couldn’t resolve one New Tab target. Please name the browser in your request.",problem:true)
            }
            return .init("I couldn’t verify New Tab in the requested window.",problem:true)
        }
    }

    @MainActor private static func registeredBrowser() -> NativeShortcut.Host? {
        // Launch Services lookup only. No URL is opened.
        guard let scheme=URL(string:"https://example.invalid/"),
              let url=NSWorkspace.shared.urlForApplication(toOpen:scheme),
              let id=Bundle(url:url)?.bundleIdentifier,
              let host=NativeShortcut.Host(rawValue:id),host.browser else {return nil}
        return host
    }

    @MainActor private static func launchBrowser(_ host:NativeShortcut.Host) async throws -> NSRunningApplication {
        guard host.browser,let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:host.rawValue),
              Bundle(url:url)?.bundleIdentifier==host.rawValue,
              NSRunningApplication.runningApplications(withBundleIdentifier:host.rawValue).isEmpty
        else {throw AgentFailure.inactive}
        try Task.checkCancellation()
        return try await NSWorkspace.shared.openApplication(at:url,configuration:.init())
    }

    /// A newly active browser may publish its process before its standard
    /// window. Pin the first real window and never reacquire a different one.
    /// Only AX reads run in this loop. No input device has been armed yet.
    @MainActor static func acquireNewTab(pid:pid_t,validate:() throws -> Void,
                                        read:() async throws -> FocusLease,
                                        target:() async throws -> FocusLease,
                                        wait:(Int) async throws -> Void = {try await Task.sleep(for:.milliseconds($0))}
    ) async throws -> FocusLease {
        var window:Int?
        for delay in [0,35,80,160,250] {
            if delay>0 {try await wait(delay)}
            try Task.checkCancellation()
            do {
                try validate()
                let current=try await read()
                guard current.pid==pid,window==nil || window==current.window else {throw AgentFailure.stale}
                guard current.window != 0 else {continue}
                window=current.window
                guard let bounds=current.bounds,!bounds.isEmpty else {continue}
                // Retain NativeShortcut's checks for sheets, dialogs and
                // protected fields. A transient busy response can settle.
                let verified=try await target()
                guard verified.sameWindow(as:current) else {throw AgentFailure.stale}
                try Task.checkCancellation()
                try validate()
                return verified
            } catch WindowReader.Failure.stale {continue}
            catch AgentFailure.inactive {continue}
            catch Fallback.needsAgent {continue}
        }
        throw Fallback.needsAgent
    }

    func matchesLease(_ current:FocusLease,expected:FocusLease,repeating:Bool) -> Bool {
        if !repeating,case .shortcut(.newTab,_)=self {
            return expected.window != 0 && current.sameWindow(as:expected)
        }
        return current==expected
    }

    /// Only the automatic, named path can promote an inactive browser.
    /// No lookup by name, replacement process or cold launch is permitted.
    @MainActor static func foregroundTab(host:NativeShortcut.Host,app:NSRunningApplication,
                                         from original:NSRunningApplication,window:WindowWorkspaceAX.Handle)
    async throws -> MacActions.Result {
        let request=NativeShortcut.Request(action:.newTab,app:host)
        let destination=try await request.destination(allowActivation:true,focused:{
            let front=try AgentCapture.foreground()
            guard !app.isTerminated,front.isEqual(original) || front.isEqual(app) else {throw AgentFailure.stale}
            return front
        },running:{ candidate in candidate==host && !app.isTerminated ? [app]:[] },
           lookup:{_ in .uncertain},registered:{nil})
        guard !app.isTerminated,destination.app.isEqual(app) else {throw AgentFailure.stale}
        return try await InstantCommand.shortcut(.newTab,target:host).deliverNewTab(
            app:app,menu:nil,repeating:nil,pinned:window)
    }

    /// Resolve the exact menu and a structural baseline before the one
    /// possible press. This path never needs a screen, cursor or key event.
    @MainActor private func deliverNewTab(app:NSRunningApplication,menu:LiveMenu.Item?,
                                          repeating:FocusLease?,pinned:WindowWorkspaceAX.Handle?=nil)
    async throws -> MacActions.Result {
        let pid=app.processIdentifier
        guard let id=app.bundleIdentifier,Self.allowed(id) else {throw AgentFailure.blocked}
        let browser=NativeShortcut.Host(rawValue:id)?.browser==true
        let chromium=WindowAccessibilitySession.requestsBrowserPages(id)
        func validate() throws {
            try Task.checkCancellation()
            let front=try AgentCapture.foreground()
            guard !app.isTerminated,front.isEqual(app),front.bundleIdentifier==id else {throw AgentFailure.stale}
            if let pinned {try BackgroundTab.requireFocused(pid:pid,expected:pinned)}
        }
        try validate()
        let session=WindowAccessibilitySession()
        defer {session.finish()}
        if chromium {session.select(pid)}
        ShortcutTrace.mark(.lease)
        let lease=try await Self.acquireNewTab(pid:pid,validate:validate,
            read:{try await LiveMenu.tabLease(pid:pid)},
            target:{try await NativeShortcut.newTab.target(pid:pid,bundleID:id,directMenu:menu)})
        if let repeating,lease != repeating {throw AgentFailure.stale}
        func check() throws {
            try validate()
            let current=try WindowReader.lease(pid:pid)
            guard matchesLease(current,expected:lease,repeating:repeating != nil) else {throw AgentFailure.stale}
        }
        ShortcutTrace.mark(.menu)
        let item:LiveMenu.Item
        if let menu {item=menu}
        else {
            guard browser,let found=await LiveMenu.tabCommand(.newTab,pid:pid) else {
                ShortcutTrace.mark(.noMenu)
                throw Fallback.needsAgent
            }
            item=found
        }
        guard LiveMenu.isNewTabCommand(item,pid:pid) else {throw Fallback.needsAgent}
        var before:BrowserTabState?
        if browser {
            ShortcutTrace.mark(.tabBaseline)
            do {
                before=try await BrowserTabState.newTabBaseline(pid:pid,warming:chromium,read:{
                    await BrowserTabState.read(pid:pid,for:.newTab)
                },check:check)
            } catch WindowWorkspace.Failure.unsupported {
                return .init("I couldn’t read the browser’s tabs. No command was sent.",problem:true)
            }
            guard before?.window==lease.window else {throw AgentFailure.stale}
        }
        let ack=try LiveMenu.openTab(item,lease:lease,validate:check)
        ShortcutTrace.mark(.readback)
        if let before {
            let verified=try await BrowserTabState.verifyForeground(.newTab,before:before,read:{await BrowserTabState.read(pid:$0,for:.newTab)}) {
                try validate()
                return try WindowReader.lease(pid:pid)
            }
            ShortcutTrace.mark(verified ? .tabChanged : .noTabChange)
            MicTrace.shared.event("tab_verified",verified ? 1:0)
            return .init(verified ? "Tab change verified":"Couldn’t verify the tab change",
                         problem:!verified,deliveredTo:verified ? lease:nil)
        }
        guard ack else {return .init("Check the tab bar. I couldn’t verify the new tab.",problem:true)}
        try validate()
        return .init("New Tab menu invoked",deliveredTo:lease)
    }

    @MainActor private func sendInput(allowBrowserActivation:Bool,repeatingTarget:FocusLease?) async throws -> MacActions.Result {
        let app:NSRunningApplication
        if case .shortcut(let action,let host)=self {
            let destination=try await NativeShortcut.Request(action:action,app:host).destination(
                allowActivation:allowBrowserActivation && repeatingTarget==nil,
                focused:AgentCapture.foreground,
                running:{NSRunningApplication.runningApplications(withBundleIdentifier:$0.rawValue)},
                lookup:{try await LiveMenu.foregroundNewTab(pid:$0)},
                registered:Self.registeredBrowser,launch:Self.launchBrowser)
            app=destination.app
            if action == .newTab {
                return try await deliverNewTab(app:app,menu:destination.menu,repeating:repeatingTarget)
            }
        } else {app=try AgentCapture.foreground()}
        guard let id = app.bundleIdentifier,Self.allowed(id) else {throw AgentFailure.blocked}
        let pid=app.processIdentifier
        @MainActor func validateRecipient() throws {
            try Task.checkCancellation()
            let active=try AgentCapture.foreground()
            guard !app.isTerminated,active.processIdentifier==pid,active.bundleIdentifier==id
            else {throw AgentFailure.stale}
        }
        let lease:FocusLease?
        let point:CGPoint
        var catalog:[LiveMenu.Item]=[]
        var observed:LiveMenu.Item?
        var tabBefore:BrowserTabState?
        var directMenu=false
        if case .shortcut(let shortcut,_) = self,case .pageScroll=shortcut {
            guard let mouse=CGEvent(source:nil)?.location else {throw Fallback.needsAgent}
            let target=try await shortcut.target(pid:pid,bundleID:id,pointer:mouse)
            if let repeatingTarget,target != repeatingTarget {throw AgentFailure.stale}
            lease=target
            point=mouse
        } else if case .shortcut(let shortcut,_) = self {
            let narrow = shortcut.usesTabMenu(in:id)
            let browser=NativeShortcut.Host(rawValue:id)?.browser == true
            let target=try await shortcut.target(pid:pid,bundleID:id)
            if let repeatingTarget, target != repeatingTarget {throw AgentFailure.stale}
            guard let rect = target.bounds else {throw Fallback.needsAgent}
            // Start both lookups against the acquired window. A tab count
            // from before activation settled is not a usable baseline.
            async let matching=narrow ? LiveMenu.tabCommand(shortcut,pid:pid) : nil
            async let before=browser && BrowserTabState.relevant(shortcut) ? BrowserTabState.read(pid:pid,for:shortcut,budget:.milliseconds(105)) : nil
            let matched=await matching
            if let item=matched {
                directMenu=true
                catalog=[item]
                observed=item
            } else {
                do {
                    (catalog,observed)=try await shortcut.menu(pid:pid,first:LiveMenu.scan(pid:pid,goal:shortcut.menuGoal)) {
                        try validateRecipient()
                        return await LiveMenu.scan(pid:pid,budget:.milliseconds(240),goal:shortcut.menuGoal)
                    }
                } catch Fallback.needsAgent {
                    try validateRecipient()
                    guard try WindowReader.lease(pid:pid)==target else {throw AgentFailure.stale}
                    throw Fallback.needsAgent
                }
            }
            var initial=await before
            if browser && narrow && initial==nil {
                try validateRecipient()
                initial=await BrowserTabState.read(pid:pid,for:shortcut,budget:.milliseconds(120))
            }
            if let tabs=initial {
                try NativeShortcut.requireWindow(target,pid:tabs.pid,window:tabs.window)
                tabBefore=tabs
            }
            lease = target
            point = CGPoint(x:rect.midX,y:rect.midY)
        } else {
            guard let mouse = CGEvent(source:nil)?.location else {throw AgentFailure.blocked}
            lease = repeatingTarget
            point = mouse
        }
        guard let screen = NSScreen.screens.compactMap(AgentCapture.displayID).first(where:{CGDisplayBounds($0).contains(point)}) else {throw AgentFailure.stale}
        let bounds = CGDisplayBounds(screen)
        let space = PictureSpace(displayID:screen,bounds:bounds,size:bounds.size)
        let start = space.picture(point)
        var commands=[DesktopCommand]()
        if observed==nil {
            let recipe:String?
            if case .shortcut(.pageScroll(let page),_)=self,let window=lease?.bounds {
                recipe=page.lines(window:window,display:bounds,pointer:point)
            } else {recipe=lines}
            guard let recipe else {throw Fallback.needsAgent}
            commands=try CommandParser.parse(recipe,size:space.size,pointer:start)
        }
        let validate:@MainActor ()throws->Void = {
            try validateRecipient()
            if let lease {
                let current=try WindowReader.lease(pid:lease.pid)
                guard self.matchesLease(current,expected:lease,repeating:repeatingTarget != nil) else {throw AgentFailure.stale}
            }
        }
        let device = DesktopInput(space:space,pointer:start,motion:"Balanced",keyDelay:0,pressMS:15,symbolic:false,guardTarget:validate,cursor:{_,_,_ in})
        defer {device.stop()}
        if observed==nil,case .shortcut(let request,_)=self,let key=request.key,
           !device.supportsMenuKey(key,virtualKey:nil,shift:request.usesShift) {
            throw Fallback.needsAgent
        }
        try device.start()
        var uncertain=false
        let scroll = scrollDirection
        let baseline = scroll == nil ? nil :
            try await ScrollFeedback.read(pid:pid,point:point,expected:lease)
        if let observed,let lease {
            let detail=try await LiveMenu.perform(observed,in:catalog,lease:lease,input:device,directMenu:directMenu,validate:validate)
            uncertain=detail.contains("unconfirmed")
        } else {
            for command in commands {try await device.execute(command)}
        }
        if let scroll {
            // There is only one dispatch. A delayed or unsupported AX response
            // can change the status, but must never cause a second scroll.
            let outcome = try await ScrollFeedback.verify(baseline,direction:scroll,check:{
                guard !device.interrupted else {throw AgentFailure.interrupted}
                try validate()
            },read:{
                try await ScrollFeedback.read(pid:pid,point:point,expected:lease)
            })
            return ScrollFeedback.result(outcome,lease:lease)
        }
        if case .shortcut(let action,_)=self,BrowserTabState.relevant(action) {
            let verified=try await BrowserTabState.verifyForeground(action,before:tabBefore,read:{await BrowserTabState.read(pid:$0,for:action)}) {
                guard !device.interrupted else {throw AgentFailure.interrupted}
                try validateRecipient()
                return try WindowReader.lease(pid:pid)
            }
            MicTrace.shared.event("tab_verified",verified ? 1:0)
            return .init(verified ? "Tab change verified" : "Couldn’t verify the tab change",problem:!verified,deliveredTo:verified ? lease:nil)
        }
        if uncertain {return .init("Couldn’t verify that menu action",problem:true)}
        return .init("Shortcut sent",deliveredTo:lease)
    }
}
