import AppKit
import AssistantControl
import AssistantCore
import AssistantScreenText

/// Keep the selected running instance through activation. Reopening a browser
/// via Launch Services can itself create a window or tab.
@MainActor protocol ShortcutApplication {
    var processIdentifier:pid_t {get}
    var bundleIdentifier:String? {get}
    func activateForShortcut() -> Bool
}

extension NSRunningApplication:ShortcutApplication {
    func activateForShortcut() -> Bool {
        !isTerminated && isFinishedLaunching && activationPolicy == .regular && activate(options:[])
    }
}

extension NativeShortcut.Request {
    @MainActor func recipient<App:ShortcutApplication>(
        allowActivation:Bool, focused:() throws -> App, running:(NativeShortcut.Host) -> [App],
        wait:(Int) async throws -> Void = {try await Task.sleep(for:.milliseconds($0))}
    ) async throws -> App {
        // Resigning the typed composer is asynchronous. Only an inactive
        // read can be retried here. Secure input and cancellation stop now.
        func current() throws -> App? {
            try Task.checkCancellation()
            do {return try focused()} catch AgentFailure.inactive {return nil}
        }
        var front=try current()
        for delay in [12,24,48,80] where front == nil {
            try await wait(delay)
            front=try current()
        }
        guard let front else {throw InstantCommand.Fallback.needsAgent}
        guard let id=front.bundleIdentifier,InstantCommand.allowed(id) else {throw AgentFailure.blocked}
        guard !action.needsObservation else {throw InstantCommand.Fallback.needsAgent}
        if plan(for:NativeShortcut.Host(rawValue:id)) != nil {return front}

        // Only independent commands can change apps. A relative action
        // such as closing this tab still needs its original context.
        guard allowActivation,let app,app.browser,action.supports(app),
              [.newTab,.location,.find,.findPage].contains(action) else {
            throw InstantCommand.Fallback.needsAgent
        }
        let matches=running(app).filter{$0.bundleIdentifier==app.rawValue && $0.processIdentifier>0}
        guard let target=matches.first else {throw InstantCommand.Fallback.needsAgent}
        guard matches.count==1,let prior=try current() else {throw AgentFailure.inactive}
        if prior.processIdentifier==target.processIdentifier,prior.bundleIdentifier==app.rawValue {return prior}
        guard prior.processIdentifier==front.processIdentifier,prior.bundleIdentifier==id else {throw AgentFailure.stale}
        guard target.activateForShortcut() else {throw AgentFailure.inactive}
        for delay in [0,15,25,40,60,90,120] {
            if delay>0 {try await wait(delay)}
            guard let active=try current() else {continue}
            if active.processIdentifier==front.processIdentifier {continue}
            guard active.processIdentifier==target.processIdentifier,active.bundleIdentifier==app.rawValue
            else {throw AgentFailure.stale}
            return active
        }
        throw AgentFailure.inactive
    }
}

/// One explicit browser navigation, generated from a final user request.
/// A query is passed as a URL component, never typed into a focused field.
struct BrowserSearch:Equatable {
    let browser:NativeShortcut.Host?
    let query:String
    let video:Bool
    var url:URL {LocalRequest.searchURL(query,video:video)}

    private static let names=NativeShortcut.Host.allCases.filter(\.browser).flatMap { host in
        host.names.map { ($0.components(separatedBy:" "),host) }
    }.sorted { $0.0.count > $1.0.count }

    static func parse(_ raw:String)->Self? {
        guard raw.localizedCaseInsensitiveContains("search"),
              let text=LocalRequest.directCommand(raw) else {return nil}
        let pieces=text.split(separator:" ")
        let tokens=pieces.map{$0.lowercased()}
        var tail=tokens[...]
        var target:NativeShortcut.Host?
        func take(_ phrase:String...)->Bool {
            guard tail.starts(with:phrase) else {return false}
            tail=tail.dropFirst(phrase.count)
            return true
        }
        if take("open") || take("launch") || take("start") {
            _=take("up")
            // Dictation often inserts a comma at the browser boundary.
            // Only consume it there so punctuation inside a query stays literal.
            guard let (name,host)=names.first(where:{ alias in
                let parts=alias.0
                guard let last=parts.last,tail.starts(with:parts.dropLast()),
                      let token=tail.dropFirst(parts.count-1).first else {return false}
                return token==last || token==last+","
            }) else {return nil}
            target=host
            let comma=tail.prefix(name.count).last?.hasSuffix(",")==true
            tail=tail.dropFirst(name.count)
            if take("and") {_=take("then")}
            else if !take("then") && !comma {return nil}
        }
        guard take("search") else {return nil}
        for (name,host) in names where tail.count>name.count && tail.suffix(name.count).elementsEqual(name) {
            let address=tail.dropLast(name.count)
            if let preposition=address.last,["in","using","with","on"].contains(preposition) {
                guard target==nil else {return nil}
                target=host
                tail=address.dropLast()
                break
            }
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
        guard explicit || suffix || target != nil,!tail.isEmpty else {return nil}
        let phrase=pieces[tail.indices].joined(separator:" ")
        guard let query=LocalRequest.searchSubject(phrase,bareSearch:!hasFor) else {return nil}
        return Self(browser:target,query:query,video:video || onYouTube)
    }

    @MainActor func open() async throws -> MacActions.Result {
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
            return .init("I couldn’t verify which browser received the search.",problem:true)
        }
        // Launch Services confirms handoff only. It cannot prove the page loaded.
        return .init(video ? "Opened YouTube search":"Opened Google search",
                     chromePID:id==NativeShortcut.Host.chrome.rawValue ? app.processIdentifier:nil)
    }
}

