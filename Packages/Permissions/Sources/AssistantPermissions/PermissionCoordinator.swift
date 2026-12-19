import AppKit
import AVFoundation
import ApplicationServices
import Observation

public enum Capability: String, CaseIterable, Codable, Identifiable, Sendable {
    case microphone, screen, accessibility, posting, monitoring
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .microphone: "Microphone"
        case .screen: "Screen recording"
        case .accessibility: "Accessibility"
        case .posting: "Control the pointer and keyboard"
        case .monitoring: "Input monitoring"
        }
    }
    public var purpose: String {
        switch self {
        case .microphone: "Hear your request when you choose voice input."
        case .screen: "See the display you choose for a task."
        case .accessibility: "Recognise controls in the active application."
        case .posting: "Send clicks and keystrokes for an approved task."
        case .monitoring: "Pause the assistant when you take over."
        }
    }
    public var symbol: String {
        switch self {
        case .microphone: "mic"
        case .screen: "rectangle.inset.filled.on.rectangle"
        case .accessibility: "accessibility"
        case .posting: "cursorarrow.click"
        case .monitoring: "keyboard"
        }
    }
    public var pane: String {
        switch self {
        case .microphone: "Microphone"
        case .screen: "Screen & System Audio Recording"
        case .accessibility, .posting: "Accessibility"
        case .monitoring: "Input Monitoring"
        }
    }
    public var paneID: String {
        switch self {
        case .microphone: "Privacy_Microphone"
        case .screen: "Privacy_ScreenCapture"
        case .accessibility, .posting: "Privacy_Accessibility"
        case .monitoring: "Privacy_ListenEvent"
        }
    }
}

public enum AccessState: String, CaseIterable, Sendable {
    case notDetermined, restricted, denied, limited, authorized, unknown
    public var title: String {
        switch self {
        case .authorized: "Allowed"
        case .notDetermined: "Not requested"
        case .restricted: "Restricted"
        case .denied: "Off"
        case .limited: "Limited"
        case .unknown: "Check access"
        }
    }
}

@MainActor public protocol PermissionSource {
    func preflight(_ capability: Capability, requested: Bool) -> AccessState
    func request(_ capability: Capability) async
    func openSettings(_ capability: Capability) -> Bool
}

@MainActor public struct MacPermissions: PermissionSource {
    public init() {}
    public func preflight(_ capability: Capability, requested: Bool) -> AccessState {
        let granted: Bool
        switch capability {
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .authorized
            case .denied: return .denied
            case .notDetermined: return .notDetermined
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        case .screen: granted = CGPreflightScreenCaptureAccess()
        case .accessibility: granted = AXIsProcessTrusted()
        case .posting: granted = CGPreflightPostEventAccess()
        case .monitoring: granted = CGPreflightListenEventAccess()
        }
        return granted ? .authorized : requested ? .unknown : .notDetermined
    }

    public func request(_ capability: Capability) async {
        switch capability {
        case .microphone: _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .screen: _ = CGRequestScreenCaptureAccess()
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .posting: _ = CGRequestPostEventAccess()
        case .monitoring: _ = CGRequestListenEventAccess()
        }
    }

    public func openSettings(_ capability: Capability) -> Bool {
        let root = "x-apple.systempreferences:com.apple.preference.security"
        for suffix in ["?" + capability.paneID, "?Privacy"] {
            if let url = URL(string: root + suffix), NSWorkspace.shared.open(url) { return true }
        }
        return false
    }
}

@MainActor @Observable
public final class PermissionCoordinator {
    private struct Progress: Codable {
        var requested: [String: Date] = [:]
        var current: Capability?
        var checkpoint: GuideStage = .pane
        var pendingRestart = false
    }
    private let defaults: UserDefaults
    private let source: any PermissionSource
    private let key = "desktop.permissionGuide.v1"
    private var progress: Progress
    public private(set) var states: [Capability: AccessState] = [:]
    public private(set) var busy: Capability?
    public private(set) var guiding = false
    public private(set) var message: String?
    public private(set) var stage: GuideStage
    public private(set) var generation: UInt64 = 0
    public var current: Capability? { progress.current }
    public var awaitingRestart: Bool { progress.pendingRestart }
    public var onRevocation: ((Capability) -> Void)?

