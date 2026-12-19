#if SWIFT_PACKAGE
import AssistantCore
import AssistantPermissions
import AssistantShortcutKit
import Foundation
import Testing
@testable import DesktopAssistant

private final class Sweep5Memory: UserDefaults {
    private var snapshots: [String: Data] = [:]
    override func data(forKey key: String) -> Data? { snapshots[key] }
    override func set(_ value: Any?, forKey key: String) { snapshots[key] = value as? Data }
}

@MainActor private final class Sweep5Permissions: PermissionSource {
    var states: [Capability: AccessState] = [:]
    var opens: [Capability] = []
    var canOpen = false

    func preflight(_ c: Capability, requested: Bool) -> AccessState { states[c] ?? .denied }
    func request(_ c: Capability) async { Issue.record("Unexpected permission request") }
    func openSettings(_ c: Capability) -> Bool {
        opens.append(c)
        return canOpen
    }
}

@MainActor struct FeatureSweep5Tests {
    @Test func localInputWithHostedRepliesDoesNotRequireAKeyToStart() throws {
        let use = try #require(SpeechKeyUse(live: false, clip: false, replies: true))
        #expect(use.input == nil)
        #expect(use.status(.empty).contains("Replies use System voice."))
        #expect(!use.status(.empty).contains("needs a key to start"))
        #expect(use.status(.locked).contains("Replies may use System voice."))
    }

    @Test func retrySettingsAndReturnToTheOriginalPermission() async {
        let source = Sweep5Permissions()
        let coordinator = PermissionCoordinator(source: source, defaults: Sweep5Memory())
        await coordinator.beginSetup(.screen)
        #expect(!coordinator.guiding)
        #expect(coordinator.message?.contains(Capability.screen.pane) == true)
        source.canOpen = true
        coordinator.openSettings()
        #expect(coordinator.guiding)
        #expect(coordinator.message == nil)
        await coordinator.beginSetup(.monitoring)
        #expect(source.opens == [.screen, .screen])
        source.states[.screen] = .authorized
        coordinator.returned()
        #expect(!coordinator.guiding)
        #expect(coordinator.current == .screen)
        #expect(coordinator.stage == .confirmTarget)
    }

    @Test func postingRevocationIsIndependentOfAccessibility() {
        let source = Sweep5Permissions()
        source.states = [.accessibility: .authorized, .posting: .authorized]
        let coordinator = PermissionCoordinator(source: source, defaults: Sweep5Memory())
        coordinator.select(.accessibility)
        var revoked: [Capability] = []
        coordinator.onRevocation = { revoked.append($0) }
        coordinator.refresh()
        let generation = coordinator.generation
        source.states[.posting] = .denied
        coordinator.returned()
        coordinator.refresh()
        #expect(coordinator.states[.accessibility] == .authorized)
        #expect(coordinator.stage == .confirmTarget)
        #expect(coordinator.message != nil)
        #expect(coordinator.generation == generation + 1)
        #expect(revoked == [.posting])
    }

    @Test func returningAfterRevocationClearsTheSavedConfirmation() {
        let memory = Sweep5Memory()
        let source = Sweep5Permissions()
        let coordinator = PermissionCoordinator(source: source, defaults: memory)
        coordinator.select(.microphone)
        source.states[.microphone] = .authorized
        coordinator.refresh()
        #expect(coordinator.message != nil)
        #expect(coordinator.stage == .confirmTarget)

        source.states[.microphone] = .denied
        coordinator.returned()
        #expect(coordinator.states[.microphone] == .denied)
        #expect(coordinator.message == nil)
        #expect(coordinator.stage == .pane)
        let resumed = PermissionCoordinator(source: source, defaults: memory)
        #expect(resumed.current == .microphone)
        #expect(resumed.stage == .pane)
        source.states[.microphone] = .authorized
        resumed.refresh()
        #expect(resumed.stage == .confirmTarget)
        #expect(source.opens.isEmpty)
    }