/// Parse a complete, single operation. Extra clauses go to the visual agent.
enum InstantCommand:Equatable {
    case search(BrowserSearch)
    case open(String), quit(String), shortcut(NativeShortcut,target:NativeShortcut.Host? = nil), up, down, again
    static let newTab = Self.shortcut(.newTab), closeTab = Self.shortcut(.closeTab)
    static let nextTab = Self.shortcut(.nextTab), previousTab = Self.shortcut(.previousTab)
    static let back = Self.shortcut(.back)

    /// Only before dispatch. A failed or uncertain key event must never be replayed.
    enum Fallback:Error { case needsAgent }

    static func parse(_ raw:String) -> Self? {
        if let search=BrowserSearch.parse(raw) {return .search(search)}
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
    /// Only the foreground caller can authorize switching apps. Background
    /// requests must stay with the window router if the named app is inactive.
    @MainActor func run(allowBrowserActivation:Bool = false,repeatingTarget:FocusLease? = nil) async throws -> MacActions.Result {
        try Task.checkCancellation()
        switch self {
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
            let result = try await NSWorkspace.shared.openApplication(at:app,configuration:.init())
            guard result.bundleIdentifier == id,!result.isTerminated else {throw AgentFailure.inactive}
            return .init("Opened "+name,chromePID:id == "com.google.Chrome" ? result.processIdentifier : nil)
        case .again:throw AgentFailure.blocked
        default:break
        }
        let app:NSRunningApplication
        if case .shortcut(let action,let host)=self {
            app=try await NativeShortcut.Request(action:action,app:host).recipient(
                allowActivation:allowBrowserActivation,
                focused:AgentCapture.foreground,
                running:{NSRunningApplication.runningApplications(withBundleIdentifier:$0.rawValue)})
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
        var tabCheck:(NativeShortcut,BrowserTabState)?
        var directMenu=false
        if case .shortcut(let shortcut,_) = self,case .pageScroll=shortcut {
            guard let mouse=CGEvent(source:nil)?.location else {throw Fallback.needsAgent}
            let target=try await shortcut.target(pid:pid,bundleID:id,pointer:mouse)
            if let repeatingTarget,target != repeatingTarget {throw AgentFailure.stale}
            lease=target
            point=mouse
        } else if case .shortcut(let shortcut,_) = self {
            let narrow = id=="com.google.Chrome" && !LiveMenu.tabBranches(for:shortcut).isEmpty
            async let matching=narrow ? LiveMenu.tabCommand(shortcut,pid:pid) : nil
            async let before=BrowserTabState.relevant(shortcut) ? BrowserTabState.read(pid:pid,for:shortcut,budget:.milliseconds(105)) : nil
            let target = try await shortcut.target(pid:pid,bundleID:id)
            if let repeatingTarget, target != repeatingTarget {throw AgentFailure.stale}
            guard let rect = target.bounds else {throw Fallback.needsAgent}
            if let item=await matching {
                directMenu=true
                catalog=[item]
                observed=item
            } else {
                (catalog,observed)=try await shortcut.menu(pid:pid,first:LiveMenu.scan(pid:pid,goal:shortcut.menuGoal)) {
                    try validateRecipient()
                    return await LiveMenu.scan(pid:pid,budget:.milliseconds(240),goal:shortcut.menuGoal)
                }
            }
            var initial=await before
            if narrow && initial==nil {
                try validateRecipient()
                initial=await BrowserTabState.read(pid:pid,for:shortcut,budget:.milliseconds(120))
            }
            if let tabs=initial {
                guard tabs.pid==pid,tabs.window==target.window else {throw AgentFailure.stale}
                if tabs.canCheck(shortcut) {tabCheck=(shortcut,tabs)}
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
            if let lease,try WindowReader.lease(pid:lease.pid) != lease {throw AgentFailure.stale}
        }
        let device = DesktopInput(space:space,pointer:start,motion:"Balanced",keyDelay:0,pressMS:15,symbolic:false,guardTarget:validate,cursor:{_,_,_ in})
        defer {device.stop()}
        if observed==nil,case .shortcut(let request,_)=self,let key=request.key,
           !device.supportsMenuKey(key,virtualKey:nil,shift:request.usesShift) {
            throw Fallback.needsAgent
        }
        try device.start()
        var uncertain=false
        if let observed,let lease {
            let detail=try await LiveMenu.perform(observed,in:catalog,lease:lease,input:device,directMenu:directMenu,validate:validate)
            uncertain=detail.contains("unconfirmed")
        } else {
            for command in commands {try await device.execute(command)}
        }
        if let (action,tabs)=tabCheck {
            let verified=try await tabs.verify(action,read:{await BrowserTabState.read(pid:$0,for:action)}) {
                guard !device.interrupted else {throw AgentFailure.interrupted}
                try validateRecipient()
            }
            MicTrace.shared.event("tab_verified",verified ? 1:0)
            return .init(verified ? "Tab change verified" : "Couldn’t verify the tab change",problem:!verified,deliveredTo:verified ? lease:nil)
        }
        if uncertain {return .init("Couldn’t verify that menu action",problem:true)}
        return .init("Shortcut sent",deliveredTo:lease)
    }
}
