#if SWIFT_PACKAGE
import AssistantControl
import AssistantCore
import Foundation
import Testing
@testable import DesktopAssistant

/// Both stores round-trip their normal encoded snapshots without using a defaults domain.
private final class SetupMemoryDefaults: UserDefaults {
    private var snapshots: [String: Data] = [:]
    override func data(forKey key: String) -> Data? { snapshots[key] }
    override func set(_ value: Any?, forKey key: String) { snapshots[key] = value as? Data }
}

private struct SetupNoCredentials: AgentCredentialStore {
    private func unexpected() throws -> Never {
        Issue.record("Setup modes must not access credentials")
        throw CredentialIssue.unavailable
    }
    func load(_ id: AgentCredentialID) throws -> String { try unexpected() }
    func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
        try unexpected()
    }
    func remove(_ id: AgentCredentialID) throws { try unexpected() }
}

@MainActor struct SetupModesTests {
    private typealias Choice = WindowWorkspace.Choice
    private let target = Choice(id: 71, pid: 801, name: "Ledger · Summary")
    private let sibling = Choice(id: 72, pid: 801, name: "Ledger · Details")

    // Stop on the first synthetic observation, before a planner can be invoked.
    @MainActor private final class Surface: WindowSurface {
        var reads = 0
        func readWindow() async throws -> WindowSample {
            reads += 1
            throw WindowWorkspace.Failure.unsupported
        }
        func press(_ index: Int) async throws { Issue.record("Unexpected press") }
        func set(_ index: Int, value: String) async throws { Issue.record("Unexpected edit") }
        func scroll(_ index: Int, down: Bool) async throws { Issue.record("Unexpected scroll") }
        func close() {}
    }

    @MainActor private final class Fixture {
        let defaults = SetupMemoryDefaults()
        let store: SettingsStore
        let profiles: AgentProfiles
        let hub: AgentHub
        let surface: Surface
        let session = ComposerSession(
            run: { _ in Issue.record("Unexpected local action"); throw CancellationError() },
            respond: { _, _, _ in Issue.record("Unexpected foreground request"); throw CancellationError() }
        )

        init(_ mode: String? = nil, managed: Bool = false) throws {
            let store = SettingsStore(defaults: defaults)
            self.store = store
            if let mode { try #require(store.set("workMode", mode)) }
            try #require(store.set("effectSound", "0"))
            let profiles = AgentProfiles(owner: store.profile, defaults: defaults,
                                         credentials: SetupNoCredentials(), includesLocalModel: managed)
            self.profiles = profiles
            let surface = Surface()
            self.surface = surface
            // A non-file URL keeps the bridge away from the real sessions directory.
            let directory = try #require(URL(string: "memory://setup-modes"))
            hub = AgentHub(store: store, directory: directory, profiles: profiles) { _ in surface }
            hub.findTarget = { _ in
                Issue.record("Unexpected window discovery")
                throw WindowDispatch.Failure.missing
            }
            session.hub = hub
            session.runInstant = { _ in Issue.record("Unexpected instant command"); throw CancellationError() }
            session.capture = { _ in Issue.record("Unexpected screen capture"); throw CancellationError() }
            session.readScreen = { _ in Issue.record("Unexpected screen reading"); throw CancellationError() }
        }
    }

    @Test func practiceBackgroundExampleFindsOnlyTheNamedApp() throws {
        let mode = SetupModeView.Mode.background
        let example = mode.practice(pinned: false)
        let request = try #require(WindowDispatch(example.request, automatic: true, lookup: { _ in nil }))
        let sample = Choice(id: 81, pid: 901, name: "TextEdit · Sample")
        let other = Choice(id: 82, pid: 902, name: "Preview · TextEdit")
        #expect(try request.choose([other, sample]) == sample)
        #expect(throws: WindowDispatch.Failure.missing) { try request.choose([other]) }
        #expect(WindowDispatch.scopedGoal(example.request, for: sample) == "Summarize the document")
    }

    @Test func practiceFollowsTheWindowPinAndGuideTakesPrecedence() throws {
        typealias Mode = SetupModeView.Mode
        let unbound = Mode.privateWindow.practice(pinned: false)
        let pinned = Mode.privateWindow.practice(pinned: true)
        #expect(unbound.context.contains("Choose window…"))
        #expect(!pinned.context.contains("Choose window…"))
        for mode in [Mode.foreground, .background] {
            #expect(mode.practice(pinned: true).request == pinned.request)
            #expect(mode.practice(pinned: false).request != pinned.request)
        }
        let guide = Mode.guide.practice(pinned: false)
        #expect(Mode.guide.practice(pinned: true).request == guide.request)
        #expect(guide.request != pinned.request)
        #expect(QuickDestination.preview(guide.request, mode: Mode.guide.rawValue).contains("Guide"))
    }

