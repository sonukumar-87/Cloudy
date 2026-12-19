import CoreGraphics
import Foundation

/// A live, task-scoped adjustment. Never changes the saved preference or API tier.
public enum TaskPace: String, Sendable { case normal, faster, slower }

public enum DesktopInputFailure: String, LocalizedError, Sendable {
    case inactive = "Start a fresh input session."
    case interrupted = "Input stopped because you took control or monitoring was lost."
    case access = "Check Accessibility and Input Monitoring permissions."
    case focus = "The focused control is protected, unknown or has changed."
    case protectedFocus = "Secure input or a protected control is active."
    case foregroundChanged = "The foreground target changed. Check the current window."
    case focusUnavailable = "The app did not provide a verifiable focused control or window."
    case focusUnknown = "The focused control has no known accessibility role."
    case focusBusy = "Accessibility focus was temporarily unavailable. Check the current window."
    case pointerWindow = "No target window at that point. Locate the control again in the active window."
    case display = "The display or picture changed. Refresh the picture."
    case location = "Choose a point inside the current picture."
    case invalid = "Check the input command and its arguments."
    case timing = "Check the duration or pointer speed."
    case held = "Release held keys and buttons first."
    case key = "That key is unavailable on the current keyboard layout."
    case shortcut = "The system shortcut is disabled or cannot be verified."
    case event = "The input event could not be prepared."
    case busy = "An input command is already running."

    public var errorDescription: String? { rawValue }
    public struct AtLine: LocalizedError {
        public let line: Int
        public let reason: DesktopInputFailure
        public var errorDescription: String? { "Line \(line). \(reason.rawValue)" }
    }
}

enum DesktopEvent: Equatable {
    case key(CGKeyCode, down: Bool, literal: String?)
    case button(CGMouseButton, down: Bool, count: Int)
    case move(CGMouseButton?)
    case scroll(Int32, Int32)
}

struct DesktopKey: Equatable {
    let code: CGKeyCode
    var flags: CGEventFlags = []
}

/// Preparing both halves before a down keeps teardown independent of event
/// allocation, focus, permissions and cancellation. Only a matching up can
/// bypass the interruption latch.
typealias DesktopPost = @MainActor (CGPoint, CGEventFlags) throws -> Void

@MainActor protocol DesktopInputDevice: AnyObject {
    var now: Double { get }
    var doubleClickInterval: Double { get }
    var interrupted: Bool { get }
    func start(_ interrupt: @escaping @MainActor @Sendable () -> Void) throws
    func stop()
    func validate(_ space: PictureSpace, keyboard: Bool, literal: Bool,commandChord:Bool) throws
    func insertSelectionIfSupported(_ text:String) throws -> Bool
    func slider(from:CGPoint,to:CGPoint) -> SliderRecheck?
    func endText()
    func prepare(_ event: DesktopEvent, at point: CGPoint) throws -> DesktopPost
    func key(_ name: String) throws -> DesktopKey
    func key(_ name:String, commandLayer:Bool) throws -> DesktopKey
    func shortcut(_ name: String) throws -> DesktopKey
    func sleep(_ seconds: Double) async throws
}

typealias SliderRecheck = @MainActor () throws -> Void

extension DesktopInputDevice {
    func slider(from:CGPoint,to:CGPoint) -> SliderRecheck? {nil}
    func key(_ name:String,commandLayer:Bool) throws -> DesktopKey {try key(name)}
}

/// One instance per picture/target lease. Arm before requesting commands and
/// stop even if the request fails without producing a command.
@MainActor public final class DesktopInput {
    public private(set) var pointer: CGPoint
    public var interrupted: Bool { device.interrupted }

    private let space: PictureSpace
    private let motion: String
    private let keyDelay: Double
    private let pressMS: Double
    private let symbolic: Bool
    private let guardTarget: @MainActor () throws -> Void
    private let guardButtonDown: @MainActor () throws -> Void
    private let cursor: @MainActor (CGPoint, Double, Bool) -> Void
    private let device: any DesktopInputDevice
    public var pace: TaskPace = .normal
    private var flightHz: Double?
    public func useIndependentPointer(refreshHz: Int) {
        flightHz = Double(min(120, max(60, refreshHz)))
    }
    private var keyPause: Double {
        switch pace {
        case .normal: keyDelay / 1000
        case .faster: 0
        case .slower: max(0.008,keyDelay / 1000)
        }
    }
    private var pressPause: Double {
        switch pace {
        case .normal: pressMS / 1000
        case .faster: min(0.012,pressMS / 1000)
        case .slower: max(0.07,pressMS / 1000)
        }
    }

