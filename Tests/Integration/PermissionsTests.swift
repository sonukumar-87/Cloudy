import AssistantPermissions
import Foundation
import Testing

@MainActor private final class SimulatedPermissions: PermissionSource {
    var value: AccessState = .notDetermined
    var requests: [Capability] = []
    var onRequest: (@MainActor () async -> Void)?
    var openings = 0
    func preflight(_ capability: Capability, requested: Bool) -> AccessState { value }
    func request(_ capability: Capability) async {
        requests.append(capability)
        await onRequest?()
    }
    func openSettings(_ capability: Capability) -> Bool {
        openings += 1
        return true
    }
}

@MainActor struct PermissionsTests {
    private func isolated(_ body: @MainActor (SimulatedPermissions, PermissionCoordinator, UserDefaults) async -> Void) async {
        let domain = "local.desktopassistant.grant-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let source = SimulatedPermissions()
        await body(source, PermissionCoordinator(source: source, defaults: defaults), defaults)
    }

    @Test func allThirtyStatesArePassive() async {
        await isolated { source, coordinator, _ in
            var count = 0
            for state in AccessState.allCases {
                source.value = state
                coordinator.refresh()
                for c in Capability.allCases {
                    #expect(coordinator.states[c] == state)
                    #expect(!state.title.isEmpty)
                    count += 1
                }
            }
            #expect(count == 30)
            #expect(source.requests.isEmpty)
            #expect(source.openings == 0)
        }
    }

    @Test func requestsAreSerializedAndCancellationRestoresControls() async {
        await isolated { source, coordinator, _ in
            source.onRequest = { [weak coordinator] in
                guard let coordinator else { return }
                #expect(coordinator.busy == .screen)
                await coordinator.request(.microphone)
                coordinator.openSettings()
                coordinator.back()
            }
            await coordinator.request(.screen)
            #expect(source.requests == [.screen])
            #expect(source.openings == 0)
            #expect(coordinator.busy == nil)
            #expect(coordinator.current == .screen)
            coordinator.openSettings()
            coordinator.openSettings()
            #expect(source.openings == 1)
            coordinator.returned()
            #expect(!coordinator.guiding)
        }
    }

    @Test func restoreCheckpointRechecksInsteadOfRestoringAnOldGrant() async {
        await isolated { source, coordinator, defaults in
            coordinator.select(.screen)
            coordinator.show(.restart)
            let resumed = PermissionCoordinator(source: source, defaults: defaults)
            #expect(resumed.current == .screen)
            #expect(resumed.awaitingRestart)
            #expect(resumed.states.isEmpty)
            source.value = .authorized
            resumed.refresh()
            #expect(!resumed.awaitingRestart)
            #expect(resumed.stage == .confirmTarget)
            resumed.back()
            #expect(resumed.current == nil)
            #expect(resumed.states[.screen] == .authorized)
        }
    }

    @Test func revokeInvalidatesPriorGenerationOnlyOnce() async {
        await isolated { source, coordinator, _ in
            var revoked: [Capability] = []
            coordinator.onRevocation = { revoked.append($0) }
            source.value = .authorized
            _ = coordinator.inspect(.accessibility)
            let before = coordinator.generation
            source.value = .denied
            _ = coordinator.inspect(.accessibility)
            _ = coordinator.inspect(.accessibility)
            source.value = .authorized
            _ = coordinator.inspect(.accessibility)
            #expect(revoked == [.accessibility])
            #expect(coordinator.generation == before + 1)
            #expect(source.requests.isEmpty)
        }
    }

    @Test func everyStageHidesForUntrustedAndProtectedUI() {
        #expect(GuideStage.allCases.count == 25)
        for stage in GuideStage.allCases {
            #expect(!stage.instructions.isEmpty)
            for front in [SettingsFront.other, .authentication] {
                let decision = GuideDecision.decide(stage, front: front, trusted: true, paneMatches: true, targetMatches: true)
                #expect(!decision.visible)
                #expect(!decision.arrow)
            }
            for flags in [(false, true, true), (true, false, true), (true, true, false)] {
                let result = GuideDecision.decide(stage, front: .settings, trusted: flags.0, paneMatches: flags.1, targetMatches: flags.2)
                #expect(!result.visible && !result.arrow)
            }
        }
        #expect(GuideDecision.recovery(.existing) == .removeApp)
        #expect(GuideDecision.recovery(.chooser) == .addTarget)
        #expect(GuideDecision.decide(.scopedList, front: .settings, trusted: true, paneMatches: true, targetMatches: true).arrow)
    }