    @Test func idleComposerNamesOnlyAnExplicitWindowAndNeverThePlanner() throws {
        let f = try Fixture(managed: true)
        defer { f.hub.shutdown() }
        try #require(f.profiles.selected == .onDevice)
        #expect(f.session.targetHint == "Talk or type")
        f.profiles.setLocalOnly(false)
        f.profiles.select(AgentProfile.codex.id)
        try #require(f.profiles.selected == .codex)
        #expect(f.session.targetHint == "Talk or type")
        f.hub.pinned = target
        #expect(f.session.targetHint == "In " + target.name)
        f.hub.pinned = nil
        f.profiles.select(nil)
        #expect(f.session.targetHint == "Talk or type")
    }

    @Test func privateRequiresAPinBeforeInstantOrBackgroundDispatch() async throws {
        let f = try Fixture("Private")
        defer { f.hub.shutdown() }
        let desktop = SimulatedDesktop()
        f.session.injectedWorld = desktop
        try #require(InstantCommand.parse("Scroll down") == .down)
        for goal in ["Scroll down", "Read Ledger in the background"] {
            f.session.draft = goal
            f.session.send(f.store)
            await f.session.waitForTask()
            #expect(f.session.mode == .draft && f.session.draft == goal)
            #expect(f.session.notice.contains("Choose one window"))
            #expect(f.hub.pinned == nil && f.hub.tasks.isEmpty)
        }
        #expect(throws: WindowPlanError.revised) { try f.hub.submitAutomatic("Read", to: target) }
        #expect(desktop.frames == 0 && desktop.performed.isEmpty && f.surface.reads == 0)
    }

    @Test func privateAllowsOnlyThePinnedWindowEvenWithinOneApp() async throws {
        let f = try Fixture("Private")
        defer { f.hub.shutdown() }
        f.hub.pinned = target
        #expect(f.hub.permits(target) && !f.hub.permits(sibling))
        #expect(throws: WindowPlanError.revised) { try f.hub.submit("Read", to: sibling, using: nil) }
        #expect(throws: WindowPlanError.revised) { try f.hub.submitAutomatic("Read", to: sibling) }
        #expect(f.hub.tasks.isEmpty)
        f.session.draft = "Scroll down"
        f.session.send(f.store)
        let job = try #require(f.hub.tasks.first)
        #expect(job.target == target && job.request == "Scroll down")
        await job.waitUntilDone()
        #expect(f.surface.reads == 1 && job.calls == 0 && !job.complete)
        #expect(f.hub.pinned == target && f.hub.latestAutomatic == nil)
    }

    @Test func guidePreemptsPinnedAndInstantActionsAndRefusesWindowJobs() async throws {
        let f = try Fixture("Guide")
        defer { f.hub.shutdown() }
        // CloudyGuide.read checks vision before constructing AgentCapture.
        let textOnly = AgentProfile(name: "Text fixture", baseURL: "http://127.0.0.1:11434/v1",
                                    model: "fixture", vision: false)
        try await f.profiles.save(textOnly, newKey: nil)
        f.profiles.select(textOnly.id)
        try #require(!f.hub.route.vision)
        let desktop = SimulatedDesktop()
        f.session.injectedWorld = desktop
        for pin: Choice? in [nil, target] {
            f.hub.pinned = pin
            f.session.draft = "Scroll down"
            f.session.send(f.store)
            await f.session.waitForTask()
            #expect(f.session.notice == WindowPlanError.foregroundVision.errorDescription)
            #expect(f.session.mode == .draft && f.session.draft.isEmpty)
        }
        #expect(throws: WindowPlanError.revised) { try f.hub.submit("Read", to: target, using: textOnly.id) }
        #expect(throws: WindowPlanError.revised) { try f.hub.submitAutomatic("Read", to: target) }
        #expect(f.hub.tasks.isEmpty && f.surface.reads == 0)
        #expect(desktop.frames == 0 && desktop.performed.isEmpty)
    }

    @Test func pinnedWindowCapturesSmartBindingOnlyForTheSelectedHostedRoute() throws {
        let f = try Fixture(managed: true)
        defer { f.hub.shutdown() }
        f.hub.pinned = target
        try #require(f.profiles.choose(.codex, localOnly: false))
        // Stop synchronously before the first synthetic observation. Only
        // the captured policy and the selected planner are under test here.
        func check(_ id: UUID?, smart: Bool) throws {
            let job = try f.hub.submit("Press Increment", to: target, using: id)
            defer { job.stop() }
            #expect(job.smartBinding == smart && job.profileID == id)
            #expect(!job.external && !job.automatic && job.target == target)
        }
        try check(AgentProfile.codex.id, smart: false)
        f.profiles.setSmartRouting(true)
        try check(AgentProfile.codex.id, smart: true)
        try check(nil, smart: false)
        try #require(f.profiles.choose(nil, localOnly: false))
        try check(nil, smart: true)
        try #require(f.profiles.setLocalOnly(true))
        try check(AgentProfile.onDevice.id, smart: false)
        #expect(throws: WindowPlanError.localOnly) { try f.hub.submit("Read", to: target, using: nil) }
        #expect(f.surface.reads == 0)
    }