    private enum State { case idle, armed, stopped }
    private var state = State.idle
    private var executing = false
    private var reviewing = false
    private var reviewCancelled = false
    private var angle = 0.0
    private var lastClick: (button: CGMouseButton, point: CGPoint, time: Double, count: Int)?
    private struct Hold {
        var key: DesktopKey?
        var button: CGMouseButton?
        let up: DesktopPost
    }
    private var holds: [Hold] = []
    private var button: CGMouseButton? { holds.last(where: { $0.button != nil })?.button }
    private var flags: CGEventFlags {
        holds.reduce(into: CGEventFlags()) { $0.formUnion($1.key?.flags ?? []) }
    }

    public convenience init(space: PictureSpace, pointer: CGPoint, motion: String,
                            keyDelay: Double, pressMS: Double, symbolic: Bool,
                            guardTarget: @escaping @MainActor () throws -> Void,
                            guardButtonDown: @escaping @MainActor () throws -> Void = {},
                            cursor: @escaping @MainActor (CGPoint, Double, Bool) -> Void) {
        self.init(space: space, pointer: pointer, motion: motion, keyDelay: keyDelay, pressMS: pressMS,
                  symbolic: symbolic, guardTarget: guardTarget, guardButtonDown: guardButtonDown,
                  cursor: cursor, device: MacInputDevice())
    }

    init(space: PictureSpace, pointer: CGPoint, motion: String, keyDelay: Double, pressMS: Double,
         symbolic: Bool, guardTarget: @escaping @MainActor () throws -> Void,
         guardButtonDown: @escaping @MainActor () throws -> Void = {},
         cursor: @escaping @MainActor (CGPoint, Double, Bool) -> Void, device: any DesktopInputDevice) {
        self.space = space
        self.pointer = pointer
        self.motion = motion
        self.keyDelay = keyDelay
        self.pressMS = pressMS
        self.symbolic = symbolic
        self.guardTarget = guardTarget
        self.guardButtonDown = guardButtonDown
        self.cursor = cursor
        self.device = device
    }

    public func start() throws {
        guard state == .idle else {
            stop()
            throw DesktopInputFailure.inactive
        }
        try Task.checkCancellation()
        guard [space.bounds.width, space.bounds.height, space.size.width, space.size.height]
            .allSatisfy({ $0.isFinite && $0 > 0 }), space.bounds.minX.isFinite, space.bounds.minY.isFinite
        else { throw DesktopInputFailure.display }
        try checkPoint(pointer)
        guard ["Instant", "Balanced", "Deliberate"].contains(motion),
              Self.validTime(keyDelay / 1000), Self.validTime(pressMS / 1000)
        else { throw DesktopInputFailure.timing }
        state = .armed
        do {
            try device.start { [weak self] in self?.stop() }
            try validate()
        } catch {
            stop()
            throw error
        }
    }

    /// End a batch without dropping the event tap while the window settles.
    public func releaseHeldInput() throws {
        while !holds.isEmpty { try pop() }
        device.endText()
    }

    /// Do not add modifiers implicitly for a menu equivalent. Some keyboard
    /// layouts need Option to type the same character, which could invoke a
    /// different action. The caller can choose the verified menu item instead.
    public func supportsMenuKey(_ character:String, virtualKey:Int?,shift:Bool=false,option:Bool=false,
                                command:Bool=true) -> Bool {
        var allowed=CGEventFlags()
        if shift {allowed.insert(.maskShift)}
        if option {allowed.insert(.maskAlternate)}
        guard holds.isEmpty,let key = try? device.key(character,commandLayer:command),
              key.flags.subtracting(allowed).isEmpty else {return false}
        return virtualKey == nil || virtualKey == Int(key.code)
    }

    public func stop() {
        guard state == .armed else { return }
        state = .stopped
        reviewCancelled = true
        // Never guard cleanup against the new target. These prebuilt ups
        // belong to the original downs, even when protection has changed.
        while !holds.isEmpty { try? pop() }
        device.endText()
        device.stop()
    }

    isolated deinit { stop() }

