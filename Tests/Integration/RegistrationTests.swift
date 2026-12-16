import AssistantShortcutKit
import AssistantSystem
import ServiceManagement
import Testing

@MainActor
private final class SimulatedAgent: HelperRegistrationService {
    var status: SMAppService.Status = .notRegistered
    var hasAgent = true
    var afterRegistration: SMAppService.Status = .enabled
    var registrationFailure: ServiceFailure?
    var pingFailure: ServiceFailure?
    var onPing: (@MainActor () async -> Void)?
    var calls: [String] = []

    func register() throws {
        calls.append("register")
        if let registrationFailure { throw registrationFailure }
        status = afterRegistration
    }

    func unregister() async throws {
        calls.append("unregister")
        status = .notRegistered
    }

    func ping() async throws {
        calls.append("ping")
        await onPing?()
        if let pingFailure { throw pingFailure }
    }
}

@MainActor
struct RegistrationTests {
    @Test func observingStateNeverRegistersAHelper() async {
        let agent = SimulatedAgent()
        let model = HelperSettings(service: agent)
        for status in [SMAppService.Status.notRegistered, .notFound, .requiresApproval, .enabled] {
            agent.status = status
            model.refresh()
            #expect(model.status == status)
            #expect(!model.verified)
        }
        #expect(agent.calls.isEmpty)
    }

    @Test func missingAgentCannotStartOrConnect() async {
        let agent = SimulatedAgent()
        agent.status = .notFound
        agent.hasAgent = false
        let model = HelperSettings(service: agent)
        await model.perform(.enable)
        await model.perform(.check)
        await model.perform(.disable)
        #expect(agent.calls.isEmpty)
        #expect(!model.installed)
        #expect(!model.busy)
    }

    @Test func unlistedButPackagedAgentAllowsARegistrationAttempt() async {
        let agent = SimulatedAgent()
        agent.status = .notFound
        let model = HelperSettings(service: agent)
        #expect(model.canEnable)
        #expect(agent.calls.isEmpty)
        await model.perform(.enable)
        #expect(agent.calls == ["register", "ping"])
        #expect(model.verified)
    }

    @Test func explicitOptInAndRemoval() async {
        let agent = SimulatedAgent()
        let model = HelperSettings(service: agent)
        await model.perform(.enable)
        #expect(model.verified)
        #expect(model.installed)
        await model.perform(.check)
        await model.perform(.disable)
        await model.perform(.disable)
        #expect(agent.calls == ["register", "ping", "ping", "unregister"])
        #expect(!model.installed)
        #expect(!model.verified)
        #expect(model.issue == nil)
    }

    @Test func approvalDoesNotConnectUntilAllowed() async {
        let agent = SimulatedAgent()
        agent.afterRegistration = .requiresApproval
        let model = HelperSettings(service: agent)
        await model.perform(.enable)
        await model.perform(.check)
        #expect(model.status == .requiresApproval)
        #expect(agent.calls == ["register"])
        #expect(!model.verified)
        agent.status = .enabled
        model.refresh()
        await model.perform(.check)
        #expect(agent.calls == ["register", "ping"])
        #expect(model.verified)
    }

    @Test func registrationFailureDoesNotStartConnection() async {
        let agent = SimulatedAgent()
        agent.registrationFailure = .invalidIdentity
        let model = HelperSettings(service: agent)
        await model.perform(.enable)
        #expect(agent.calls == ["register"])
        #expect(model.issue == ServiceFailure.invalidIdentity.errorDescription)
        #expect(!model.installed)
        #expect(!model.busy)
    }

    @Test func revocationDuringPingDropsTheReply() async {
        let agent = SimulatedAgent()
        agent.status = .enabled
        agent.onPing = { [weak agent] in agent?.status = .requiresApproval }
        let model = HelperSettings(service: agent)
        await model.perform(.check)
        #expect(model.status == .requiresApproval)
        #expect(!model.verified)
        #expect(!model.busy)
    }

    @Test func retriesAndReentrantChecksAreBounded() async {
        let agent = SimulatedAgent()
        let model = HelperSettings(service: agent)
        agent.pingFailure = .timedOut
        await model.perform(.enable)
        #expect(model.issue == ServiceFailure.timedOut.errorDescription)
        #expect(!model.verified)
        agent.pingFailure = nil
        agent.onPing = { [weak model] in
            guard let model else { return }
            #expect(model.busy)
            await model.perform(.check)
            model.refresh()
        }
        await model.perform(.check)
        #expect(agent.calls == ["register", "ping", "ping"])
        #expect(model.verified)
        #expect(model.issue == nil)
        #expect(!model.busy)
    }
}
