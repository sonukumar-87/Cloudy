import Carbon.HIToolbox
import Foundation

public enum ShortcutIntent: Int, CaseIterable, Sendable, Codable {
    case reveal = 1, stop
}

/// Hardware edges are transient, never assignable shortcuts. Older helpers
/// ignore the optional registration capability and still send one-shot reveal.
public enum OpenerEdge: Int, Sendable {
    case down = 3, up = 4
}

public struct Chord: Codable, Equatable, Sendable {
    public let code: UInt32
    public let modifiers: UInt32
    public let label: String

    public init(code: UInt32, modifiers: UInt32, label: String) {
        self.code = code
        self.modifiers = modifiers
        self.label = label
    }

    public static let allowedFlags = UInt32(cmdKey | controlKey | optionKey | shiftKey)
    public static let controlSpace = Chord(code:UInt32(kVK_Space),modifiers:UInt32(controlKey),label:"Space")
    public static let alternateSpace = Chord(code:UInt32(kVK_Space),modifiers:UInt32(controlKey|shiftKey),label:"Space")
    public static let defaultStop = Chord(code: UInt32(kVK_ANSI_Period), modifiers: UInt32(cmdKey | shiftKey), label: ".")
    public var valid: Bool {
        code < 128 && modifiers & ~Self.allowedFlags == 0
            && modifiers & UInt32(cmdKey | controlKey | optionKey) != 0
            && !label.isEmpty && label.count <= 12 && !label.contains(where: \.isNewline)
            && ![kVK_Escape, kVK_Delete, kVK_ForwardDelete, kVK_CapsLock, kVK_Function,
                 kVK_Control, kVK_Command, kVK_Option, kVK_Shift, kVK_RightControl, kVK_RightCommand,
                 kVK_RightShift, kVK_RightOption].contains(Int(code))
    }

    public var display: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + label
    }
    public func matches(_ other: Chord) -> Bool { code == other.code && modifiers == other.modifiers }

    public var conflictHint: String {
        if code == kVK_Space && modifiers == cmdKey { return "Check Spotlight in Keyboard Shortcuts." }
        if code == kVK_Space && modifiers == controlKey { return "Check Input Sources in Keyboard Shortcuts." }
        return "Choose a different shortcut or review Keyboard Shortcuts in System Settings."
    }
}

public struct ShortcutPlan: Codable, Equatable, Sendable {
    public var open: Chord?
    public var stop: Chord?
    public var retain: Bool
    public var revision: Int
    // Only set on the outgoing XPC copy, never on the stored or retained plan.
    public fileprivate(set) var openerEdges: Bool?
    public init(open: Chord? = nil, stop: Chord? = .defaultStop, retain: Bool = false, revision: Int = 0) {
        self.open = open
        self.stop = stop
        self.retain = retain
        self.revision = revision
    }
    public subscript(_ intent: ShortcutIntent) -> Chord? {
        get { intent == .reveal ? open : stop }
        set {
            if intent == .reveal { open = newValue; if newValue == nil { retain = false } }
            else { stop = newValue }
        }
    }
    public var valid: Bool {
        guard revision >= 0, revision < Int.max, !retain || open != nil,
              open?.valid != false, stop?.valid != false else { return false }
        if let open, let stop, open.matches(stop) { return false }
        return true
    }

    public var disconnected: Self {
        Self(open: retain ? open : nil, stop: nil, retain: retain, revision: revision)
    }
}

public enum BindingResult: Int, Error, Sendable, Equatable {
    case applied, invalid, conflict, stale, unavailable, timeout, launchUnavailable
}

/// A transaction stages new chords before removing old registrations.
/// A failed change leaves both working chords untouched.
@MainActor
public final class ShortcutBank {
    public typealias Add = (Chord, UInt32) -> Bool
    public typealias Remove = (UInt32) -> Void
    public private(set) var plan = ShortcutPlan(stop: nil)
    private var registered: [ShortcutIntent: UInt32] = [:]
    private var held: [UInt32: ShortcutIntent] = [:]
    private var sequence: UInt32 = 0
    private var installed = false
    private let add: Add
    private let remove: Remove

