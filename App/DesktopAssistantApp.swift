import AssistantShortcutKit
import AssistantSystem
import AssistantCore
import AssistantPermissions
import ServiceManagement
import SwiftUI
import AppKit
import AVFoundation

@MainActor
private struct LoginAgent: HelperRegistrationService {
    private var service: SMAppService { .agent(plistName: HelperChannel.plistName) }

    var status: SMAppService.Status { InstallLocations.preview ? .notFound : service.status }
    var hasAgent: Bool { !InstallLocations.preview && HelperChannel.embeddedAgentPresent }

    func register() async throws {
        try await HelperChannel.verifyEmbeddedHelper()
        try Task.checkCancellation()
        guard status == .notRegistered || status == .notFound else { return }
        try service.register()
    }

    func unregister() async throws { try await service.unregister() }
    func ping() async throws { try await HelperChannel.ping() }
}

struct HelperSetup: View {
    let model: HelperSettings
    let shortcuts: ShortcutController

    @ViewBuilder var body: some View {
        if InstallLocations.preview {
            Label("Keep Cloudy open to use your shortcut. This preview doesn’t launch after you quit.", systemImage:"keyboard")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false, vertical:true)
        } else {
            signedControls
        }
    }

    private var signedControls: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:10) {
                if model.busy { ProgressView().controlSize(.small) }
                VStack(alignment:.leading,spacing:4) {
                    Text(model.canEnable && !model.busy ? "Open after quitting" : model.title)
                        .font(.system(size:13.5,weight:.medium))
                    Text(model.canEnable && model.issue == nil && !model.busy
                         ? "Enable the login helper to reopen the assistant after quitting."
                         : model.summary)
                        .font(.system(size:12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading)
                if model.canEnable {
                    Button("Enable helper") { Task { await model.perform(.enable) } }
                        .buttonStyle(SoftButton()).disabled(model.busy || shortcuts.changing)
                }
            }
            HStack {
                Button("Login Items…") { SMAppService.openSystemSettingsLoginItems() }.buttonStyle(.link).font(.callout)
                Spacer()
                if model.installed {
                    Button("Disable") {
                        Task {
                            if await shortcuts.prepareForDisable() { await model.perform(.disable) }
                        }
                    }
                    if model.status == .enabled {
                        Button("Check connection") {
                            Task {
                                await model.perform(.check)
                                if model.verified { await shortcuts.sync() }
                            }
                        }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Refresh") { model.refresh() }
                    }
                } else if !model.canEnable {
                    Button("Refresh") { model.refresh() }
                }
            }
            .disabled(model.busy || shortcuts.changing)
        }
        .onAppear { model.refresh() }
        .task(id: model.status.rawValue) { await shortcuts.sync() }
    }
}

