import AppKit
import AssistantShortcutKit
import AssistantCore
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

/// Two separate Escape presses within the composer's one-second window.
/// Retain only timing and release state, never text from the active app.
struct EscapeSequence {
    private var first:TimeInterval?
    private var held=false
    mutating func reset() {first=nil;held=false}
    mutating func accept(down:Bool,at time:TimeInterval) -> Bool {
        guard down else {held=false;return false}
        guard !held else {return false}
        held=true
        if let first,time>first,time-first<1 {
            self.first=nil
            return true
        }
        first=time
        return false
    }
}

@MainActor @Observable
final class ShortcutController {
    private let store = "desktop.shortcuts.v1"
    // Register just the chosen chords in-process while the app is open.
    // The separate helper is optional and needed only for reopening after quit.
    @ObservationIgnored private let foregroundKeys = CarbonKeys()
    private(set) var inProcess = false
    private let firstChoice = "desktop.shortcuts.quickStart.v1"
    private var client: ShortcutClient?
    private var connectionID = UUID()
    private var retried = false
    private enum Delivery {
        case action(ShortcutIntent)
        case opener(OpenerEdge)
    }
    @ObservationIgnored private var pending:[(Delivery,Int,UInt64)]=[]
    private(set) var plan: ShortcutPlan
    private(set) var changing = false
    private(set) var active = false
    private(set) var notice: String?
    private(set) var noticeTarget: ShortcutIntent = .reveal
    private(set) var lastAction: String?
    private(set) var received = 0
    #if DEBUG
    func reportVisibility(_ milliseconds: Int?, count: Int, otherApp: Bool) {
        guard count == received else { return }
        let host = otherApp ? "over another app" : "in this app"
        lastAction = milliseconds.map { "Panel visible " + host + " in " + String($0) + " ms" } ?? "Panel obscured"
    }
    func testOpener() async {
        guard active, !changing, plan.open != nil, let client else { return }
        let scheduled = await client.testReopen(revision: plan.revision)
        lastAction = scheduled ? "Test open in six seconds" : "Test unavailable"
    }
    #endif
    @ObservationIgnored lazy var panel = ShortcutPanel()
    var reveal: ((UInt64) -> Void)?

    // The host shows the panel on talk start. Only a tap calls reveal.
    @ObservationIgnored var onTalkStart:(()->UUID?)?
    @ObservationIgnored var onTalkEnd:((UUID)->Void)?
    @ObservationIgnored var onTalkCancel:((UUID)->Void)?
    @ObservationIgnored var onEscapePending:(()->Void)?
    @ObservationIgnored var onEmergencyStop:(()->Void)?
    @ObservationIgnored private var openerDown:UInt64?
    @ObservationIgnored private var holdTask:Task<Void,Never>?
    @ObservationIgnored private var qualified=false
    @ObservationIgnored private var captureID:UUID?
    @ObservationIgnored let helperRelease=OpenerReleaseWatch()
    @ObservationIgnored private var escapes=EscapeSequence()
    @ObservationIgnored private var localEscape:Any?
    @ObservationIgnored private var globalEscape:Any?
    @ObservationIgnored private var sleepObservers:[NSObjectProtocol]=[]
    @ObservationIgnored private var termination:NSObjectProtocol?

    // Only the tap/hold distinction has a deadline. A hold can last indefinitely.
    // The matching Carbon release is the only path that submits speech.
    func opener(_ edge:OpenerEdge,sent:UInt64) {
        switch edge {
        case .down:
            guard openerDown == nil else {return}
            escapes.reset()
            guard onTalkStart != nil,onTalkEnd != nil else {perform(.reveal,sent:sent);return}
            openerDown=sent
            holdTask=Task { @MainActor [weak self] in
                do {try await Task.sleep(for:.milliseconds(200))} catch {return}
                guard !Task.isCancelled else {return}
                self?.qualifyHold(sent)
            }
        case .up:
            guard let down=openerDown,sent>=down else {return}
            let tap = !qualified
            if let capture=resetOpener() {
                lastAction="Talk released"
                onTalkEnd?(capture)
            } else if tap {
                perform(.reveal,sent:down)
            }
        }
    }

    func qualifyHold(_ down:UInt64) {
        guard openerDown == down,!qualified,let start=onTalkStart,onTalkEnd != nil else {return}
        qualified=true
        guard let capture=start() else {return} // Declined holds are not taps.
        guard openerDown == down else {onTalkCancel?(capture);return}
        captureID=capture
        received+=1
        lastAction="Talk started"
    }

