import Foundation
import Observation
import ServiceManagement

/// Reading status never registers the agent. All changes begin with a user action.
@MainActor
public protocol HelperRegistrationService {
    var status: SMAppService.Status { get }
    var hasAgent: Bool { get }
    func register() async throws
    func unregister() async throws
    func ping() async throws
}

@MainActor
@Observable
public final class HelperSettings {
    private let service: any HelperRegistrationService

    public init(service: any HelperRegistrationService) {
        self.service = service
        self.status = service.status
        self.hasAgent = service.hasAgent
    }

    public private(set) var status: SMAppService.Status = .notRegistered
    public private(set) var hasAgent = false
    public var canEnable: Bool { hasAgent && (status == .notRegistered || status == .notFound) }
    public private(set) var activeAction: Action?
    public var busy: Bool { activeAction != nil }
    public private(set) var verified = false
    public private(set) var issue: String?

    public var installed: Bool { status == .enabled || status == .requiresApproval }

    public var title: String {
        switch activeAction {
        case .enable: return "Enabling helper…"
        case .disable: return "Disabling helper…"
        case .check: return "Checking connection…"
        case nil: break
        }
        if !installed && !hasAgent { return "Helper missing" }
        return switch status {
        case .notRegistered: "Helper is off"
        case .requiresApproval: "Waiting for your approval"
        case .enabled: verified ? "Helper connected" : "Helper enabled"
        case .notFound: "Helper not registered"
        @unknown default: "Check Login Items"
        }
    }

    public var summary: String {
        if let issue { return issue }
        if busy { return "Waiting for a response from macOS." }
        if !installed && !hasAgent { return "Open the complete app bundle to use the helper." }
        switch status {
        case .notRegistered, .notFound:
            return "Enable the background helper to check the connection to your Mac. It starts at login and can be turned off here."
        case .requiresApproval:
            return "Allow Cloudy in Login Items & Extensions, then return here."
        case .enabled:
            return verified ? "The app and helper exchanged a verified reply." : "Run the connection check to confirm the helper can respond."
        @unknown default: return "Check the current status in System Settings."
        }
    }

    public func refresh() {
        guard !busy else { return }
        status = service.status
        hasAgent = service.hasAgent
        verified = false
        issue = nil
    }

    public enum Action { case enable, disable, check }

    public func perform(_ action: Action) async {
        guard !busy else { return }
        activeAction = action
        verified = false
        issue = nil
        defer {
            status = service.status
            hasAgent = service.hasAgent
            if status != .enabled { verified = false }
            activeAction = nil
        }
        do {
            switch action {
            case .enable:
                if service.hasAgent && (service.status == .notRegistered || service.status == .notFound) {
                    try await service.register()
                }
            case .disable:
                guard service.status == .enabled || service.status == .requiresApproval else { return }
                try await service.unregister()
                return
            case .check: break
            }
            guard service.status == .enabled else { return }
            try await service.ping()
            try Task.checkCancellation()
            verified = true
        } catch is CancellationError {
            return
        } catch {
            if error is LocalizedError {
                issue = error.localizedDescription
            } else {
                let failure = error as NSError
                issue = "\(failure.localizedDescription) (\(failure.domain) \(failure.code))"
            }
        }
    }
}