@main @MainActor
final class DesktopAssistantApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private let helper = HelperSettings(service: LoginAgent())
    private let shortcuts = ShortcutController()
    private let preferences = SettingsStore()
    private let session = ComposerSession()
    private let dockMotion = DockMotion()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var windows: [String:NSWindow] = [:]
    private let quickPopover = NSPopover()
    private var effects: Any?
    private var previousApp:NSRunningApplication?
    private var activationObserver:Any?
    private var permissionFrame: NSRect?
    private var sleepObserver:NSObjectProtocol?
    private var wakeObserver:NSObjectProtocol?

    static func main() {
        #if CLOUDY_PREVIEW
        // A distributor can verify the actual executable from the mounted
        // DMG without registering shortcuts or opening a person's profile.
        if Array(CommandLine.arguments.dropFirst()) == ["--verify-installation"] {
            let app = Bundle.main
            let key = "CloudyReleaseChannel"
            let defaults = ModelDefaults.current
            guard app.object(forInfoDictionaryKey:key) as? String == "preview",
                  let manifest = InstallLocations.current.manifest,
                  SpeechSetup().helper != nil,
                  !defaults.agent.isEmpty, !defaults.voice.isEmpty, !defaults.transcription.isEmpty,
                  ["CloudMark","MoonMark","CloudReactions","MoonReactions"].allSatisfy({
                      app.url(forResource:$0,withExtension:"png") != nil
                  }), ["cloudy-mcp","setup-local-speech","cloudy-windows.mjs"].allSatisfy({
                      app.url(forResource:$0,withExtension:nil) != nil
                  }) else { print("Cloudy preview resources are incomplete."); exit(1) }
            do { try PackagedModelInstaller.verifyResources(manifest) }
            catch { print("Cloudy local model setup is incomplete."); exit(1) }
            print("Cloudy preview resources verified.")
            return
        }
        #endif
        let app = NSApplication.shared
        let delegate = DesktopAssistantApp()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG || CLOUDY_ACOUSTIC_CHECK
        let checks=Array(CommandLine.arguments.dropFirst())
        let inkOnly=checks == ["--test-spoken-ink"]
        if inkOnly || checks == ["--test-chess-interruptions"] || checks == ["--test-speaker-to-microphone"] {
            Task { @MainActor in
                do {
                    let report:String
                    if inkOnly || checks == ["--test-chess-interruptions"] {
                        let test=InterruptionCheck()
                        defer {withExtendedLifetime(test) {}}
                        report=try await test.run(preferences,inkOnly:inkOnly)
                    } else {
                        report=try await VoiceDiagnostics.acoustic(store:preferences) {_ in}
                    }
                    print(report)
                    try? await Task.sleep(for:.milliseconds(350))
                    let goal=inkOnly ? 2:checks == ["--test-chess-interruptions"] ? 8:6
                    exit(report.hasPrefix("\(goal) of \(goal) ") ? 0:1)
                } catch {
                    print("Speaker check could not run. Check microphone access and local speech.")
                    exit(2)
                }
            }
            return
        }
        #endif
        #if DEBUG
        if CommandLine.arguments.contains("--preview-agent-controls") {
            Task {exit(await AgentControlsPreview.run())}
            return
        }
        if CommandLine.arguments.contains("--motion-self-test") {
            Task {exit(await MotionSelfTest.run())}
            return
        }
        if CommandLine.arguments.contains("--planner-benchmark") {
            Task {exit(await WorkspaceSelfTest.benchmark())}
            return
        }
        if CommandLine.arguments.contains("--local-model-check") {
            Task {exit(await WorkspaceSelfTest.modelCheck())}
            return
        }
        if CommandLine.arguments.contains("--board-self-test") {
            Task {exit(await WorkspaceSelfTest.boardCheck())}
            return
        }
        if Array(CommandLine.arguments.dropFirst()) == ["--check-system-menus"] {
            Task {exit(await LiveMenuSelfTest.checkSystemMenus())}
            return
        }
        if CommandLine.arguments.contains("--workspace-self-test") {
            Task {exit(await WorkspaceSelfTest.run())}
            return
        }
        if CommandLine.arguments.contains("--pointer-self-test") {
            Task {exit(await PointerSelfTest.run())}
            return
        }
        #endif
        rememberForeground()
        let hub=AgentHub(store:preferences,profiles:AgentProfiles(owner:preferences.profile,includesLocalModel:true))
        session.hub=hub
        if hub.profiles.selected == .codex {CodexPlanner.prewarm()}
        hub.profiles.selected?.runtime?.prewarm()
        hub.profiles.smartHelper(owner:preferences.profile,primary:hub.profiles.selected)?.runtime?.prewarm()
        hub.profiles.localHelpers.first{$0.id==hub.profiles.localHelperID}?.runtime?.prewarm()
        Task(priority:.utility) {await LocalWindowIntent.shared.prepare()}
        hub.onChange = { [weak self,weak hub] in
            let count=hub?.running ?? 0
            self?.statusItem.length = count>0 ? NSStatusItem.variableLength:NSStatusItem.squareLength
            self?.statusItem.button?.imagePosition=count>0 ? .imageLeading:.imageOnly
            self?.statusItem.button?.title=count>0 ? " \(count)" : ""
            self?.statusItem.button?.setAccessibilityLabel(count>0 ? "Cloudy, \(count) active window agents" : "Cloudy")
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.willSleepNotification,object:nil,queue:.main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.session.stopAll()
                VoiceRecorder.discardStoppedEngine()
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didWakeNotification,object:nil,queue:.main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,self.shortcuts.panel.isVisible,!NSApp.isHidden else {return}
                self.session.prepareVoiceInput(self.preferences)
            }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didActivateApplicationNotification, object:nil, queue:.main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rememberForeground() }
        }
        installMenu()
        #if DEBUG
        if let arg = ProcessInfo.processInfo.environment["DESKTOP_ASSISTANT_TEST_UUID"], let id = UUID(uuidString: arg) {
            present("test", "Test", size: .init(width: 380, height: 140), view: VaultRestartCheck(id: id))
            return
        }
        #endif
        session.dockReaction = { [weak self] in
            guard let self else { return }
            dockMotion.play(enabled:preferences.enabled("motionFX"))
        }
        session.dockReaction()
        session.cue = { [weak self] cue in
            guard let self else { return }
            session.pointer.show(cue)
        }
        _ = MarkArt.badge
        shortcuts.reveal = { [weak self] time in
            guard let self else { return }
            if !session.autoAsk && !session.preparingVoice { display(time) }
        }
        shortcuts.onTalkStart = { [weak self] in
            guard let self else {return nil}
            if session.acceptingHold && session.mayChangeVoiceInput {reveal()}
            return session.beginHeldSpeech(preferences)
        }
        shortcuts.onTalkEnd = { [weak self] id in
            guard let self,session.heldSpeechID==id else {return}
            session.endHeldSpeech(preferences)
        }
        shortcuts.onTalkCancel = { [weak self] id in
            guard let self else {return}
            session.cancelHeldSpeech(id,store:preferences)
        }
        shortcuts.onEscapePending = { [weak self] in
            guard let self else {return}
            session.deferQueueForEscape(preferences)
        }
        shortcuts.onEmergencyStop = { [weak self] in
            self?.session.stopAll()
        }
        shortcuts.installEmergencyStop()
        session.fixPermission = { [weak self] item in
            self?.session.access.select(item)
            self?.presentPermissions()
        }
        session.settings = { [weak self] in self?.settings() }
        session.agents = { [weak self] in self?.agents() }
        session.permissions = { [weak self] in self?.permissions() }
        session.showVoiceCheck = { [weak self] in self?.voiceCheck() }
        hub.foregroundPID = { [weak self] in
            let pid=NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard pid==ProcessInfo.processInfo.processIdentifier else {return pid}
            guard let previous=self?.previousApp,!previous.isTerminated else {return nil}
            return previous.processIdentifier
        }
        session.yieldFocus = { [weak self] in
            self?.shortcuts.panel.resignKey()
            if NSApp.isActive {
                if let prior = self?.previousApp, !prior.isTerminated, !prior.isHidden {
                    NSApp.yieldActivation(to:prior)
                    prior.activate()
                }
                if NSApp.isActive { NSApp.deactivate() }
            }
        }
        session.microphoneAccess = { [weak self] in self?.microphone() }
        session.welcome = { [weak self] in self?.openTour() }
        session.canRecord = { [weak self] in
            !NSApp.isHidden && self?.shortcuts.panel.isVisible == true && self?.session.checkingMicrophone == false
        }
        session.hide = { [weak self] in
            self?.session.showOptions(false)
            self?.session.suspendVoice()
            self?.shortcuts.panel.orderOut(nil)
        }
        session.relayout = { [weak self] in
            guard let self else { return }
            shortcuts.panel.resizeForContent(session, preferences: preferences)
        }
        effects = NotificationCenter.default.addObserver(forName: .init("desktop.task.stop"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session.stopAll() }
        }
        helper.refresh()
        Task {
            await shortcuts.configureOnFirstUse()
            if shortcuts.received == 0 {
                if UserDefaults.standard.bool(forKey: tourDone) || ProcessInfo.processInfo.arguments.contains("--skip-tour") {
                    display(DispatchTime.now().uptimeNanoseconds)
                } else { showTour() }
            }
        }
    }

    private var tourDone: String { "tour.cloud.v3." + preferences.profile.uuidString }
    @objc private func openTour() { showTour(restart:true) }
    private func showTour(restart: Bool = false) {
        guard !session.busy else { return }
        session.hide()
        let page = WelcomeProgress.start(profile:preferences.profile,restart:restart)
        if restart,windows["welcome"] != nil {
            NotificationCenter.default.post(name:.restartCloudyWelcome,object:preferences.profile)
        }
        let intro = Welcome(preferences:preferences,helper:helper,shortcuts:shortcuts,session:session,startAt:page) { [weak self] in
            guard let self else { return }
            UserDefaults.standard.set(true,forKey:tourDone)
            windows["welcome"]?.close()
            reveal()
        }
        present("welcome","Welcome",size:.init(width:900,height:620),view:intro)
    }
    private func rememberForeground() {
        if let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = app }
    }
    private func display(_ time: UInt64) {
        rememberForeground()
        windows["welcome"]?.close()
        shortcuts.panel.show(settings: preferences, controller: shortcuts, sent: time, session: session)
        session.prepareVoiceInput(preferences)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reveal()
        return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationDidBecomeActive(_ notification: Notification) {
        helper.refresh()
        Task { await shortcuts.sync() }
    }
    func applicationDidHide(_ notification: Notification) {
        session.cancelMicrophoneCheck?()
        session.suspendVoice()
        session.hint(nil)
        session.pointer.show(nil)
    }
    func applicationWillTerminate(_ notification: Notification) {
        SpeechStandby.shared.discard()
        LocalModelServer.shared.stop()
        LocalModelServer.variant.stop()
        session.hub?.shutdown()
        if let sleepObserver {NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)}
        if let wakeObserver {NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)}
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        session.stop()
        CodexPlanner.discardIdle()
        shortcuts.disconnect()
        if let effects { NotificationCenter.default.removeObserver(effects) }
    }

    private func present<V: View>(_ key: String, _ title: String, size: CGSize, view: V) {
        if let existing = windows[key] {
            NSApp.activate()
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: .init(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.identifier = .init(key)
        window.title = title
        if key == "settings" || key == "permissions" {
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
        }
        if key == "settings" {
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
        }
        if key == "welcome" {
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.appearance = NSAppearance(named:.darkAqua)
            window.backgroundColor = NSColor(red:0.05,green:0.07,blue:0.16,alpha:1)
        }
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView:view)
        if key == "permissions" {
            // Keep the same window through every application activation and drag.
            host.sizingOptions = []
            window.contentMinSize = .init(width:620,height:450)
            window.styleMask.remove(.resizable)
        }
        window.contentView = host
        window.setContentSize(size)
        if key != "permissions" { window.setFrameAutosaveName("desktop.cloud3." + key) }
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        windows[key] = window
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, let key = window.identifier?.rawValue {
            if key == "permissions" { permissionFrame = nil; session.access.returned() }
            if key == "voicecheck" { session.cancelMicrophoneCheck?() }
            windows.removeValue(forKey: key)
        }
    }

    @objc private func agents() {
        if let hub=session.hub {hub.openPanel += 1}
        settings()
    }
    @objc private func settings() {
        if session.agentActive { session.pauseControl(source:.settings) }
        present("settings", "Settings", size: CGSize(width:728,height:662),
                view: PreferencesView(store:preferences,helper:helper,session:session,
                    permissions:{ [weak self] in self?.permissions() },
                    welcome:{ [weak self] in self?.openTour() },
                    microphone:{ [weak self] in self?.microphone() },
                    previewActivity:{ [weak self] in
                        guard let self else { return }
                        reveal()
                        session.previewActivity()
                    },
                    preview:{ [weak self] in
                        guard let self else { return }
                        session.currentMotion = preferences.value("motion")
                        session.previewCursor()
                    }).environment(shortcuts))
    }
    @objc private func permissions() {
        if !session.access.awaitingRestart { session.access.back() }
        presentPermissions()
    }
    private func microphone() {
        session.access.select(.microphone)
        presentPermissions()
    }
    private func presentPermissions() {
        present("permissions","Permissions",size:.init(width:700,height:610),
                view: PermissionsView(coordinator:session.access,preferences:preferences,
                                      compact:{ [weak self] in self?.changeGuideSize($0) },
                                      close:{ [weak self] in self?.windows["permissions"]?.close() }))
    }
    private func changeGuideSize(_ compact: Bool) {
        guard let window = windows["permissions"] else { return }
        if compact {
            guard let frame = PrivacyPaneFrame.cardRect() else { return }
            if permissionFrame == nil {
                permissionFrame = window.frame
                window.contentMinSize = .init(width:202,height:354)
                window.level = .floating
                window.setFrame(frame,display:true,animate:false)
                window.orderFrontRegardless()
            } else if window.frame != frame && NSEvent.pressedMouseButtons == 0 {
                window.setFrame(frame,display:true,animate:false)
            }
        } else if let original = permissionFrame {
            permissionFrame = nil
            window.level = .normal
            window.contentMinSize = .init(width:620,height:450)
            window.setFrame(window.constrainFrameRect(original,to:window.screen),display:true,animate:false)
            window.makeKeyAndOrderFront(nil)
        }
    }
    @objc private func reveal() { display(DispatchTime.now().uptimeNanoseconds) }
    @objc private func dictate() {
        guard session.allowsHostedRequests, !session.busy else { return }
        if !shortcuts.panel.isVisible { reveal() }
        session.voice(preferences,clip:true)
    }
    @objc private func stop() { shortcuts.perform(.stop) }
    @objc private func voice() {
        if !session.autoAsk,!session.preparingVoice,!shortcuts.panel.isVisible { reveal() }
        session.voice(preferences)
    }
    @objc private func showMicrophoneLog() {
        let file = MicTrace.file
        if FileManager.default.fileExists(atPath:file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        } else {
            reveal()
            session.notice = "Start live voice to create the microphone log."
        }
    }
    // present() takes focus from the app a desktop task is controlling.
    private var canPresentActivity: Bool {
        !session.agentActive && !session.busy && !session.preparingVoice && !session.autoAsk
    }
    @objc private func recentActivity() {
        guard canPresentActivity else { return }
        present("activity","Recent Activity",size:.init(width:550,height:510),
                view:RecentWorkView(work:session.activity, session:session))
        windows["activity"]?.contentMinSize = .init(width:470,height:320)
    }
    @objc private func voiceCheck() {
        guard !session.busy else { return }
        #if CLOUDY_MEASURE
        let size = CGSize(width:640,height:740)
        #else
        let size = CGSize(width:520,height:570)
        #endif
        // Opening the diagnostic from setup must preserve the user's page
        // and draft, and must not bring up the composer over their guide.
        if !shortcuts.panel.isVisible,windows["welcome"]==nil,windows["settings"]==nil {reveal()}
        present("voicecheck","Voice check",size:size,view:VoiceCheck(profile:preferences.profile,session:session,preferences:preferences))
    }
    #if DEBUG
    @objc private func test() { Task { await shortcuts.testOpener() } }
    @objc private func motion() { session.currentMotion = preferences.value("motion"); session.previewCursor() }
    #endif

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let result = NSMenuItem(title: title, action: action, keyEquivalent: key)
        result.target = self
        return result
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items where item.target === self {
            if item.action == #selector(recentActivity) {
                item.isHidden = !canPresentActivity
                continue
            }
            if item.action == #selector(dictate) {
                item.isHidden = !session.allowsHostedRequests
                continue
            }
            let intent: ShortcutIntent
            if item.action == #selector(reveal) { intent = .reveal }
            else if item.action == #selector(stop) { intent = .stop }
            else { continue }
            let name = intent == .reveal ? "Show Cloudy" : "Stop"
            let key = shortcuts.active ? shortcuts.plan[intent]?.display : nil
            item.title = name + (key.map { "    " + $0 } ?? "")
        }
    }
    @objc private func quickPanel() {
        guard let button=statusItem.button else {return}
        if quickPopover.isShown {quickPopover.performClose(nil);return}
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control)==true {
            actions().popUp(positioning:nil,at:.init(x:0,y:button.bounds.minY),in:button)
            return
        }
        showQuickControls()
    }

    @objc private func openQuickControls() {
        DispatchQueue.main.async { [weak self] in self?.showQuickControls() }
    }

    private func showQuickControls() {
        guard let button=statusItem.button,!quickPopover.isShown else {return}
        rememberForeground()
        preferences.reload()
        let height=QuickControls.panelHeight(screen:button.window?.screen?.visibleFrame.height ?? 660,
                                            recent:session.activity.entries.count,running:session.hub?.running ?? 0,
                                            pinned:session.hub?.pinned != nil || preferences.value("workMode")=="Private")
        let key=shortcuts.active ? shortcuts.plan[.reveal]?.display:nil
        let view=QuickControls(session:session,store:preferences,shortcut:key,height:height) { [weak self] in
            self?.quickAction($0)
        }
        quickPopover.behavior = .transient
        quickPopover.animates = preferences.enabled("motionFX") && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        quickPopover.contentViewController=NSHostingController(rootView:view)
        quickPopover.contentSize=NSSize(width:374,height:height)
        quickPopover.show(relativeTo:button.bounds,of:button,preferredEdge:.minY)
    }

    private func quickAction(_ action:QuickControls.Action) {
        let controls=QuickDestination(store:preferences,session:session)
        // Dismiss before restoring the foreground app or reading its screen.
        quickPopover.performClose(nil)
        switch action {
        case .text:
            guard controls.canType,controls.readyTarget,!session.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {return}
            let text=session.draft
            if !shortcuts.panel.isVisible {reveal()}
            session.showOptions(false)
            session.draft=text
            session.yieldFocus()
            session.send(preferences)
        case .voice:
            guard controls.canToggle else {return}
            voice()
        case .show:reveal()
        case .settings:settings()
        case .history:recentActivity()
        case .agents:agents()
        case .check:voiceCheck()
        case .permissions:permissions()
        case .welcome:openTour()
        case .quit:NSApp.terminate(nil)
        }
    }

    private func actions() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(item("Quick Controls", #selector(openQuickControls)))
        menu.addItem(item("Show Cloudy", #selector(reveal)))
        menu.addItem(item("Stop", #selector(stop)))
        menu.addItem(.separator())
        menu.addItem(item("Welcome and practice…", #selector(openTour)))
        menu.addItem(item("Agents & MCP…", #selector(agents)))
        menu.addItem(item("Recent Activity…", #selector(recentActivity)))
        menu.addItem(item("Settings…", #selector(settings), ","))
        menu.addItem(item("Permissions…", #selector(permissions)))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Cloudy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? { actions() }
    private func installMenu() {
        let main = NSMenu()
        func submenu(_ name: String, _ menu: NSMenu) {
            menu.title = name
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        submenu("Cloudy", actions())
        let edit = NSMenu()
        for (title, key, name) in [("Undo","z","undo:"),("Redo","Z","redo:"),("Cut","x","cut:"),
                                   ("Copy","c","copy:"),("Paste","v","paste:"),("Select All","a","selectAll:")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(name), keyEquivalent: key)
        }
        submenu("Edit",edit)
        let assistant = NSMenu()
        assistant.delegate = self
        assistant.addItem(item("Show Cloudy", #selector(reveal)))
        assistant.addItem(item("Welcome and practice…", #selector(openTour)))
        assistant.addItem(item("Voice", #selector(voice), "d"))
        let clip = item("Dictate into draft", #selector(dictate))
        clip.isHidden = !session.allowsHostedRequests
        assistant.addItem(clip)
        assistant.addItem(item("Voice check…", #selector(voiceCheck)))
        assistant.addItem(item("Show microphone log in Finder", #selector(showMicrophoneLog)))
        assistant.addItem(item("Stop", #selector(stop)))
        #if DEBUG
        assistant.addItem(.separator())
        assistant.addItem(item("Preview cursor", #selector(motion)))
        assistant.addItem(item("Test opener in six seconds", #selector(test)))
        #endif
        submenu("Assistant", assistant)
        let window = NSMenu()
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]
        submenu("Window", window)
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
        statusItem.button?.image = MarkArt.menu ?? NSImage(systemSymbolName: "cloud.fill", accessibilityDescription: "Cloudy")
        statusItem.button?.setAccessibilityLabel("Cloudy")
        statusItem.button?.target=self
        statusItem.button?.action = #selector(quickPanel)
        statusItem.button?.sendAction(on:[.leftMouseUp,.rightMouseUp])
    }
}