    @Test func changingModeRechecksAnExistingJobBeforeRedirection() throws {
        let f = try Fixture()
        defer { f.hub.shutdown() }
        // All changes occur on the main actor before the job's first observation.
        let job = try f.hub.submit("Original", to: target, using: nil)
        f.hub.pinned = sibling
        try #require(f.store.set("workMode", "Private"))
        #expect(throws: WindowPlanError.revised) { try f.hub.redirect("Wrong window", to: job) }
        f.hub.pinned = target
        try #require(f.store.set("workMode", "Guide"))
        #expect(throws: WindowPlanError.revised) { try f.hub.redirect("Act anyway", to: job) }
        #expect(job.request == "Original" && f.surface.reads == 0)
    }

    @Test(arguments: ["Private", "Guide"])
    func restrictedModesRejectSharingEvenThePinnedWindow(_ mode: String) throws {
        let f = try Fixture(mode)
        defer { f.hub.shutdown() }
        f.hub.pinned = target
        for window in [target, sibling] {
            #expect(throws: WindowPlanError.revised) { try f.hub.share(window) }
        }
        #expect(f.hub.tasks.isEmpty && f.hub.sharedWindows.isEmpty)
    }

    @Test func controlsFollowTheLatestActiveAutomaticJobAtEachTransition() throws {
        let f = try Fixture("Background")
        let hub = f.hub
        defer { hub.onChange = {}; hub.shutdown() }
        let other = Choice(id: 73, pid: 802, name: "Counter")
        var targets = [UInt32?]()
        hub.onChange = { [weak hub] in targets.append(hub?.controlledTask?.target.id) }
        let a = try hub.submitAutomatic("Read the totals in Ledger", to: target)
        a.setPace(.slower)
        let b = try hub.submitAutomatic("Read the score in Counter", to: other)
        hub.controlledTask?.setPaused(true)
        #expect(b.paused && !a.paused)
        #expect(throws: WindowPlanError.inUse) { try hub.submitAutomatic("Read again", to: sibling) }
        b.stop()
        #expect(hub.controlledTask === a && a.pace == .slower)
        a.stop()
        #expect(targets == [target.id, other.id, target.id, nil])
        #expect(hub.running == 0 && hub.pinned == nil && f.surface.reads == 0)
    }

    @Test func backgroundRoutesANamedRequestWithoutAnExplicitModePhrase() async throws {
        let f = try Fixture("Background")
        defer { f.hub.shutdown() }
        try #require(f.store.value("workMode") == "Background")
        let goal = "Compare the totals in Ledger"
        try #require(WindowDispatch(goal) == nil)
        let decoy = Choice(id: 73, pid: 802, name: "LedgerPro · Ledger")
        let choices = [decoy, target]
        f.hub.findTarget = { try $0.choose(choices) }
        f.session.draft = goal
        f.session.send(f.store)
        // Automatic dispatch is chosen synchronously only without an injected
        // desktop. Install it before yielding so any foreground fallback is fake.
        let desktop = SimulatedDesktop()
        f.session.injectedWorld = desktop
        await f.session.waitForTask()
        let job = try #require(f.hub.latestAutomatic)
        await job.waitUntilDone()
        #expect(job.target == target && f.hub.tasks.count == 1)
        #expect(f.surface.reads == 1 && job.calls == 0 && !job.complete)
        #expect(f.hub.pinned == nil && f.session.draft.isEmpty && !f.session.agentActive)
        #expect(desktop.frames == 0 && desktop.performed.isEmpty)
    }

    @Test func ambiguousOrMissingAutomaticTargetNeverFallsBackToDesktop() async throws {
        let goal = "Compare the totals in Ledger"
        for choices in [[target, sibling], [Choice]()] {
            let f = try Fixture("Background")
            defer { f.hub.shutdown() }
            f.hub.findTarget = { try $0.choose(choices) }
            f.session.draft = goal
            f.session.send(f.store)
            let desktop = SimulatedDesktop()
            f.session.injectedWorld = desktop
            await f.session.waitForTask()
            let failure: WindowDispatch.Failure = choices.isEmpty ? .missing : .choose
            #expect(f.session.notice == failure.errorDescription && f.session.draft == goal)
            #expect(f.hub.tasks.isEmpty && f.hub.pinned == nil && f.surface.reads == 0)
            #expect(desktop.frames == 0 && desktop.performed.isEmpty)
        }
    }

