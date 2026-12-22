import AppKit
import AssistantCore
import AssistantControl
import AssistantScreenText

@MainActor enum MacActions {
    struct Result {
        let title:String
        let problem:Bool
        let chromePID:pid_t?
        let canHighlight:Bool
        // The lease is already needed for delivery. It is never persisted.
        var deliveredTo:FocusLease?
        init(_ title:String, problem:Bool = false, chromePID:pid_t? = nil, canHighlight:Bool = false,
             deliveredTo:FocusLease? = nil) {
            self.deliveredTo = deliveredTo
            self.title = title; self.problem = problem; self.chromePID = chromePID
            self.canHighlight = canHighlight
        }
    }

    static func progress(_ request:LocalRequest) -> String {
        switch request {
        case .app: "Opening app"
        case .website: "Opening website"
        case .search: "Searching the web"
        case .youtube: "Searching YouTube"
        case .chromeProfile: "Checking Chrome profiles"
        }
    }

    private static var destinations:[String:URL] = [:]

    private static func homepage(_ name:String,settings:SettingsStore) async throws -> URL? {
        let key = name.lowercased()
        if let url = destinations[key] { return url }
        let model = settings.value("agent")
        let lookup = TextTrial(model:model,text:name,speed:settings.value("speed"),
                               effort:ModelSpeed.effort(model),homepageLookup:true)
        let vault = CredentialVault(profile:settings.profile)
        guard await vault.state() == .present else { return nil }
        try Task.checkCancellation()
        var suggestion = ""
        _ = try await vault.trial(lookup) { delta,_ in
            if suggestion.count < 128 { suggestion += delta }
        }
        try Task.checkCancellation()
        guard let url = LocalRequest.publicHomepage(suggestion,name:name) else { return nil }
        if destinations.count >= 64 { destinations.removeAll() }
        destinations[key] = url
        return url
    }

    static func profileResult(_ result:ChromeProfiles.Outcome, pid:pid_t) -> Result {
        switch result {
        case .selected: Result("Switched Chrome profile",chromePID:pid)
        case .current: Result("That Chrome profile is already active",chromePID:pid)
        case .missing: Result("No exact match in Chrome’s Profiles menu. Use the full profile name.",problem:true,canHighlight:true)
        case .ambiguous: Result("Several Chrome profiles match. Choose one in Chrome.",problem:true,canHighlight:true)
        case .access: Result("Allow Cloudy in Settings → Permissions → Accessibility to select a Chrome profile.",problem:true,canHighlight:true)
        case .inactive: Result("Bring Chrome to the front and name the Chrome profile.",problem:true)
        case .unavailable: Result("I couldn’t read Chrome’s Profiles menu. Choose a profile in Chrome.",problem:true,canHighlight:true)
        case .unverified: Result("Check Chrome. I couldn’t verify the profile change.",problem:true)
        }
    }
    private static let chromeID = "com.google.Chrome"
    private static func profile(_ request:ChromeProfileRequest, recent:pid_t?) async throws -> Result {
        guard !request.name.isEmpty else { return Result("Say one Chrome profile name.",problem:true) }
        let workspace = NSWorkspace.shared
        let app:NSRunningApplication
        if request.scope == .launch {
            guard let url = InstalledApp.resolve("Google Chrome"), Bundle(url:url)?.bundleIdentifier == chromeID
            else { return Result("I couldn’t find Google Chrome in Applications.",problem:true) }
            try Task.checkCancellation()
            app = try await workspace.openApplication(at:url,configuration:.init())
            for _ in 0..<12 where !app.isActive && !app.isTerminated {
                try await Task.sleep(for:.milliseconds(40))
            }
        } else {
            guard let front = workspace.frontmostApplication,
                  request.scope == .frontmost || front.processIdentifier == recent
            else { return Result("Open Chrome first or say “Use the Chrome profile named …” with Chrome in front.",problem:true) }
            app = front
        }
        try Task.checkCancellation()
        guard app.bundleIdentifier == chromeID, app.isActive, !app.isTerminated
        else { return profileResult(.inactive,pid:0) }
        let pid = app.processIdentifier
        let result = await ChromeProfiles.choose(request.name,browserPID:pid)
        try Task.checkCancellation()
        return profileResult(result,pid:pid)
    }