    public init(add: @escaping Add, remove: @escaping Remove) {
        self.add = add
        self.remove = remove
    }

    public func install(_ next: ShortcutPlan) -> BindingResult {
        guard next.valid else { return .invalid }
        if installed && next.revision <= plan.revision {
            return next == plan ? .applied : .stale
        }
        var staged: [ShortcutIntent: UInt32] = [:]
        var added: [UInt32] = []
        for intent in ShortcutIntent.allCases {
            guard let chord = next[intent] else { continue }
            if let existing = registered.first(where: { plan[$0.key]?.matches(chord) == true }) {
                staged[intent] = existing.value
            } else {
                sequence &+= 1
                guard add(chord, sequence) else {
                    added.forEach(remove)
                    return .conflict
                }
                staged[intent] = sequence
                added.append(sequence)
            }
        }
        for old in registered.values where !staged.values.contains(old) { remove(old) }
        held = held.filter { staged.values.contains($0.key) }
        registered = staged
        plan = next
        installed = true
        return .applied
    }

    /// Disconnect is an internal lifecycle transition, never a new registration from a peer.
    public func disconnect() {
        let retained = plan.disconnected
        for intent in ShortcutIntent.allCases where retained[intent] == nil {
            if let id = registered.removeValue(forKey: intent) { remove(id) }
        }
        // A held opener must not auto-repeat into a launch after quit.
        held = held.filter { registered.values.contains($0.key) }
        plan = retained
    }

    public func press(_ id: UInt32, down: Bool) -> ShortcutIntent? {
        if !down { _ = release(id); return nil }
        guard held[id] == nil, let intent = registered.first(where: { $0.value == id })?.key else { return nil }
        held[id] = intent
        return intent
    }

    /// Match only a genuine down from the same binding. A chord may have
    /// changed roles while held, in which case its release is only cleanup.
    public func release(_ id: UInt32) -> ShortcutIntent? {
        guard let intent = held.removeValue(forKey: id), registered[intent] == id else { return nil }
        return intent
    }

    #if DEBUG
    /// Exercises only the in-process state machine. Does not send system input.
    public func testOpenPress() -> ShortcutIntent? {
        guard let id = registered[.reveal], held[id] == nil else { return nil }
        defer { _ = press(id, down: false) }
        return press(id, down: true)
    }
    #endif

    public func releaseAll() {
        registered.values.forEach(remove)
        registered.removeAll()
        held.removeAll()
        plan = ShortcutPlan(stop: nil)
        installed = false
    }
}

/// Only a fresh press of a retained binding may open the app after quit.
/// Late completion or timeout callbacks are scoped to their own launch.
public struct ShortcutLaunch: Sendable {
    private var request: (id: UUID, chord: Chord)?
    public init() {}

    public mutating func begin(_ plan: ShortcutPlan) -> UUID? {
        guard request == nil, plan.valid, plan.retain, let opener = plan.open else { return nil }
        let id = UUID()
        request = (id, opener)
        return id
    }

    public mutating func cancel(_ id: UUID) {
        if request?.id == id { request = nil }
    }

    public mutating func take(_ plan: ShortcutPlan) -> Bool {
        guard let pending = request else { return false }
        request = nil
        return plan.valid && plan.retain && plan.open?.matches(pending.chord) == true
    }
}

@objc(DesktopAssistantShortcutReceiver)
public protocol ShortcutReceiver {
    func receive(_ intent: Int, revision: Int, sent: UInt64)
}

@objc(DesktopAssistantRegistration)
public protocol RegistrationChannel: HelperHealth {
    func apply(_ encoded: Data, parentBookmark: Data, version: Int, reply: @escaping (Int, Int) -> Void)
    #if DEBUG
    func testReopen(_ revision: Int, reply: @escaping (Bool) -> Void)
    #endif
}

public final class ShortcutInbox: NSObject, ShortcutReceiver, Sendable {
    let callback: @MainActor @Sendable (ShortcutIntent, Int, UInt64) -> Void