    @discardableResult private func resetOpener() -> UUID? {
        helperRelease.stop()
        holdTask?.cancel()
        holdTask=nil
        openerDown=nil
        qualified=false
        defer {captureID=nil}
        return captureID
    }

    func cancelOpener() {
        // A lost registration cannot provide a trustworthy release. Cancel,
        // never submit a partial recording or turn it into a tap.
        if let capture=resetOpener() {
            lastAction="Talk cancelled"
            onTalkCancel?(capture)
        }
    }

    // The helper bank already filters repeats. A newer delivered down proves
    // that the previous up was missed in transit, even if our timer ran late.
    func helperOpener(_ edge:OpenerEdge,sent:UInt64) {
        guard let chord=plan.open else {return}
        if edge == .down,let previous=openerDown {
            guard sent>previous else {return}
            cancelOpener()
        }
        opener(edge,sent:sent)
        if edge == .down,openerDown==sent {
            helperRelease.start(chord) { [weak self] in
                guard let self,openerDown==sent else {return}
                cancelOpener()
            }
        }
    }

    func installEmergencyStop() {
        let mask:NSEvent.EventTypeMask=[.keyDown,.keyUp]
        if localEscape == nil {
            localEscape=NSEvent.addLocalMonitorForEvents(matching:mask) { [weak self] event in
                let key=EscapeKey(event)
                let consumed=MainActor.assumeIsolated {
                    guard let self else {return false}
                    if let button=NSApp?.keyWindow?.firstResponder as? ShortcutButton,button.armed {
                        self.escapes.reset()
                        return false
                    }
                    return self.handleEscape(key)
                }
                return consumed ? nil : event
            }
        }
        if globalEscape == nil {
            globalEscape=NSEvent.addGlobalMonitorForEvents(matching:mask) { [weak self] event in
                let key=EscapeKey(event)
                MainActor.assumeIsolated { _ = self?.handleEscape(key) }
            }
        }
        guard termination == nil else {return}
        for name in [NSWorkspace.willSleepNotification,NSWorkspace.sessionDidResignActiveNotification] {
            sleepObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.escapes.reset()
                    self?.cancelOpener()
                }
            })
        }
        termination=NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:.main) { [weak self] _ in
            MainActor.assumeIsolated {self?.removeEmergencyStop()}
        }
    }

    // These monitors belong to the app, independent of helper reconnects.
    func removeEmergencyStop() {
        if let localEscape {NSEvent.removeMonitor(localEscape)}
        if let globalEscape {NSEvent.removeMonitor(globalEscape)}
        localEscape=nil
        globalEscape=nil
        if let termination {NotificationCenter.default.removeObserver(termination)}
        termination=nil
        for observer in sleepObservers {NSWorkspace.shared.notificationCenter.removeObserver(observer)}
        sleepObservers.removeAll()
        escapes.reset()
    }

    struct EscapeKey:Sendable {
        let escape:Bool
        let down:Bool
        let repeated:Bool
        let modified:Bool
        let time:TimeInterval

        init(escape:Bool,down:Bool,repeated:Bool=false,modified:Bool=false,time:TimeInterval) {
            self.escape=escape
            self.down=down
            self.repeated=repeated
            self.modified=modified
            self.time=time
        }

        init(_ event:NSEvent) {
            let down=event.type == .keyDown
            self.init(escape:Int(event.keyCode)==kVK_Escape,down:down,repeated:down && event.isARepeat,
                      modified:!event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty,
                      time:event.timestamp)
        }
    }

    @discardableResult func handleEscape(_ key:EscapeKey) -> Bool {
        guard key.escape else {
            if key.down {escapes.reset()}
            return false
        }
        // A user can still be holding Control while cancelling a voice hold.
        if key.modified && openerDown == nil {escapes.reset();return false}
        if key.repeated {return true}
        guard escapes.accept(down:key.down,at:key.time) else {
            if key.down {onEscapePending?()}
            return false
        }
        emergencyStop()
        return true
    }

    private func emergencyStop() {
        escapes.reset()
        resetOpener()
        pending.removeAll()
        if let onEmergencyStop {
            lastAction="Stop all requested"
            onEmergencyStop()
        } else {
            lastAction = "Stop requested"
            NotificationCenter.default.post(name: .init("desktop.task.stop"), object: nil)
        }
    }

    isolated deinit {
        holdTask?.cancel()
        removeEmergencyStop()
        foregroundKeys.end()
        client?.invalidate()
    }

    init(plan initial:ShortcutPlan? = nil) {
        if let initial {plan=initial}
        else if let blob = UserDefaults.standard.data(forKey: store),
           let stored = try? JSONDecoder().decode(ShortcutPlan.self, from: blob), stored.valid {
            plan = stored
        } else { plan = ShortcutPlan() }
        if InstallLocations.preview { plan.retain=false }
        foregroundKeys.onPress = { [weak self] intent in
            guard let self else {return}
            if intent == .reveal {self.opener(.down,sent:DispatchTime.now().uptimeNanoseconds)}
            else {self.perform(intent)}
        }
        foregroundKeys.onOpenerLost = { [weak self] in self?.cancelOpener() }
        foregroundKeys.onRelease = { [weak self] intent in
            if intent == .reveal {self?.opener(.up,sent:DispatchTime.now().uptimeNanoseconds)}
        }
    }

    func configureOnFirstUse() async {
        if plan.open == nil && !plan.retain && !UserDefaults.standard.bool(forKey:firstChoice) {
            var preferred = plan
            preferred.open = .controlSpace
            await commit(preferred,editing:.reveal)
            if plan.open == nil && (!available || client != nil) {
                preferred.open = .alternateSpace
                await commit(preferred,editing:.reveal)
            }
            if plan.open != nil { UserDefaults.standard.set(true,forKey:firstChoice) }
        }
        await sync()
    }

    private func useLocal(_ next: ShortcutPlan, editing: ShortcutIntent?, persist: Bool) {
        guard !next.retain else { notice = "Turn on the helper to keep a shortcut after quitting."; return }
        let result = foregroundKeys.bank.install(next)
        guard result == .applied else {
            let target = editing ?? .reveal
            noticeTarget = target
            let busy = next[target]?.display ?? "This shortcut"
            let retained = active ? plan[target].map { " \($0.display) is still active." } ?? "" : ""
            notice = "\(busy) is busy." + retained + " " + (next[target]?.conflictHint ?? "Try another combination.")
            return
        }
        if let old=plan.open,next.open?.matches(old) != true {cancelOpener()}
        inProcess = true
        active = true
        notice = nil
        plan = next
        if persist, let data = try? JSONEncoder().encode(next) { UserDefaults.standard.set(data,forKey:store) }
    }

    private func endLocal() {
        cancelOpener()
        foregroundKeys.end()
        inProcess = false
        active = false
    }

    var available: Bool {
        !InstallLocations.preview && SMAppService.agent(plistName: HelperChannel.plistName).status == .enabled
    }

    func sync(retry: Bool = false) async {
        guard !changing else { return }
        if !available {
            if inProcess { return }
            if client != nil { disconnect() }
            if !plan.retain { useLocal(plan,editing:nil,persist:false) }
            return
        }
        if inProcess { endLocal() }
        if !active {
            if !retry { retried = false }
            await commit(plan)
        }
    }

    func disconnect() {
        endLocal()
        connectionID = UUID()
        client?.invalidate()
        client = nil
        active = false
        pending.removeAll()
    }

    private func dropped(_ id: UUID) {
        guard connectionID == id else { return }
        disconnect()
        notice = "The helper disconnected. You can still use the Assistant menu."
        guard !retried else { return }
        retried = true
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await sync(retry: true)
        }
    }

    private func receive(_ event:Delivery, revision:Int, sent:UInt64, connection:UUID) {
        guard connectionID == connection else {return}
        if changing && revision == plan.revision+1 {
            // Both edges can arrive before the registration acknowledgement.
            pending.append((event,revision,sent))
            return
        }
        guard revision == plan.revision else {return}
        switch event {
        case .action(let intent): perform(intent,sent:sent)
        case .opener(let edge):
            helperOpener(edge,sent:sent)
        }
    }

    func perform(_ intent: ShortcutIntent, sent: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        received += 1
        switch intent {
        case .reveal:
            lastAction = "Assistant opened"
            reveal?(sent)
        case .stop:
            emergencyStop()
        }
    }

    func edit(_ intent: ShortcutIntent, chord: Chord?) {
        noticeTarget = intent
        var updated = plan
        updated[intent] = chord
        if !updated.valid {
            notice = "Use a different combination for each shortcut, with Command, Control or Option."
            return
        }
        Task { await commit(updated, editing: intent) }
    }

    func keep(_ yes: Bool) {
        var updated = plan
        updated.retain = yes
        Task { await commit(updated) }
    }

    func restoreDefaults() async -> Bool {
        guard !changing else { return false }
        var defaults = ShortcutPlan(revision: plan.revision)
        if plan == defaults { return true }
        if available {
            await commit(defaults, editing: .stop)
            return plan.open == nil && plan.stop == .defaultStop && !plan.retain
        }
        // A disabled retained helper must acknowledge removal before it can start again.
        guard !plan.retain, plan.revision < Int.max - 1 else {
            noticeTarget = .reveal
            notice = "Enable the helper to remove its saved shortcut."
            return false
        }
        defaults.revision += 1
        useLocal(defaults,editing:.stop,persist:true)
        return plan == defaults
    }

    func prepareForDisable() async -> Bool {
        guard available else { disconnect(); return true }
        if plan.retain {
            var updated = plan
            updated.retain = false
            await commit(updated)
            if plan.retain { return false }
        }
        disconnect()
        return true
    }

    private func commit(_ change: ShortcutPlan, editing: ShortcutIntent? = nil) async {
        guard !changing, change.revision == plan.revision, change.valid, change.revision < Int.max - 1 else { return }
        guard available else {
            if client != nil { disconnect() }
            var next = change
            next.revision += 1
            useLocal(next,editing:editing,persist:true)
            return
        }
        if inProcess { endLocal() }
        changing = true
        defer { changing = false }
        var next = change
        next.revision += 1
        if client == nil {
            let id = UUID()
            connectionID = id
            do {
                client = try ShortcutClient(receive: { [weak self] intent, revision, sent in
                    self?.receive(.action(intent), revision: revision, sent: sent, connection: id)
                }, opener: { [weak self] edge,revision,sent in
                    self?.receive(.opener(edge),revision:revision,sent:sent,connection:id)
                }, lost: { [weak self] in self?.dropped(id) })
            } catch {
                notice = "Couldn’t verify the signed helper."
                return
            }
        }
        guard let client else { return }
        let id = connectionID
        let result = await client.apply(next)
        guard id == connectionID else { return }
        switch result {
        case .applied:
            if let old=plan.open,next.open?.matches(old) != true {cancelOpener()}
            plan = next
            active = true
            notice = nil
            if let blob = try? JSONEncoder().encode(next) { UserDefaults.standard.set(blob, forKey: store) }
            for (event,revision,sent) in pending {
                receive(event,revision:revision,sent:sent,connection:id)
            }
        case .conflict:
            let name = editing ?? (next.open != nil ? .reveal : .stop)
            noticeTarget = name
            notice = "This shortcut is in use. " + (next[name]?.conflictHint ?? "Try another combination.")
        case .invalid:
            notice = "Use a different combination for each shortcut."
        case .launchUnavailable:
            noticeTarget = .reveal
            notice = "The helper couldn’t verify this app for launch after quit. Check the installation and try again."
        case .stale, .timeout, .unavailable:
            disconnect()
            notice = "The helper didn’t confirm the change. Check the connection and try again."
        }
        pending.removeAll()
    }
}