    @Test func guideInterpretsOnlyInBoundsTopLeftPixels() throws {
        let size = CGSize(width: 320, height: 180)
        let guide = try CloudyGuide("@12.5, 179.5\nChoose the tab.\nThen read the heading.", size: size)
        #expect(guide.point == CGPoint(x: 12.5, y: 179.5))
        #expect(guide.explanation == "Choose the tab. Then read the heading.")
        #expect(try CloudyGuide("@0,0\nStart here.", size: size).point == .zero)
        for marker in ["@none", "@-1,0", "@0,-1", "@320,0", "@0,180", "@x,y", "@1,2,3", "@nan,1"] {
            let response = try CloudyGuide(marker + "\nLook here.", size: size)
            #expect(response.point == nil && response.explanation == "Look here.")
        }
        let batch = #"{"actions":[{"type":"press","index":1}]}"#
        let inert = try CloudyGuide(batch, size: size)
        #expect(inert.point == nil && inert.explanation == batch)
        #expect(throws: AgentFailure.invalid) { try CloudyGuide("@10,20", size: size) }
        #expect(throws: AgentFailure.invalid) { try CloudyGuide(String(repeating: "a", count: 4097), size: size) }
    }

    @Test func codexSelectionPersistsWithoutAKeyAndLocalOnlyRevokesCapturedRoutes() async throws {
        let f = try Fixture(managed: true)
        defer { f.hub.shutdown() }
        func reopen() -> AgentProfiles {
            AgentProfiles(owner: f.store.profile, defaults: f.defaults,
                          credentials: SetupNoCredentials(), includesLocalModel: true)
        }
        #expect(f.profiles.localOnly && !f.profiles.available.contains(.codex))
        f.profiles.setLocalOnly(false)
        f.profiles.select(AgentProfile.codex.id)
        let restored = reopen()
        try #require(restored.selected == .codex)
        #expect(!f.session.allowsHostedRequests)
        #expect(!f.session.usesHostedVoice(f.store))
        #expect(restored.entries.filter { $0 == .codex }.count == 1)
        #expect(try await restored.key(for: .codex) == nil)
        let captured = try f.hub.checkedRoute(using: AgentProfile.codex.id)
        #expect(captured.custom == .codex && !captured.local)
        f.profiles.setLocalOnly(true)
        f.profiles.select(AgentProfile.codex.id)
        #expect(f.profiles.selected == .onDevice && !f.profiles.available.contains(.codex))
        #expect(throws: WindowPlanError.localOnly) { try captured.checkDispatch() }
        for id: UUID? in [nil, AgentProfile.codex.id] {
            #expect(throws: WindowPlanError.localOnly) { try f.hub.submit("Read", to: target, using: id) }
        }
        #expect(f.hub.tasks.isEmpty && f.surface.reads == 0)
        let local = reopen()
        #expect(local.localOnly && local.selected == .onDevice)
        local.speechSettings = f.store
        #expect(local.setLocalOnly(false))
        #expect(reopen().selected == .onDevice)
        #expect(local.choose(.codex, localOnly: false))
        #expect(reopen().selected == .codex)
    }

    @Test func onlyLeavingLocalOnlyRequiresFreshSpeechConsent() throws {
        let f = try Fixture(managed: true)
        defer { f.hub.shutdown() }
        try #require(f.profiles.setLocalOnly(false))
        try #require(f.store.set("spokenStatus", "1"))
        try #require(f.store.set("speechInput", "GPT Live"))
        try #require(f.store.set("speechReply", "Realtime API"))
        // Changing planners without toggling the policy keeps paid choices intact.
        try #require(f.profiles.choose(.codex, localOnly: false))
        #expect(f.session.usesLiveAPI(f.store) && f.session.usesReplyAPI(f.store))
        try #require(f.profiles.setLocalOnly(true))
        #expect(!f.session.usesLiveAPI(f.store) && !f.session.usesReplyAPI(f.store))
        try #require(f.profiles.setLocalOnly(false))
        #expect(f.profiles.selected == .onDevice && f.store.enabled("spokenStatus"))
        #expect(!f.session.usesLiveAPI(f.store) && !f.session.usesReplyAPI(f.store))
        try #require(f.store.set("speechInput", "OpenAI"))
        try #require(f.store.set("speechReply", "OpenAI"))
        #expect(f.session.usesHostedVoice(f.store) && f.session.usesReplyAPI(f.store))
        try #require(f.profiles.setLocalOnly(true))
        try #require(f.profiles.choose(nil, localOnly: false))
        #expect(!f.session.usesHostedVoice(f.store) && !f.session.usesReplyAPI(f.store))
        let saved = SettingsStore(defaults: f.defaults)
        #expect(saved.value("speechInput") == "On this Mac" && saved.value("speechReply") == "On this Mac")
    }
}
#endif
