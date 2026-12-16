import Foundation
import Security

/// No task contents or credentials cross this interface.
@objc(DesktopAssistantHealth)
public protocol HelperHealth {
    func ping(_ token: String, version: Int, reply: @escaping (String, Int) -> Void)
}

public enum ServiceFailure: Error, Equatable, LocalizedError {
    case invalidIdentity, unreachable, timedOut, versionMismatch, invalidReply

    public var errorDescription: String? {
        switch self {
        case .invalidIdentity: "Use the app and helper signed by the same Apple development team."
        case .unreachable: "The helper is unavailable. Check its status in Login Items."
        case .timedOut: "The helper took too long to respond. Try again."
        case .versionMismatch: "The helper needs to be updated. Disable it, then enable it again."
        case .invalidReply: "The helper response could not be verified."
        }
    }
}

public enum HelperChannel {
    public static let appID = "local.desktopassistant.app"
    public static let serviceID = appID + ".agent"
    public static let plistName = serviceID + ".plist"
    public static let version = 3

    static func peerRequirement(teamID: String, peerID: String) throws -> String {
        guard [appID, serviceID].contains(peerID),
              teamID.utf8.count == 10,
              teamID.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) })
        else { throw ServiceFailure.invalidIdentity }
        return "anchor apple generic and identifier \"\(peerID)\" and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    /// Inspect our own immutable signing information, never a peer's self-reported identity.
    private static func requirement(for peer: String) throws -> String {
        var selfCode: SecCode?
        var staticCode: SecStaticCode?
        var signing: CFDictionary?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signing) == errSecSuccess,
              let values = signing as? [String: Any],
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let ownID = values[kSecCodeInfoIdentifier as String] as? String,
              ownID == (peer == serviceID ? appID : serviceID)
        else { throw ServiceFailure.invalidIdentity }
        return try peerRequirement(teamID: team, peerID: peer)
    }

    static let helperPath = "Contents/SharedSupport/DesktopAssistantHelper.app"
    static let program = helperPath + "/Contents/MacOS/DesktopAssistantHelper"

    public static func isContainingApp(_ candidate: URL, helper: URL) -> Bool {
        guard candidate.isFileURL, helper.isFileURL, candidate.pathExtension == "app" else { return false }
        let expected = candidate.standardizedFileURL.appendingPathComponent(helperPath)
        return expected.path == helper.standardizedFileURL.path
            && expected.resolvingSymlinksInPath().path == helper.resolvingSymlinksInPath().path
    }

    static func matchesAgent(_ data: Data) -> Bool {
        guard let properties = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return properties["Label"] as? String == serviceID
            && properties["BundleProgram"] as? String == program
            && properties["MachServices"] as? [String: Bool] == [serviceID: true]
            && properties["Program"] == nil && properties["ProgramArguments"] == nil
    }

    public static var embeddedAgentPresent: Bool {
        let app = Bundle.main.bundleURL
        let url = app.appendingPathComponent("Contents/Library/LaunchAgents/" + plistName)
        guard let data = try? Data(contentsOf: url), matchesAgent(data) else { return false }
        return FileManager.default.isExecutableFile(atPath: app.appendingPathComponent(program).path)
    }

    @concurrent
    public static func verifyEmbeddedHelper() async throws {
        let rule = try requirement(for: serviceID)
        let url = Bundle.main.bundleURL.appendingPathComponent(helperPath)
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard embeddedAgentPresent,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
        else { throw ServiceFailure.invalidIdentity }
    }

    public static func makeListener(delegate: NSXPCListenerDelegate) throws -> NSXPCListener {
        let requirement = try requirement(for: appID)
        let listener = NSXPCListener(machServiceName: serviceID)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = delegate
        return listener
    }

    public static func verifyContainingApp(_ url: URL) throws {
        let rule = try requirement(for: appID)
        var check: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(rule as CFString, [], &check) == errSecSuccess, let check,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], check) == errSecSuccess
        else { throw ServiceFailure.invalidIdentity }
    }

    static func registrationConnection() throws -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: serviceID, options: [])
        connection.setCodeSigningRequirement(try requirement(for: serviceID))
        return connection
    }

    public static func ping() async throws {
        let requirement = try requirement(for: serviceID)
        let connection = NSXPCConnection(machServiceName: serviceID, options: [])
        connection.setCodeSigningRequirement(requirement)
        try await exchange(connection, timeout: .seconds(5))
    }

    static func exchange(_ connection: NSXPCConnection, timeout: Duration) async throws {
        try Task.checkCancellation()
        let request = UUID().uuidString
        let (events, sender) = AsyncThrowingStream<Void, Error>.makeStream()
        connection.remoteObjectInterface = NSXPCInterface(with: HelperHealth.self)
        connection.interruptionHandler = { sender.finish(throwing: ServiceFailure.unreachable) }
        connection.invalidationHandler = { sender.finish(throwing: ServiceFailure.unreachable) }
        let watchdog = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            sender.finish(throwing: ServiceFailure.timedOut)
        }
        defer {
            watchdog.cancel()
            connection.invalidate()
            sender.finish()
        }
        connection.resume()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in
            sender.finish(throwing: ServiceFailure.unreachable)
        }) as? HelperHealth else { throw ServiceFailure.unreachable }
        proxy.ping(request, version: version) { token, remoteVersion in
            if remoteVersion != version {
                sender.finish(throwing: ServiceFailure.versionMismatch)
            } else if token != request {
                sender.finish(throwing: ServiceFailure.invalidReply)
            } else {
                sender.yield(())
                sender.finish()
            }
        }
        for try await _ in events {
            try Task.checkCancellation()
            return
        }
        try Task.checkCancellation()
        throw ServiceFailure.unreachable
    }
}

final class HealthEndpoint: NSObject, HelperHealth {
    func ping(_ token: String, version: Int, reply: @escaping (String, Int) -> Void) {
        let valid = version == HelperChannel.version && UUID(uuidString: token) != nil
        reply(valid ? token : "", HelperChannel.version)
    }
}

public final class HelperDelegate: NSObject, NSXPCListenerDelegate {
    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: HelperHealth.self)
        connection.exportedObject = HealthEndpoint()
        connection.resume()
        return true
    }
}