private final class ShortcutButton: NSButton {
    var capture: ((Chord?) -> Void)?
    var saved = "Record shortcut"
    private(set) var armed = false
    override var acceptsFirstResponder: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        focusRingType = .exterior
        target = self
        action = #selector(begin)
    }
    required init?(coder: NSCoder) { nil }

    @objc private func begin() {
        if armed { end(); return }
        guard window?.makeFirstResponder(self) == true else { return }
        armed = true
        title = "Press shortcut…"
    }
    private func end() {
        armed = false
        title = saved
    }
    func display(_ text: String) {
        saved = text
        if !armed { title = saved }
    }
    override func resignFirstResponder() -> Bool {
        end()
        return super.resignFirstResponder()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard armed, window?.isKeyWindow == true, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        keyDown(with: event)
        return true
    }
    override func keyDown(with event: NSEvent) {
        guard armed else { super.keyDown(with: event); return }
        guard !event.isARepeat else { return }
        let code = Int(event.keyCode)
        if code == kVK_Escape { end(); return }
        if code == kVK_Delete || code == kVK_ForwardDelete { end(); capture?(nil); return }
        var modifiers: UInt32 = 0
        for (flag, mask): (NSEvent.ModifierFlags, Int) in [(.command, cmdKey), (.option, optionKey), (.control, controlKey), (.shift, shiftKey)] {
            if event.modifierFlags.contains(flag) { modifiers |= UInt32(mask) }
        }
        let special = [kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_LeftArrow: "←",
                       kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓"]
        let label = special[code] ?? event.characters(byApplyingModifiers: [])?.uppercased() ?? ""
        let chord = Chord(code: UInt32(code), modifiers: modifiers, label: label)
        end()
        capture?(chord)
    }
}

