#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

private final class InteractionDefaults: UserDefaults {
    override func data(forKey defaultName: String) -> Data? { nil }
    override func set(_ value: Any?, forKey defaultName: String) {}
}

@MainActor struct BackgroundInteractionTests {
    /// The fake supplies process identity instead of querying the window server.
    /// Use the real foreground policy on each read and each attempted write.
    @MainActor private final class Surface: WindowSurface {
        let target: WindowWorkspace.Choice
        let bundle: String
        var frontPID: Int32? = 81000
        var frontBundle: String? = "fixture.other"
        var held = false
        var entered = false
        var closes = 0
        var delivered: [WindowOperation] = []
        var afterDelivery: (() -> Void)?

        init(_ id: Int32) {
            bundle = "fixture.app\(id)"
            target = .init(id: UInt32(id), pid: id, name: "App \(id)", bundle: bundle)
        }

        func job(external: Bool = true) -> WindowAgent {
            WindowAgent(target: target, surface: self, provider: "Fixture", profileID: nil,
                        external: external, vision: false, deadline: .seconds(10))
        }

        private func check() throws {
            guard closes == 0 else { throw WindowWorkspace.Failure.closed }
            try WindowWorkspacePolicy.background(pid: target.pid, bundle: bundle, active: false,
                                                 frontPID: frontPID, frontBundle: frontBundle)
        }

        func readWindow() async throws -> WindowSample {
            try check()
            let label=delivered.compactMap { if case .set(2,let value)=$0 {return value};return nil }.last ?? ""
            let evidence=WindowReadback(controls:[
                1:.init(id:1,role:"AXButton",label:"Increment",group:1),
                2:.init(id:2,role:"AXTextField",label:"Label",value:label,group:1),
                4:.init(id:4,role:"AXStaticText",label:"Count \(delivered.count)",group:1)
            ],complete:true)
            return .init(image: Data([1, 2, 3]), text: """
                [#1] AXButton "Increment" (press)
                [#2] AXTextField "Label" value="\(label)" (set)
                [#3] AXScrollBar "Rows" (scroll)
                [#4] AXStaticText "Count \(delivered.count)" (read)
                """, size: CGSize(width: 320, height: 240), readback:evidence)
        }

        private func deliver(_ action: WindowOperation) async throws {
            entered = true
            try await BackgroundInteractionTests.until { !self.held }
            try check()
            delivered.append(action)
            afterDelivery?()
        }

        func press(_ index: Int) async throws { try await deliver(.press(index)) }
        func set(_ index: Int, value: String) async throws { try await deliver(.set(index, value)) }
        func scroll(_ index: Int, down: Bool) async throws { try await deliver(.scroll(index, down)) }
        func close() { closes += 1; held = false }
    }