    public func execute(_ command: DesktopCommand) async throws {
        do {
            try checkActive()
            if command.kind == .cancelConfirmation {
                if reviewing { reviewCancelled = true }
                return
            }
            guard !executing else { throw DesktopInputFailure.busy }
            executing = true
            defer { executing = false }
            try await run(command)
            try checkActive()
        } catch {
            stop()
            if let reason = error as? DesktopInputFailure {
                throw DesktopInputFailure.AtLine(line: command.line, reason: reason)
            }
            throw error
        }
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        guard !interrupted else { throw DesktopInputFailure.interrupted }
        guard state == .armed else { throw DesktopInputFailure.inactive }
    }

    private func validate(keyboard: Bool = false, literal: Bool = false,adding:CGEventFlags = []) throws {
        try checkActive()
        try guardTarget()
        try device.validate(space, keyboard: keyboard, literal: literal,
                            commandChord:keyboard && !literal && flags.union(adding).contains(.maskCommand))
        try checkActive()
    }

    private func checkPoint(_ point: CGPoint) throws {
        guard point.x.isFinite, point.y.isFinite, space.contains(point),
              space.bounds.contains(space.global(point)) else { throw DesktopInputFailure.location }
    }

    private func run(_ command: DesktopCommand) async throws {
        let numbers = command.numbers
        guard numbers.allSatisfy(\.isFinite) else { throw DesktopInputFailure.invalid }
        if command.kind != .click { lastClick = nil }
        switch command.kind {
        case .angle:
            guard numbers.count == 1, (-360...360).contains(numbers[0]) else { throw DesktopInputFailure.invalid }
            angle = numbers[0]
            publish()
        case .move, .drag:
            guard command.points.count == 1, numbers.count <= 1 else { throw DesktopInputFailure.invalid }
            let shorthand = command.kind == .drag
            let target = command.points[0]
            try checkPoint(target)
            let duration = try duration(to: target, speed: numbers.first, dragging: shorthand || button != nil)
            if shorthand,holds.isEmpty,flightHz != nil {
                try validate()
                if let recheck=device.slider(from:space.global(pointer),to:space.global(target)) {
                    cursor(pointer,angle,true)
                    defer { publish() }
                    try await move(to:target,duration:duration,visualDrag:true)
                    try validate()
                    try recheck()
                    try await click(.left)
                    return
                }
            }
            if shorthand { try await down(.left, count: 1) }
            try await move(to: target, duration: duration)
            if shorthand { try releaseLast() }
        case .scroll:
            guard (1...2).contains(numbers.count), let dy = Int32(exactly: numbers[0]),
                  let dx = Int32(exactly: numbers.count == 2 ? numbers[1] : 0)
            else { throw DesktopInputFailure.invalid }
            try post(.scroll(dy, dx), at: pointer)
        case .click:
            guard let button = Self.mouse(command.name.isEmpty ? "left" : command.name),
                  numbers.isEmpty, let count = Int(command.options["count"] ?? "1"), (1...2).contains(count)
            else { throw DesktopInputFailure.invalid }
            for _ in 0..<count { try await click(button) }
        case .confirm:
            guard holds.isEmpty else { throw DesktopInputFailure.held }
            guard command.points.count == 1, numbers.count == 1, numbers[0] > 0,
                  Self.validTime(numbers[0] / 1000) else { throw DesktopInputFailure.invalid }
            let target = command.points[0]
            try checkPoint(target)
            reviewing = true
            reviewCancelled = false
            defer { reviewing = false }
            try await move(to: target, duration: duration(to: target, speed: nil, dragging: false))
            try await pause(numbers[0] / 1000)
            try await click(.left)
        case .hold, .press:
            if command.kind == .hold, let mouse = Self.mouse(command.name),
               command.options["key"] == nil {
                try await down(mouse, count: 1)
            } else {
                let held=flags
                let key=try device.key(command.name,commandLayer:held.contains(.maskCommand))
                // Option and Shift needed to *type* a symbol can change the
                // meaning of a shortcut. Do not silently change a chord.
                if !held.isEmpty,MacInputDevice.modifier(Int(key.code)).isEmpty,
                   !key.flags.subtracting(held).intersection([.maskAlternate,.maskShift]).isEmpty {
                    throw DesktopInputFailure.key
                }
                try await down(key)
                if command.kind == .press {
                    try await pause(pressPause, releasing: true)
                    // A shortcut can transfer focus on key-down. Match the
                    // prebuilt key-up even if the previous app has quit.
                    try checkActive()
                    try pop()
                }
            }
        case .hotkey:
            guard holds.isEmpty else { throw DesktopInputFailure.held }
            guard symbolic else { throw DesktopInputFailure.shortcut }
            try await down(device.shortcut(command.name))
            try await pause(pressPause, releasing: true)
            // A system shortcut can transfer focus on key-down. The matched
            // key-up is cleanup, not a new operation on the destination.
            try checkActive()
            try pop()
        case .text:
            guard holds.isEmpty else { throw DesktopInputFailure.held }
            guard TypingLiteral.isValid(command.text) else { throw DesktopInputFailure.invalid }
            defer { device.endText() }
            if command.text.utf16.count <= TypingLiteral.maxUnitsForSelection {
                try validate(keyboard:true,literal:true)
                if try device.insertSelectionIfSupported(command.text) { return }
            }
            // Slice the original spelling at grapheme boundaries. Only group
            // consecutive plain spaces, to avoid double-space substitution.
            let text = command.text
            var start = text.startIndex
            while start < text.endIndex {
                var end = text.index(after: start)
                if text[start] == " " {
                    for _ in 1..<TypingLiteral.maxUnitsPerEvent {
                        guard end < text.endIndex, text[end] == " " else { break }
                        text.formIndex(after: &end)
                    }
                }
                let literal = String(text[start..<end])
                start = end
                try await down(DesktopKey(code: 0), literal: literal)
                try await pause(keyPause)
                try releaseLast(literal: true)
                try await pause(keyPause)
                if keyPause == 0 {
                    await Task.yield()
                    try checkActive()
                }
            }
        case .release:
            guard numbers.isEmpty, command.name.isEmpty, command.text.isEmpty, command.options.isEmpty,
                  command.points.isEmpty else { throw DesktopInputFailure.invalid }
            while let held = holds.last {
                if held.key != nil {try checkActive();try pop()}
                else {try releaseLast()}
            }
        case .sleep, .wait:
            guard numbers.count <= 1, command.kind == .sleep || numbers.count == 1 else {
                throw DesktopInputFailure.timing
            }
            let time = command.kind == .wait ? numbers[0] : (numbers.first ?? 100) / 1000
            guard Self.validTime(time) else { throw DesktopInputFailure.timing }
            try await pause(command.kind == .wait ? max(0, time - device.now) : time)
            try validate()
        default:
            throw DesktopInputFailure.invalid
        }
    }

