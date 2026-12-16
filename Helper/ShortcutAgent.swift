import AppKit
import AssistantShortcutKit
import Carbon.HIToolbox
import OSLog

@MainActor final class ShortcutAgent {
    static let shared = ShortcutAgent()
    private let carbon = CarbonKeys()
    private var current: UUID?
    private weak var connection: NSXPCConnection?
    private var launch = ShortcutLaunch()
    private var openedAt: UInt64 = 0
    private struct Retained: Codable {
        let plan: ShortcutPlan
        let bookmark: Data
    }
    private var retained: Retained?
    private let saved = "shortcut.retained.v2"
    private let log = Logger(subsystem: HelperChannel.serviceID, category: "Reopen")

    /// Resolve only the bundle that contains this exact signed helper. The incoming
    /// interprocess bookmark is temporary. Persist a separate read-only app scope.
    private func makeRetention(_ plan: ShortcutPlan, incoming: Data) -> Retained? {
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: incoming, options: [.withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            // A fresh incoming reference may already need renewal after a rebuild.
            // Always recheck installation and signature, then generate a new record.
            guard HelperChannel.isContainingApp(url, helper: Bundle.main.bundleURL) else {
                let nested = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                let same = url.standardizedFileURL.path == nested.standardizedFileURL.path
                log.error("Installation mismatch, exact parent \(same, privacy: .public), file \(url.isFileURL, privacy: .public), stale \(stale, privacy: .public)")
                return nil
            }
            guard FileManager.default.isReadableFile(atPath: url.appendingPathComponent("Contents/Info.plist").path) else {
                log.error("Bundle unreadable with scoped transfer \(started, privacy: .public)")
                return nil
            }
            try HelperChannel.verifyContainingApp(url)
            let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
            return Retained(plan: plan.disconnected, bookmark: bookmark)
        } catch {
            log.error("Parent retention failed \(String(describing: type(of: error)), privacy: .public) \((error as NSError).code, privacy: .public)")
            return nil
        }
    }

    /// A successful caller must balance access after the launch request completes.
    private func verifiedParent(_ record: Retained) -> URL? {
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: record.bookmark,
                              options: [.withSecurityScope, .withoutUI, .withoutMounting],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, url.startAccessingSecurityScopedResource() else {
                log.error("Stored app access needs refreshing")
                return nil
            }
            do {
                guard HelperChannel.isContainingApp(url, helper: Bundle.main.bundleURL) else {
                    throw ServiceFailure.invalidIdentity
                }
                try HelperChannel.verifyContainingApp(url)
                return url
            } catch {
                url.stopAccessingSecurityScopedResource()
                throw error
            }
        } catch {
            log.error("Stored app verification failed \((error as NSError).code, privacy: .public)")
            return nil
        }
    }

    func start() {
        carbon.onPress = { [weak self] intent in
            guard let self else { return }
            // A disconnected retained opener still launches immediately. Its
            // eventual ready() notification is a tap, never a recording.
            if intent == .reveal, self.connection != nil, self.carbon.bank.plan.openerEdges == true {
                self.forward(.down)
            } else {
                self.deliver(intent)
            }
        }
        carbon.onRelease = { [weak self] intent in
            if intent == .reveal { self?.forward(.up) }
        }
        UserDefaults.standard.removeObject(forKey: "shortcut.retained.v1")
        if let bytes = UserDefaults.standard.data(forKey: saved),
           let record = try? JSONDecoder().decode(Retained.self, from: bytes),
           record.plan.valid, record.plan.retain, record.plan.stop == nil,
           let parent = verifiedParent(record) {
            defer { parent.stopAccessingSecurityScopedResource() }
            if carbon.bank.install(record.plan) == .applied { retained = record }
        }
    }

    func apply(_ plan: ShortcutPlan, bookmark: Data, client: UUID, connection: NSXPCConnection) -> BindingResult {
        if let current, current != client, self.connection != nil { return .unavailable }
        var next: Retained?
        var data: Data?
        if plan.retain {
            guard let record = makeRetention(plan, incoming: bookmark),
                  let bytes = try? JSONEncoder().encode(record),
                  let verified = verifiedParent(record) else { return .launchUnavailable }
            verified.stopAccessingSecurityScopedResource()
            next = record
            data = bytes
        }
        let result = carbon.bank.install(plan)
        guard result == .applied else { return result }
        current = client
        self.connection = connection
        retained = next
        if let data {
            UserDefaults.standard.set(data, forKey: saved)
        } else {
            UserDefaults.standard.removeObject(forKey: saved)
        }
        return .applied
    }

    func ready(_ client: UUID) {
        if current == client && launch.take(carbon.bank.plan) { deliver(.reveal, sent: openedAt) }
    }

    func retire(_ client: UUID) {
        guard current == client else { return }
        self.connection = nil
        current = nil
        carbon.bank.disconnect()
    }

    #if DEBUG
    /// One test press on the currently registered opener. Never post keyboard events.
    private var testing = false
    func scheduleOpenTest(_ client: UUID, revision: Int) -> Bool {
        guard !testing, client == current, carbon.bank.plan.revision == revision,
              let open = carbon.bank.plan.open else { return false }
        testing = true
        Task {
            defer { testing = false }
            try? await Task.sleep(for: .seconds(6))
            guard revision == carbon.bank.plan.revision, carbon.bank.plan.open == open,
                  let intent = carbon.bank.testOpenPress() else { return }
            deliver(intent)
        }
        return true
    }
    #endif

    private func forward(_ edge: OpenerEdge) {
        guard carbon.bank.plan.openerEdges == true, let connection,
              let receiver = connection.remoteObjectProxyWithErrorHandler({ _ in }) as? ShortcutReceiver else { return }
        receiver.receive(edge.rawValue, revision: carbon.bank.plan.revision, sent: DispatchTime.now().uptimeNanoseconds)
    }

    private func deliver(_ intent: ShortcutIntent, sent: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        if let connection, let destination = connection.remoteObjectProxyWithErrorHandler({ _ in }) as? ShortcutReceiver {
            destination.receive(intent.rawValue, revision: carbon.bank.plan.revision, sent: sent)
            return
        }
        guard intent == .reveal, carbon.bank.plan.retain else { return }
        guard let retained, retained.plan == carbon.bank.plan.disconnected,
              let ticket = launch.begin(carbon.bank.plan) else { return }
        openedAt = sent
        guard let parent = verifiedParent(retained) else {
            launch.cancel(ticket)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: parent, configuration: config) { _, error in
            parent.stopAccessingSecurityScopedResource()
            if let error {
                let code = (error as NSError).code
                Task { @MainActor in
                    ShortcutAgent.shared.log.error("Launch request failed \(code, privacy: .public)")
                    ShortcutAgent.shared.launch.cancel(ticket)
                }
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            launch.cancel(ticket)
        }
    }
}