    private static func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition() {
            guard ContinuousClock.now < end else { throw WindowPlanError.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Enter the production bridge response path, including task-local action receipts.
    /// No network listener, MCP subprocess or provider is required.
    private func call(_ job: WindowAgent, _ snapshot: UUID? = nil,
                      _ actions: [WindowOperation]? = nil) async -> AgentBridgeReply {
        let request = AgentBridgeRequest(tool: snapshot == nil ? .observe : .act,
                                         arguments: .init(workspace: job.id, snapshot: snapshot, actions: actions))
        return await AgentBridge.respond(to: request) { await job.call($0) }
    }

    private func observe(_ job: WindowAgent) async throws -> UUID {
        let result = await call(job)
        try #require(result.ok && result.jpeg != nil)
        let line = try #require(result.text.split(separator: "\n").first)
        return try #require(UUID(uuidString: String(line.dropFirst("Snapshot ".count))))
    }

    @Test func physicalTakeoverStopsDesktopWhileOtherWindowsMakeProgress() async throws {
        let north = Surface(81001), south = Surface(81002)
        let shared = north.job(), local = south.job(external: false)
        defer { shared.stop(); local.stop() }
        let view = try await observe(shared)
        north.held = true
        let pending = Task { await call(shared, view, [.press(1), .wait("Count 1")]) }
        defer { pending.cancel(); north.held = false }
        try await Self.until { north.entered }

        // Inject a foreign input indication directly into the gate. No event tap or device.
        let gate = DesktopEventGate {}
        defer { gate.stop() }
        let token = try gate.token(release: false)
        gate.observe(token)
        #expect(!gate.interrupted)
        let world = SimulatedDesktop()
        let store = SettingsStore(defaults: InteractionDefaults())
        store.set("effectSound", "0")
        let loop = AgentLoop(world: world, store: store) { _, _, emit in
            gate.observe(nil)
            world.interrupted = gate.interrupted
            emit("move 40,50\nfinish [done] Done\n", 0)
            return nil
        }
        await #expect(throws: AgentFailure.interrupted) {
            try await loop.run("Move the pointer", spoken: false)
        }
        #expect(world.performed.isEmpty && world.releases > 0)
        #expect(throws: DesktopInputFailure.interrupted) { try gate.token(release: false) }
        _ = try gate.token(release: true)

        local.run("Label this row") { text, _, picture in
            #expect(picture.isEmpty)
            return text.contains("Count 1") ? #"{"finish":"done","message":"Label updated"}"#
                : #"{"actions":[{"type":"set","index":2,"value":"South"}]}"#
        }
        try await Self.until { !local.active }
        #expect(local.complete && south.delivered == [.set(2, "South")])
        #expect(north.delivered.isEmpty && shared.active)
        let overlap = await call(shared, view, [.scroll(3, true)])
        #expect(!overlap.ok && overlap.receipt?.attempted == 0)
        north.held = false
        let result = await pending.value
        #expect(result.ok && result.jpeg == nil && result.text.contains("Count 1"))
        #expect(north.delivered == [.press(1)])
        #expect(world.performed.isEmpty && gate.interrupted)
    }

    @Test func foregroundSwitchAfterPlanningEndsOnlyTheLocalWindowTask() async throws {
        let surface = Surface(81003)
        let job = surface.job(external: false)
        defer { job.stop() }
        job.run("Increment") { _, _, _ in
            surface.frontPID = surface.target.pid
            return #"{"actions":[{"type":"press","index":1}]}"#
        }
        await job.waitUntilDone()
        #expect(!job.active && !job.complete && job.calls == 1)
        #expect(job.status == WindowWorkspace.Failure.foreground.errorDescription)
        #expect(surface.delivered.isEmpty && surface.closes == 1)
    }

    @Test func sameAppTakesFocusMidBatchAndConsumesTheOldSnapshot() async throws {
        let surface = Surface(81004)
        let job = surface.job()
        defer { job.stop() }
        let original = try await observe(job)
        // A different process of the same application becomes frontmost.
        surface.afterDelivery = { [weak surface] in
            surface?.frontBundle = surface?.bundle.uppercased()
        }
        let failed = await call(job, original, [.press(1), .set(2, "obsolete"), .scroll(3, true)])
        #expect(!failed.ok && failed.jpeg == nil && job.active)
        #expect(failed.text == WindowWorkspace.Failure.foreground.errorDescription)
        #expect(failed.receipt?.state == .partial)
        #expect(failed.receipt?.attempted == 2 && failed.receipt?.acknowledged == 1)
        #expect(surface.delivered == [.press(1)])
        let denied = await call(job)
        #expect(!denied.ok && denied.jpeg == nil)
        surface.frontBundle = "fixture.other"
        surface.afterDelivery = nil
        let replay = await call(job, original, [.press(1)])
        #expect(!replay.ok && replay.receipt?.attempted == 0)
        let fresh = try await observe(job)
        #expect(fresh != original)
        let ok = await call(job, fresh, [.scroll(3, true), .wait("Count 2")])
        #expect(ok.ok && surface.delivered == [.press(1), .scroll(3, true)])
    }

    @Test func losingForegroundIdentityDuringReadbackDoesNotPromiseSafeRetry() async throws {
        let surface = Surface(81005)
        let job = surface.job()
        defer { job.stop() }
        let view = try await observe(job)
        surface.afterDelivery = { [weak surface] in surface?.frontPID = nil }
        let result = await call(job, view, [.press(1)])
        #expect(!result.ok && result.jpeg == nil)
        #expect(result.receipt?.state == .partial)
        #expect(result.receipt?.attempted == 1 && result.receipt?.acknowledged == 1)
        #expect(surface.delivered == [.press(1)])
    }

    private struct NoAccounts: AgentCredentialStore {
        private func unexpected() throws -> Never {
            Issue.record("A pinned MCP conflict must not look up an account")
            throw WindowPlanError.invalid
        }
        func load(_ id: AgentCredentialID) throws -> String { try unexpected() }
        func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
            try unexpected()
        }
        func remove(_ id: AgentCredentialID) throws { try unexpected() }
    }