    private static func mouse(_ name: String) -> CGMouseButton? {
        switch name {
        case "left": .left
        case "right": .right
        case "middle": .center
        default: nil
        }
    }

    private func publish() { cursor(pointer, angle, button != nil) }

    private func post(_ event: DesktopEvent, at point: CGPoint) throws {
        try validate()
        let send = try device.prepare(event, at: space.global(point))
        try checkActive()
        try send(space.global(point), flags)
    }

    /// Hover can briefly invalidate a browser's AX object or window list.
    /// Retry only the read-only preflight. No post or delivery error can
    /// enter this retry path, even when the receiver has already acted.
    private func prepareDown(_ event: DesktopEvent, keyboard: Bool = false,
                             literal: Bool = false, adding: CGEventFlags = []) async throws -> DesktopPost {
        func preflight() throws -> DesktopPost {
            try validate(keyboard: keyboard, literal: literal, adding: adding)
            return try device.prepare(event, at: space.global(pointer))
        }
        do { return try preflight() }
        catch let failure as DesktopInputFailure where
            (failure == .focusBusy || failure == .focusUnknown || failure == .pointerWindow) &&
            !literal && (!keyboard || flags.union(adding).contains(.maskCommand)) {
            try checkActive()
            try await device.sleep(0.020)
            return try preflight()
        }
    }

    private func down(_ mouse: CGMouseButton, count: Int) async throws {
        guard !holds.contains(where: { $0.button == mouse }) else { throw DesktopInputFailure.held }
        let send = try await prepareDown(.button(mouse, down: true, count: count))
        let point = space.global(pointer)
        let up = try device.prepare(.button(mouse, down: false, count: count), at: point)
        // A preflight retry can suspend even after a confirmation countdown.
        // Check the observed window once at delivery, never on a matching up.
        if reviewing && reviewCancelled { throw CancellationError() }
        try guardButtonDown()
        try checkActive()
        reviewing = false
        try send(point, flags)
        holds.append(Hold(button: mouse, up: up))
        publish()
    }

    private func down(_ key: DesktopKey, literal: String? = nil) async throws {
        guard !holds.contains(where: { $0.key?.code == key.code }) else { throw DesktopInputFailure.held }
        let send = try await prepareDown(.key(key.code, down: true, literal: literal),
                                         keyboard: true, literal: literal != nil, adding: key.flags)
        let up = try device.prepare(.key(key.code, down: false, literal: literal), at: space.global(pointer))
        try checkActive()
        try send(space.global(pointer), flags.union(key.flags))
        holds.append(Hold(key: key, up: up))
    }