    public init(source: any PermissionSource = MacPermissions(), defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.source = source
        let data = defaults.data(forKey: key)
        let progress = data.flatMap { try? JSONDecoder().decode(Progress.self, from: $0) } ?? Progress()
        self.progress = progress
        self.stage = progress.checkpoint
    }

    private func save() {
        if let bytes = try? JSONEncoder().encode(progress) { defaults.set(bytes, forKey: key) }
    }

    public func inspect(_ c: Capability) -> AccessState {
        let result = source.preflight(c, requested: progress.requested[c.id] != nil)
        let prior = states[c]
        states[c] = result
        // A saved confirmation can outlive the grant, even on the first check after relaunch.
        if current == c, stage == .confirmTarget, result != .authorized {
            show(.pane)
        }
        if prior == .authorized && result != .authorized {
            generation &+= 1
            onRevocation?(c)
        }
        return result
    }

    public func refresh() {
        guard busy == nil else { return }
        for capability in Capability.allCases { _ = inspect(capability) }
        if let current, states[current] == .authorized {
            guiding = false
            message = current.title + " is available."
            progress.pendingRestart = false
            stage = .confirmTarget
            progress.checkpoint = stage
            save()
        }
    }

    public func select(_ target: Capability) {
        guard busy == nil else { return }
        guiding = false
        progress.current = target
        progress.pendingRestart = false
        message = nil
        stage = .pane
        progress.checkpoint = stage
        save()
    }

    /// A voice command can ask for consent, but never starts recording as a
    /// side effect of accepting a system dialog. Keep this separate from Review.
    public enum VoiceAction: Equatable, Sendable { case record, ready, review, busy }
    public func voiceAction() async -> VoiceAction {
        guard busy == nil else { return .busy }
        switch inspect(.microphone) {
        case .authorized: return .record
        case .notDetermined:
            await request(.microphone)
            if states[.microphone] == .authorized {
                back()
                return .ready
            }
        default: select(.microphone)
        }
        return .review
    }

    public func request(_ c: Capability) async {
        guard busy == nil else { return }
        select(c)
        let status = inspect(c)
        guard status == .notDetermined else {
            if status == .authorized { show(.confirmTarget) }
            message = status == .authorized ? "Access is already enabled." : "Review this permission in System Settings."
            return
        }
        busy = c
        progress.requested[c.id] = Date()
        progress.checkpoint = .recentlyRequested
        stage = .recentlyRequested
        save()
        defer { busy = nil }
        await source.request(c)
        let result = inspect(c)
        if result == .authorized {
            message = c.title + " is available."
            stage = .confirmTarget
        } else {
            message = c == .microphone && result == .denied
                ? "Turn on Cloudy under Microphone in System Settings, then come back here."
                : "Access isn’t confirmed yet. Check the app in System Settings and reopen it if macOS asks."
            stage = .checkAppList
        }
        progress.checkpoint = stage
        save()
    }

    public func openSettings() {
        guard busy == nil, !guiding, let current else { return }
        stage = .pane
        progress.checkpoint = stage
        save()
        guiding = source.openSettings(current)
        message = guiding ? nil : "Open System Settings → Privacy & Security → " + current.pane + "."
    }

    public func show(_ next: GuideStage) {
        guard current != nil, busy == nil, !next.authentication else { return }
        stage = next
        progress.checkpoint = next
        progress.pendingRestart = next == .restart
        message = nil
        save()
    }

    public func returned() {
        guiding = false
        refresh()
    }

    public func back() {
        guard busy == nil else { return }
        progress.current = nil
        progress.checkpoint = .pane
        progress.pendingRestart = false
        message = nil
        stage = .pane
        guiding = false
        save()
    }
}

extension Capability {
    /// Microphone requires an app-initiated prompt. Mac privacy lists can use
    /// a file URL, including via the Add dialog, before the first request.
    public var showsAppForDragging: Bool { self != .microphone }
}

extension PermissionCoordinator {
    public func beginSetup(_ capability: Capability) async {
        guard busy == nil, !guiding else { return }
        select(capability)
        let state = inspect(capability)
        guard state != .authorized && state != .restricted else { return }
        if capability == .microphone && state == .notDetermined {
            await request(capability)
        } else {
            openSettings()
        }
    }
}
