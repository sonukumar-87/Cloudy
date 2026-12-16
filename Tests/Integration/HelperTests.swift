import Foundation
import Security
import Testing
@testable import AssistantShortcutKit

@Test func peerRequirementsAreValid() throws {
    for id in [HelperChannel.serviceID, HelperChannel.appID] {
        let rule = try HelperChannel.peerRequirement(teamID: "ABCDE12345", peerID: id)
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess)
        #expect(requirement != nil)
        #expect(rule.contains("\"\(id)\""))
    }
}

@Test func rejectsMissingIdentity() {
    for team in ["", "-", "invalid", "ABC\"D12345"] {
        #expect(throws: ServiceFailure.invalidIdentity) {
            try HelperChannel.peerRequirement(teamID: team, peerID: HelperChannel.appID)
        }
    }
    #expect(throws: ServiceFailure.invalidIdentity) {
        try HelperChannel.peerRequirement(teamID: "ABCDE12345", peerID: "another.app")
    }
}

private final class Fixture: NSObject, NSXPCListenerDelegate, HelperHealth {
    enum Reply { case wrongToken, oldVersion, never }
    let behavior: Reply
    var delayed: ((String, Int) -> Void)?
    init(_ behavior: Reply) { self.behavior = behavior }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: HelperHealth.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func ping(_ token: String, version: Int, reply: @escaping (String, Int) -> Void) {
        switch behavior {
        case .wrongToken: reply("", version)
        case .oldVersion: reply(token, version - 1)
        case .never: delayed = reply
        }
    }
}

private func exchange(with delegate: NSXPCListenerDelegate, timeout: Duration = .seconds(2)) async throws {
    let listener = NSXPCListener.anonymous()
    listener.delegate = delegate
    listener.resume()
    defer {
        listener.invalidate()
        withExtendedLifetime(delegate) {}
    }
    try await HelperChannel.exchange(NSXPCConnection(listenerEndpoint: listener.endpoint), timeout: timeout)
}

@Test func anonymousXPCRoundTrip() async throws {
    try await exchange(with: HelperDelegate())
}

@Test func mismatchedReplyFails() async {
    await #expect(throws: ServiceFailure.invalidReply) {
        try await exchange(with: Fixture(.wrongToken))
    }
}

@Test func staleVersionFails() async {
    await #expect(throws: ServiceFailure.versionMismatch) {
        try await exchange(with: Fixture(.oldVersion))
    }
}

@Test func unresponsiveHelperTimesOut() async {
    await #expect(throws: ServiceFailure.timedOut) {
        try await exchange(with: Fixture(.never), timeout: .milliseconds(150))
    }
}

@Test func endpointRejectsMalformedRequests() {
    let endpoint = HealthEndpoint()
    endpoint.ping("not a request identifier", version: HelperChannel.version) { token, version in
        #expect(token.isEmpty)
        #expect(version == HelperChannel.version)
    }
    endpoint.ping(UUID().uuidString, version: HelperChannel.version + 1) { token, version in
        #expect(token.isEmpty)
        #expect(version == HelperChannel.version)
    }
}

@Test func cancellationTerminatesPendingCheck() async {
    let task = Task {
        try await exchange(with: Fixture(.never), timeout: .seconds(2))
    }
    try? await Task.sleep(for: .milliseconds(25))
    task.cancel()
    await #expect(throws: CancellationError.self) {
        try await task.value
    }
}

private final class RejectingDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        false
    }
}

@Test func refusedConnectionStopsPromptly() async {
    await #expect(throws: ServiceFailure.unreachable) {
        try await exchange(with: RejectingDelegate())
    }
}

@Test func independentChecksDoNotShareReplies() async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<8 {
            group.addTask { try await exchange(with: HelperDelegate()) }
        }
        try await group.waitForAll()
    }
}

@Test func onlyAcceptTheBundledAgentDefinition() throws {
    let service = HelperChannel.serviceID
    var definition: [String: Any] = [
        "Label": service, "BundleProgram": HelperChannel.program, "MachServices": [service: true]
    ]
    func matches() throws -> Bool {
        let bytes = try PropertyListSerialization.data(fromPropertyList: definition, format: .binary, options: 0)
        return HelperChannel.matchesAgent(bytes)
    }
    #expect(try matches())
    definition["BundleProgram"] = "Other.app/Contents/MacOS/Other"
    #expect(try !matches())
    definition["BundleProgram"] = HelperChannel.program
    definition["MachServices"] = [service: false]
    #expect(try !matches())
    definition["MachServices"] = [service: true]
    definition["ProgramArguments"] = ["unexpected"]
    #expect(try !matches())
    #expect(!HelperChannel.matchesAgent(Data()))
}

@Test func aTestRunnerCannotRegisterTheRealHelper() async {
    await #expect(throws: ServiceFailure.invalidIdentity) {
        try await HelperChannel.verifyEmbeddedHelper()
    }
}