    private func releaseLast(literal: Bool = false) throws {
        guard let last = holds.last else { throw DesktopInputFailure.held }
        try validate(keyboard: last.key != nil, literal: literal)
        try pop()
    }

    private func pop() throws {
        let last = holds.removeLast()
        try last.up(space.global(pointer), flags)
        if last.button != nil { publish() }
    }

    private func click(_ mouse: CGMouseButton) async throws {
        let now = device.now
        let point = space.global(pointer)
        var count = 1
        if let previous = lastClick, previous.button == mouse,
           now - previous.time <= device.doubleClickInterval,
           hypot(point.x - previous.point.x, point.y - previous.point.y) <= 3 {
            count = previous.count + 1
        }
        try await down(mouse, count: count)
        try await pause(pressPause, releasing: true)
        // Like keyboard shortcuts, a click may legitimately focus another
        // control or close its own window. Its paired up has a bound target.
        try checkActive()
        try pop()
        lastClick = (mouse, point, now, count)
    }

    private static func validTime(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds < Double(Int64.max) / 1e9
    }

    private func pause(_ seconds: Double, releasing: Bool = false) async throws {
        try checkActive()
        var checked = device.now
        let deadline = checked + seconds
        guard Self.validTime(deadline) else { throw DesktopInputFailure.timing }
        while true {
            if reviewing && reviewCancelled { throw CancellationError() }
            let remaining = deadline - device.now
            guard remaining > 0 else { break }
            try await device.sleep(min(remaining, 0.01))
            try checkActive()
            // A down can itself change focus. Only its paired up remains,
            // even if a 30 ms sleep overshoots the periodic focus check.
            if !releasing && !holds.isEmpty && device.now - checked >= 0.04 {
                try validate(keyboard: holds.contains(where: { $0.key != nil }))
                checked = device.now
            }
        }
    }

    private func duration(to point: CGPoint, speed: Double?, dragging: Bool) throws -> Double {
        let a = space.global(pointer), b = space.global(point)
        let distance = hypot(b.x - a.x, b.y - a.y)
        guard distance.isFinite else { throw DesktopInputFailure.location }
        if let speed {
            guard speed.isFinite, speed >= 1, Self.validTime(distance / speed) else {
                throw DesktopInputFailure.timing
            }
            return !dragging && speed > 5200 ? 0 : distance / speed
        }
        if distance == 0 || (pace != .slower && motion == "Instant" && !dragging) { return 0 }
        let deliberate = pace == .slower || (pace == .normal && motion == "Deliberate")
        let rate = deliberate ? 2600.0 : 5200.0
        let base = max(1 / 60.0, 600 * log1p(distance / 100) / log(7) / rate)
        if let hz = flightHz, !dragging && !deliberate {
            return min(pace == .faster ? 0.036 : 0.086, max(1/hz,base * (pace == .faster ? 0.19 : 0.46)))
        }
        return pace == .faster ? base * 0.55 : base
    }

    private func move(to point: CGPoint, duration: Double, visualDrag:Bool=false) async throws {
        let origin = pointer
        let start = device.now
        // Show the actual source first, even on a two-frame fast flight.
        // Only the destination will receive a hover.
        if !visualDrag && flightHz != nil && duration > 0 && button == nil && point != origin {publish()}
        var progress = 0.0
        repeat {
            if duration > 0 {
                let end = start + duration
                try await pause(min(1 / (flightHz ?? 60.0), max(0, end - device.now)))
                let now = device.now
                progress = now >= end ? 1 : (now - start) / duration
            } else { progress = 1 }
            let t = flightHz == nil || button != nil ? progress : progress * progress * (3 - 2 * progress)
            let next = progress >= 1 ? point : CGPoint(x: origin.x + (point.x - origin.x) * t,
                                                       y: origin.y + (point.y - origin.y) * t)
            try checkPoint(next)
            // The route to the target is visual. Don't trigger menus and
            // hover handlers in every window we fly over. A drag is continuous.
            if !visualDrag && (flightHz == nil || button != nil || progress >= 1) { try post(.move(button), at: next) }
            else { try checkActive() }
            pointer = next
            if visualDrag {cursor(pointer,angle,true)} else {publish()}
        } while progress < 1
    }
}