    @Test func calloutsFlipAndNeverOverlapTheTarget() {
        let screen = CGRect(x: -1440, y: -200, width: 1440, height: 840)
        let left = CGRect(x: -1410, y: 44, width: 26, height: 22)
        let right = CGRect(x: -80, y: 44, width: 26, height: 22)
        #expect(GuidePlacement.position(near: left, in: screen, height: 120)?.frame.minX == left.maxX + 8)
        #expect(GuidePlacement.position(near: right, in: screen, height: 120)?.frame.maxX == right.minX - 8)
        #expect(GuidePlacement.position(near: right, in: .zero, height: 120) == nil)
        #expect(GuidePlacement.position(near: screen, in: screen, height: 120) == nil)
    }
}

extension PermissionsTests {
    @Test func microphoneConsentRequiresAnotherExplicitTapToRecord() async {
        await isolated { source, coordinator, _ in
            source.onRequest = { [weak source, weak coordinator] in
                #expect(await coordinator?.voiceAction() == .busy)
                source?.value = .authorized
            }
            #expect(await coordinator.voiceAction() == .ready)
            #expect(coordinator.current == nil)
            #expect(source.requests == [.microphone])
            #expect(await coordinator.voiceAction() == .record)
            #expect(source.requests.count == 1)
            #expect(source.openings == 0)
        }
    }

    @Test func microphoneDenialAndRestrictionRouteToReviewWithoutReprompting() async {
        await isolated { source, coordinator, _ in
            source.onRequest = { [weak source] in source?.value = .denied }
            #expect(await coordinator.voiceAction() == .review)
            #expect(coordinator.current == .microphone)
            #expect(await coordinator.voiceAction() == .review)
            source.value = .restricted
            #expect(await coordinator.voiceAction() == .review)
            #expect(source.requests == [.microphone])
            #expect(source.openings == 0)
        }
    }
}

extension PermissionsTests {
    @Test func setupGoesStraightToPrivacyListWithoutRequestingOtherCapabilities() async {
        await isolated { source, coordinator, _ in
            for c in Capability.allCases where c != .microphone {
                let before = source.openings
                #expect(c.showsAppForDragging)
                await coordinator.beginSetup(c)
                #expect(coordinator.current == c)
                #expect(coordinator.guiding)
                await coordinator.beginSetup(c)
                #expect(source.openings == before + 1)
                coordinator.returned()
                #expect(!coordinator.guiding)
            }
            #expect(source.requests.isEmpty)
            #expect(!Capability.microphone.showsAppForDragging)
            await coordinator.beginSetup(.microphone)
            #expect(source.requests == [.microphone])
            #expect(source.openings == 4)
            source.value = .denied
            await coordinator.beginSetup(.microphone)
            #expect(source.requests.count == 1)
            #expect(source.openings == 5)
        }
    }

    @Test func setupIsPassiveForRestrictedAndGrantedAccess() async {
        await isolated { source, coordinator, _ in
            for state in [AccessState.restricted, .authorized] {
                source.value = state
                for c in Capability.allCases { await coordinator.beginSetup(c) }
            }
            #expect(source.openings == 0)
            #expect(source.requests.isEmpty)
        }
    }
}

extension PermissionsTests {
    @Test func tourAdvancesOnlyOnConfirmationAndDeduplicatesAccessibility() {
        var states = [Capability:AccessState]()
        var tour = AccessTour(start:.screen, states:states)
        #expect(tour.pending == [.screen, .accessibility, .monitoring])
        for result in [AccessState.unknown, .denied, .limited, .notDetermined] {
            states[.screen] = result
            #expect((!tour.advance(states:states)) == true)
            #expect(tour.current == .screen)
        }
        states[.screen] = .authorized
        #expect((tour.advance(states:states)) == true)
        #expect(tour.index == 2)
        #expect(tour.current == .accessibility)
        #expect((!tour.advance(states:states)) == true)
        #expect((tour.advance(states:states,skip:true)) == true)
        states[.monitoring] = .authorized
        #expect((tour.advance(states:states)) == true)
        #expect(tour.current == nil)
    }
    @Test func tourSkipsGrantedRestrictedAndMicAndStaysByPrivacyPane() {
        let tour = AccessTour(start:.posting, states:[.screen:.authorized,.monitoring:.restricted])
        #expect(tour.pending == [.posting])
        let visible = CGRect(x:-1440,y:-60,width:1440,height:880)
        let window = CGRect(x:-1100,y:20,width:760,height:700)
        let card = AccessTour.position(window:window,area:visible)
        #expect(card.maxX < window.minX+223)
        #expect(card.maxY <= window.maxY-44)
        #expect(visible.contains(card))
        #expect(visible.contains(AccessTour.position(window:nil,area:visible)))
    }
}