private struct ChordRecorder: NSViewRepresentable {
    let intent: ShortcutIntent
    let controller: ShortcutController
    func makeNSView(context: Context) -> ShortcutButton {
        let button = ShortcutButton()
        button.setAccessibilityLabel(intent == .reveal ? "Record open shortcut" : "Record stop shortcut")
        button.toolTip = "Click and press a combination. Escape cancels. Delete clears."
        button.capture = { controller.edit(intent, chord: $0) }
        return button
    }
    func updateNSView(_ button: ShortcutButton, context: Context) {
        button.isEnabled = !controller.changing
        button.display(controller.plan[intent]?.display ?? "Record shortcut")
    }
}

struct ShortcutRow: View {
    @Environment(ShortcutController.self) private var controller
    let id: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if id == "retainShortcut" && InstallLocations.preview {
                Text("Keep Cloudy open to use the shortcut in this preview.").font(.caption).foregroundStyle(.secondary)
            } else if id == "retainShortcut" {
                Toggle("Keep open shortcut after quitting",
                       isOn: Binding(get: { controller.plan.retain }, set: { controller.keep($0) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .disabled(!controller.available || !controller.active || controller.plan.open == nil || controller.changing)
                Text("The helper can open this app after you quit. Stop is released at quit.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                let intent: ShortcutIntent = id == "openKey" ? .reveal : .stop
                HStack {
                    Text(intent == .reveal ? "Open assistant" : "Stop task")
                    Spacer()
                    if controller.plan[intent] != nil {
                        Button("Clear") { controller.edit(intent, chord: nil) }
                            .disabled(controller.changing)
                            .accessibilityLabel(intent == .reveal ? "Clear open shortcut" : "Clear stop shortcut")
                    }
                    ChordRecorder(intent: intent, controller: controller).frame(width: 152, height: 28)
                }
                if id == "openKey" {
                    Text("Tap to open, hold to talk and release to send. While recording a shortcut, Escape cancels and Delete clears.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let notice = controller.notice, controller.noticeTarget == intent {
                    Text(notice).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }.frame(minHeight: 32).animation(.easeOut(duration: 0.1), value: controller.active)
    }
}

struct QuickShortcut: View {
    let store: SettingsStore
    @Environment(ShortcutController.self) private var controller

    var body: some View {
        VStack(alignment:.leading,spacing:3) {
            HStack(spacing:12) {
                RowSymbol(name:"keyboard.fill",hue:0xa089ea)
                Text("Open assistant").font(.system(size:15,weight:.medium,design:.rounded))
                Spacer(minLength:5)
                if controller.plan.open?.matches(.controlSpace) != true {
                    Button("Use ⌃Space") { controller.edit(.reveal,chord:.controlSpace) }
                        .buttonStyle(SoftButton()).help("Try Control–Space")
                        .accessibilityLabel("Use Control Space").disabled(controller.changing)
                }
                ChordRecorder(intent:.reveal,controller:controller).frame(width:124,height:28)
            }.frame(minHeight:36)
            if let notice = controller.notice, controller.noticeTarget == .reveal {
                HStack {
                    Text(notice).font(.callout).fixedSize(horizontal:false,vertical:true)
                    Spacer()
                    if controller.plan.open?.matches(.alternateSpace) != true {
                        Button("Try ⌃⇧Space") { controller.edit(.reveal,chord:.alternateSpace) }.buttonStyle(SoftButton())
                    }
                }
            } else if controller.active, let key = controller.plan.open {
                Text("Tap \(key.display) to open" + (controller.plan.retain ? ", even after quitting." : ".") + " While Cloudy is running, hold to talk and release to send.")
                    .font(.system(size:11.5,design:.rounded)).foregroundStyle(.secondary).padding(.leading,40)
            }
        }.padding(.vertical,6)
        .onChange(of:controller.plan.open) { _,_ in
            SelectionAudio.shared.play(.change,enabled:store.enabled("effectSound"))
        }
    }
}