    @Test func busyPinnedAppNeverFallsBackToDesktopAndStopAllRevokesIt() async throws {
        let defaults = InteractionDefaults()
        let store = SettingsStore(defaults: defaults)
        store.set("effectSound", "0")
        let profiles = AgentProfiles(owner: store.profile, defaults: defaults, credentials: NoAccounts())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bg-" + UUID().uuidString.prefix(8))
        let surface = Surface(81006)
        let hub = AgentHub(store: store, directory: folder, profiles: profiles) { _ in surface }
        defer {
            hub.shutdown()
            try? FileManager.default.removeItem(at: folder)
        }
        let shared = try hub.share(surface.target)
        let view = try await observe(shared)
        surface.held = true
        let pending = Task { await call(shared, view, [.press(1), .scroll(3, false)]) }
        defer { pending.cancel() }
        try await Self.until { surface.entered }

        let desktop = SimulatedDesktop()
        let session = ComposerSession(run: { _ in throw AgentFailure.blocked },
                                      respond: { _, _, _ in throw AgentFailure.blocked })
        session.hub = hub
        session.injectedWorld = desktop
        session.capture = { _ in throw AgentFailure.blocked }
        session.runInstant = { _ in throw AgentFailure.blocked }
        for target in [surface.target, .init(id: 22, pid: surface.target.pid, name: "Sibling")] {
            hub.pinned = target
            #expect(hub.pinnedTask == nil)
            session.notice = ""
            session.draft = "Increment this row"
            session.send(store)
            await session.waitForTask()
            #expect(session.notice == WindowPlanError.inUse.errorDescription)
            #expect(hub.running == 1 && hub.pinned == target)
            #expect(desktop.frames == 0 && desktop.performed.isEmpty)
        }
        hub.pinned = nil
        hub.findTarget = { _ in throw WindowDispatch.Failure.choose }
        session.draft = "Increment in the background"
        session.send(store)
        await session.waitForTask()
        #expect(session.notice == WindowDispatch.Failure.choose.errorDescription)
        #expect(hub.running == 1 && hub.controlledTask == nil)
        #expect(desktop.frames == 0 && desktop.performed.isEmpty)
        #expect(hub.config(shared) != nil)
        hub.pinned = surface.target
        hub.shutdown()
        let result = await pending.value
        #expect(!result.ok && result.jpeg == nil)
        #expect(hub.pinned == nil && hub.running == 0 && hub.config(shared) == nil)
        #expect(surface.closes == 1 && surface.delivered.isEmpty)
        #expect(!shared.active && !shared.complete)
    }

    @Test func foregroundAtFinalDispatchRefusesWriteAndRequiresNewObservation() async throws {
        let surface = Surface(81007)
        let job = surface.job()
        defer { job.stop() }
        let view = try await observe(job)
        surface.held = true
        let pending = Task { await call(job, view, [.set(2, "old"), .press(1)]) }
        defer { pending.cancel() }
        try await Self.until { surface.entered }
        surface.frontPID = surface.target.pid
        surface.held = false
        let refused = await pending.value
        #expect(!refused.ok && refused.receipt?.state == .refused)
        #expect(refused.receipt?.attempted == 1 && refused.receipt?.acknowledged == 0)
        #expect(job.active && job.status == WindowWorkspace.Failure.foreground.errorDescription)
        surface.frontPID = 81000
        let replay = await call(job, view, [.set(2, "old")])
        #expect(!replay.ok && replay.receipt?.attempted == 0)
        #expect(surface.delivered.isEmpty)
        let fresh = try await observe(job)
        let resumed = await call(job, fresh, [.set(2, "new"), .wait("Count 1")])
        #expect(resumed.ok && surface.delivered == [.set(2, "new")])
    }

    @Test func physicalInputCommandsCannotEnterEitherWindowProtocol() throws {
        for type in ["click", "move", "drag", "key", "type", "paste", "activate", "focus"] {
            let actions = #"[{"type":"press","index":1},{"type":"\#(type)","index":2}]"#
            let plan = #"{"actions":\#(actions)}"#
            #expect(throws: WindowPlanError.invalid) { try WindowPlan.parse(plan) }
            let wire = #"{"tool":"act","arguments":{"workspace":"\#(UUID())","snapshot":"\#(UUID())","actions":\#(actions)}}"#
            #expect(throws: (any Error).self) { try AgentBridgeRequest.decode(Data(wire.utf8)) }
        }
    }
}
#endif