    let opener: (@MainActor @Sendable (OpenerEdge, Int, UInt64) -> Void)?

    public init(callback: @escaping @MainActor @Sendable (ShortcutIntent, Int, UInt64) -> Void,
                opener: (@MainActor @Sendable (OpenerEdge, Int, UInt64) -> Void)? = nil) {
        self.callback = callback
        self.opener = opener
    }

    public func receive(_ intent: Int, revision: Int, sent: UInt64) {
        // Queue edges in delivery order, including very short presses.
        if let action = ShortcutIntent(rawValue: intent) {
            DispatchQueue.main.async { self.callback(action, revision, sent) }
        } else if let edge = OpenerEdge(rawValue: intent), let opener {
            DispatchQueue.main.async { opener(edge, revision, sent) }
        }
    }
}

@MainActor
public final class ShortcutClient {
    private let connection: NSXPCConnection
    private let wantsEdges: Bool
    public convenience init(receive: @escaping @MainActor @Sendable (ShortcutIntent, Int, UInt64) -> Void,
                            opener: (@MainActor @Sendable (OpenerEdge, Int, UInt64) -> Void)? = nil,
                            lost: @escaping @MainActor @Sendable () -> Void) throws {
        try self.init(connection: HelperChannel.registrationConnection(), receive: receive, opener: opener, lost: lost)
    }

    init(connection: NSXPCConnection,
         receive: @escaping @MainActor @Sendable (ShortcutIntent, Int, UInt64) -> Void,
         opener: (@MainActor @Sendable (OpenerEdge, Int, UInt64) -> Void)? = nil,
         lost: @escaping @MainActor @Sendable () -> Void) {
        wantsEdges = opener != nil
        self.connection = connection
        connection.remoteObjectInterface = NSXPCInterface(with: RegistrationChannel.self)
        connection.exportedInterface = NSXPCInterface(with: ShortcutReceiver.self)
        connection.exportedObject = ShortcutInbox(callback: receive, opener: opener)
        connection.invalidationHandler = { Task { @MainActor in lost() } }
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
    }

    public func invalidate() {
        connection.invalidationHandler = nil
        connection.interruptionHandler = nil
        connection.invalidate()
    }

    #if DEBUG
    public func testReopen(revision: Int) async -> Bool {
        let (stream, sender) = AsyncStream<Bool>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(3))
            sender.finish()
        }
        defer { timeout.cancel(); sender.finish() }
        guard let remote = connection.remoteObjectProxyWithErrorHandler({ _ in sender.finish() })
                as? RegistrationChannel else { return false }
        remote.testReopen(revision) { allowed in sender.yield(allowed); sender.finish() }
        for await allowed in stream { return allowed }
        return false
    }
    #endif

    public func apply(_ plan: ShortcutPlan) async -> BindingResult {
        var registration = plan
        registration.openerEdges = wantsEdges ? true : nil
        guard plan.valid, let bytes = try? JSONEncoder().encode(registration) else { return .invalid }
        let (stream, sender) = AsyncStream<BindingResult>.makeStream()
        let timer = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            sender.yield(.timeout)
            sender.finish()
        }
        defer { timer.cancel(); sender.finish() }
        guard let remote = connection.remoteObjectProxyWithErrorHandler({ _ in
            sender.yield(.unavailable)
            sender.finish()
        }) as? RegistrationChannel else { return .unavailable }
        // The signed caller supplies only its own application bundle, never a user file.
        var parentBookmark = Data()
        if plan.retain {
            guard Bundle.main.bundleIdentifier == HelperChannel.appID,
                  let bookmark = try? Bundle.main.bundleURL.bookmarkData(options: []),
                  !bookmark.isEmpty, bookmark.count <= 65536 else { return .launchUnavailable }
            parentBookmark = bookmark
        }
        remote.apply(bytes, parentBookmark: parentBookmark, version: HelperChannel.version) { raw, revision in
            sender.yield(revision == plan.revision ? BindingResult(rawValue: raw) ?? .unavailable : .stale)
            sender.finish()
        }
        for await result in stream { return result }
        return .unavailable
    }
}