private final class Response: @unchecked Sendable {
    let send: (Int, Int) -> Void
    init(_ callback: @escaping (Int, Int) -> Void) { send = callback }
}

/// A client is attached to the Carbon registrations only after a validated apply.
/// The short-lived health probe never takes ownership of the keyboard bindings.
final class AgentEndpoint: NSObject, RegistrationChannel, @unchecked Sendable {
    let id = UUID()
    weak var channel: NSXPCConnection?
    init(_ connection: NSXPCConnection) { channel = connection }
    #if DEBUG
    func testReopen(_ revision: Int, reply: @escaping (Bool) -> Void) {
        let response = Response { result, _ in reply(result == 1) }
        Task { @MainActor in
            response.send(ShortcutAgent.shared.scheduleOpenTest(id, revision: revision) ? 1 : 0, revision)
        }
    }
    #endif
    func ping(_ token: String, version: Int, reply: @escaping (String, Int) -> Void) {
        reply(version == HelperChannel.version && UUID(uuidString: token) != nil ? token : "", HelperChannel.version)
    }
    func apply(_ encoded: Data, parentBookmark: Data, version: Int, reply: @escaping (Int, Int) -> Void) {
        guard version == HelperChannel.version, encoded.count <= 2048, parentBookmark.count <= 65536,
              let plan = try? JSONDecoder().decode(ShortcutPlan.self, from: encoded), plan.valid,
              plan.retain == !parentBookmark.isEmpty else {
            reply(BindingResult.invalid.rawValue, -1)
            return
        }
        let response = Response(reply)
        Task { @MainActor in
            guard let channel else { response.send(BindingResult.unavailable.rawValue, plan.revision); return }
            let result = ShortcutAgent.shared.apply(plan, bookmark: parentBookmark, client: id, connection: channel)
            response.send(result.rawValue, plan.revision)
            if result == .applied { ShortcutAgent.shared.ready(id) }
        }
    }
}

final class AgentListener: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection channel: NSXPCConnection) -> Bool {
        guard channel.effectiveUserIdentifier == geteuid() else { return false }
        let endpoint = AgentEndpoint(channel)
        let id = endpoint.id
        channel.exportedInterface = NSXPCInterface(with: RegistrationChannel.self)
        channel.exportedObject = endpoint
        channel.remoteObjectInterface = NSXPCInterface(with: ShortcutReceiver.self)
        channel.invalidationHandler = { Task { @MainActor in ShortcutAgent.shared.retire(id) } }
        channel.interruptionHandler = { [weak channel] in channel?.invalidate() }
        channel.resume()
        return true
    }
}