    // Launch Services acknowledges the process before the foreground
    // changes. Wait for that exact app without reissuing the launch.
    static func openForeground(_ url:URL,id:String,name:String) async throws -> Result {
        try Task.checkCancellation()
        let config=NSWorkspace.OpenConfiguration()
        config.activates=true
        config.createsNewApplicationInstance=false
        let app=try await NSWorkspace.shared.openApplication(at:url,configuration:config)
        let pid=app.processIdentifier
        let verified=try await awaitActivation(target:pid) {
            guard !app.isTerminated,app.bundleIdentifier==id,
                  app.bundleURL?.standardizedFileURL==url.standardizedFileURL else {throw AgentFailure.stale}
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        guard verified else {return Result(name+" is running, but didn’t come to the front.",problem:true)}
        return Result("Opened "+name,chromePID:id == chromeID ? pid:nil)
    }

    static func awaitActivation(target:pid_t,front:() throws -> pid_t?,
                                sleep:(Int) async throws -> Void = {try await Task.sleep(for:.milliseconds($0))}) async throws -> Bool {
        for delay in [0,12,24,48,80,120,200,250,300] {
            if delay>0 {try await sleep(delay)}
            try Task.checkCancellation()
            if try front()==target {return true}
        }
        return false
    }

    // Opening a URL can return while the previous browser still has focus.
    // Only retry the foreground check. The link was already handed off.
    static func browserHandoff(_ app:NSRunningApplication,id:String) async throws -> Result? {
        let active=try await awaitActivation(target:app.processIdentifier) {
            guard !app.isTerminated,app.bundleIdentifier==id else {throw AgentFailure.stale}
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
        return active ? nil:Result("The browser received the link but didn’t come to the front.",problem:true)
    }

    static func run(_ request:LocalRequest,source:String,settings:SettingsStore,recentChrome:pid_t? = nil,allowProviderLookup:Bool=true) async throws -> Result {
        let workspace = NSWorkspace.shared
        let url: URL
        let success: String
        try Task.checkCancellation()
        switch request {
        case let .chromeProfile(profileRequest):
            return try await profile(profileRequest,recent:recentChrome)
        case let .app(name):
            let explicitSite = source.range(of:#"(?i)\b(?:website|homepage|in chrome|on chrome|in google chrome|in safari|on safari|browser)\b"#,options:.regularExpression) != nil
            if (!explicitSite || name == "Photo Booth"), let application = InstalledApp.resolve(name) {
                try Task.checkCancellation()
                guard let id=Bundle(url:application)?.bundleIdentifier else {throw AgentFailure.inactive}
                return try await openForeground(application,id:id,name:name)
            }
            guard LocalRequest.permitsWebLookup(name,request:source) else {
                return Result("I couldn’t find \(name) in Applications.",problem:true)
            }
            let link = allowProviderLookup ? try await homepage(name,settings:settings) : nil
            try Task.checkCancellation()
            url = link ?? LocalRequest.searchURL(name,video:false)
            success = link == nil ? "Opened search results" : "Opened " + name
        case let .website(link):
            url = link
            success = "Opened " + (link.host() ?? "website")
        case let .search(query):
            url = LocalRequest.searchURL(query,video:false)
            success = "Opened Google search"
        case let .youtube(query, _):
            url = LocalRequest.searchURL(query,video:true)
            success = "Opened YouTube results"
        }
        let safari = source.range(of:#"(?i)\b(?:in|on|using|with) safari[.!? ]*$"#,options:.regularExpression) != nil
        let preferred = workspace.urlForApplication(withBundleIdentifier:safari ? "com.apple.Safari" : "com.google.Chrome")
        guard LocalRequest.safeLink(url.absoluteString) == url, let browser = preferred ?? workspace.urlForApplication(toOpen:url),
              let id=Bundle(url:browser)?.bundleIdentifier
        else { return Result("Check your default web browser.",problem:true) }
        let app = try await workspace.open([url],withApplicationAt:browser,configuration:.init())
        if let issue=try await browserHandoff(app,id:id) {return issue}
        if case let .youtube(query, true) = request {
            guard let match = await YouTubeResults.find(query:query,browserPID:app.processIdentifier),
                  app.isActive, !app.isTerminated, !Task.isCancelled else {
                return Result("Opened YouTube results. I couldn’t verify a match. Choose a video there.",problem:true)
            }
            try Task.checkCancellation()
            let player=try await workspace.open([match],withApplicationAt:browser,configuration:.init())
            if let issue=try await browserHandoff(player,id:id) {return issue}
            return Result("Opened matching video")
        }
        return Result(success)
    }
}