    @Test func firstPreflightCorrectsOldConfirmationButPreservesRestart() {
        let memory = Sweep5Memory()
        let source = Sweep5Permissions()
        source.states[.screen] = .authorized
        let coordinator = PermissionCoordinator(source: source, defaults: memory)
        coordinator.select(.screen)
        coordinator.refresh()
        let resumed = PermissionCoordinator(source: source, defaults: memory)
        source.states[.screen] = .unknown
        #expect(resumed.inspect(.screen) == .unknown)
        #expect(resumed.stage == .pane)
        #expect(resumed.generation == 0)
        resumed.show(.restart)
        resumed.returned()
        #expect(resumed.stage == .restart)
        #expect(resumed.awaitingRestart)
    }

    @Test func revocationAfterAlreadyAuthorizedRequestClearsSuccess() async {
        let source = Sweep5Permissions()
        source.states[.microphone] = .authorized
        let coordinator = PermissionCoordinator(source: source, defaults: Sweep5Memory())
        await coordinator.request(.microphone)
        #expect(coordinator.message != nil)
        source.states[.microphone] = .restricted
        #expect(coordinator.inspect(.microphone) == .restricted)
        #expect(coordinator.message == nil)
        #expect(coordinator.stage == .pane)
    }

    @Test func tourKeepsOneStopForIndependentlyMissingPostingAccess() {
        var states: [Capability: AccessState] = [
            .screen: .denied, .accessibility: .authorized, .posting: .denied, .monitoring: .authorized
        ]
        var tour = AccessTour(start: .screen, states: states)
        #expect(tour.pending == [.screen, .posting])
        states[.screen] = .authorized
        tour.advance(states: states)
        #expect(tour.current == .posting)
        tour.advance(states: states)
        #expect(tour.current == .posting)
        states[.posting] = .authorized
        tour.advance(states: states)
        #expect(tour.pending.isEmpty)
    }

    @Test func tourRechecksCurrentSharedPaneWithoutCountingItTwice() {
        for first in [Capability.accessibility, .posting] {
            let other: Capability = first == .accessibility ? .posting : .accessibility
            var states: [Capability: AccessState] = [
                first: .denied, other: .unknown, .screen: .authorized, .monitoring: .authorized
            ]
            var tour = AccessTour(start: first, states: states)
            #expect(tour.pending == [first])
            states[first] = .authorized
            tour.advance(states: states)
            #expect(tour.pending == [other])
            #expect(tour.index == 1 && tour.total == 1)
            let advanced = tour.advance(states: states)
            #expect(!advanced)
            states[other] = .authorized
            tour.advance(states: states)
            #expect(tour.pending.isEmpty)
        }
    }

    @Test func skippingSharedPaneSkipsBothChecks() {
        let states: [Capability: AccessState] = [
            .accessibility: .denied, .posting: .denied, .screen: .denied, .monitoring: .restricted
        ]
        var tour = AccessTour(start: .posting, states: states)
        tour.advance(states: states, skip: true)
        #expect(tour.pending == [.screen])
    }

    @Test func tourRechecksUnvisitedSharedPaneWithoutAddingStops() {
        var states: [Capability: AccessState] = [
            .screen: .denied, .accessibility: .denied, .posting: .unknown, .monitoring: .restricted
        ]
        var tour = AccessTour(start: .screen, states: states)
        #expect(tour.pending == [.screen, .accessibility])
        states[.accessibility] = .authorized
        tour.advance(states: states, skip: true)
        #expect(tour.pending == [.posting])
        #expect(tour.index == 2)
        #expect(tour.total == 2)
        states[.posting] = .restricted
        #expect(AccessTour(start: .screen, states: states).pending == [.screen])
        states[.posting] = nil
        #expect(AccessTour(start: .screen, states: states).pending == [.screen])
    }

    @Test func staleNavigationPreservesPrivateModeAndRechecksTabVisibility() {
        let memory = Sweep5Memory()
        let first = SettingsStore(defaults: memory)
        let second = SettingsStore(defaults: memory)
        #expect(first.set("workMode", "Private"))
        second.page = .appearance
        #expect(second.revision == first.revision + 1)
        first.reload()
        #expect(first.page == .appearance)
        #expect(SettingsStore(defaults: memory).value("workMode") == "Private")

        #expect(first.set("developer", "1"))
        second.page = .developer
        #expect(second.page == .developer)
        #expect(first.set("developer", "0"))
        second.page = .developer
        #expect(second.page == .general)
        #expect(second.revision == first.revision)
    }

    @Test func choosingFolderPreservesChangesMadeWhilePickerWasOpen() {
        let memory = Sweep5Memory()
        let picker = SettingsStore(defaults: memory)
        let other = SettingsStore(defaults: memory)
        other.page = .record
        #expect(other.set("workMode", "Private"))
        let directory = FileManager.default.temporaryDirectory
        #expect(picker.chooseFolder(directory))
        let reopened = SettingsStore(defaults: memory)
        #expect(reopened.folder == directory.standardizedFileURL)
        #expect(reopened.page == .record)
        #expect(reopened.value("workMode") == "Private")
        #expect(reopened.revision == other.revision + 1)
    }

    @Test func instantTypingPreservesDelayAcrossSettingsWindows() {
        let memory = Sweep5Memory()
        let first = SettingsStore(defaults: memory)
        let second = SettingsStore(defaults: memory)
        #expect(first.set("delay", "0.75"))
        #expect(second.set("instant", "1"))
        #expect(!first.set("delay", "2"))
        #expect(first.revision == second.revision)
        #expect(second.set("instant", "0"))
        let reopened = SettingsStore(defaults: memory)
        #expect(!reopened.enabled("instant"))
        #expect(reopened.value("delay") == "0.75")
    }

    @Test func rebindHeldOpenerThenQuitWithRetention() throws {
        var bindings: [UInt32: Chord] = [:]
        let bank = ShortcutBank(add: { chord, id in
            bindings[id] = chord
            return true
        }, remove: { bindings[$0] = nil })
        let initial = ShortcutPlan(open: .controlSpace, retain: true, revision: 1)
        #expect(bank.install(initial) == .applied)
        let old = try #require(bindings.first { $0.value == .controlSpace }?.key)
        #expect(bank.press(old, down: true) == .reveal)
        let replacement = ShortcutPlan(open: .alternateSpace, retain: true, revision: 2)
        #expect(bank.install(replacement) == .applied)
        #expect(bank.release(old) == nil)
        #expect(bank.press(old, down: true) == nil)
        let current = try #require(bindings.first { $0.value == .alternateSpace }?.key)
        bank.disconnect()
        #expect(bindings == [current: Chord.alternateSpace])
        #expect(bank.press(current, down: true) == .reveal)
        bank.releaseAll()
        #expect(bindings.isEmpty)
    }

    @Test func verticallyStraddlingWindowAfterDisplayRemoval() {
        let side = CGRect(x: -1000, y: 0, width: 1000, height: 800)
        let top = CGRect(x: 0, y: -800, width: 1000, height: 800)
        let base = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let displays = [side, top, base]
        let mouse = CGPoint(x: -50, y: 30)
        let window = CGRect(x: 100, y: -100, width: 400, height: 200)
        #expect(AgentFrame.activeDisplay(displays, window: window, mouse: mouse, keeping: 2) == 2)
        let moved = window.offsetBy(dx: 0, dy: -1)
        #expect(AgentFrame.activeDisplay(displays, window: moved, mouse: mouse, keeping: 2) == 1)
        #expect(AgentFrame.activeDisplay([side, base], window: moved, mouse: mouse, keeping: 2) == 1)
        #expect(AgentFrame.activeDisplay([side, base], window: top, mouse: mouse) == nil)
    }
}
#endif
