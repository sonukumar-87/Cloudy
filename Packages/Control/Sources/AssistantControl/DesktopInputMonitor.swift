import CoreGraphics
import Foundation
import os

/// The tap only examines our one-use delivery tokens. Unknown origins, reused
/// tokens and tap loss all revoke the session, even while MainActor is busy.
final class DesktopEventGate: Sendable {
    private struct State {
        var next = Int64.random(in: 1...(Int64.max / 2))
        var outstanding: Set<Int64> = []
        var interrupted = false
        var stopped = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let interrupt: @Sendable () -> Void

    init(interrupt: @escaping @Sendable () -> Void) { self.interrupt = interrupt }

    var interrupted: Bool { state.withLock { $0.interrupted } }

    func token(release: Bool) throws -> Int64 {
        try state.withLock { state in
            guard release || (!state.interrupted && !state.stopped) else {
                throw DesktopInputFailure.interrupted
            }
            let token = state.next
            state.next &+= 1
            // Quartz can coalesce motion or deliver directly to a process.
            state.outstanding.remove(token &- 1024)
            state.outstanding.insert(token)
            return token
        }
    }

    func observe(_ token: Int64?) {
        let first = state.withLock { state in
            guard !state.interrupted, !state.stopped else { return false }
            if let token, state.outstanding.remove(token) != nil { return false }
            state.interrupted = true
            return true
        }
        if first { interrupt() }
    }

    func stop() {
        state.withLock {
            $0.stopped = true
            $0.outstanding.removeAll()
        }
    }
}

/// The worker owns the source and retains the tap context through invalidation.
/// The only cross-thread operations on the port are Core Foundation's health
/// checks and invalidation. No user event is modified or consumed.
final class DesktopInputMonitor: @unchecked Sendable {
    private let gate: DesktopEventGate
    private let port: CFMachPort
    private let ready = DispatchSemaphore(value: 0)
    private let loop = OSAllocatedUnfairLock<CFRunLoop?>(uncheckedState: nil)

    // Cloudy addresses its own pointer directly to a window. Ordinary
    // hover does not compete with that pointer. Buttons, dragging, typing,
    // wheel input, modifiers and loss of the tap still release all controls.
    static let takeoverEvents: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .tabletPointer, .tabletProximity
        ]
    init(gate: DesktopEventGate) throws {
        let mask = Self.takeoverEvents.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .listenOnly, eventsOfInterest: mask, callback: {
            _, type, event, context in
            if let context {
                let gate = Unmanaged<DesktopEventGate>.fromOpaque(context).takeUnretainedValue()
                let lost = type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
                gate.observe(lost ? nil : event.getIntegerValueField(.eventSourceUserData))
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(gate).toOpaque()) else { throw DesktopInputFailure.access }
        self.port = port
        self.gate = gate
    }

    var healthy: Bool { CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port) }

    func start() throws {
        Thread.detachNewThread { [self] in
            Thread.current.name = "Desktop input interruption"
            Thread.current.qualityOfService = .userInteractive
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0),
                  let current = CFRunLoopGetCurrent() else {
                gate.observe(nil)
                ready.signal()
                return
            }
            CFRunLoopAddSource(current, source, .defaultMode)
            loop.withLockUnchecked { $0 = current }
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            while healthy && !gate.interrupted {
                CFRunLoopRunInMode(.defaultMode, 0.25, false)
            }
            gate.observe(nil)
            CFRunLoopRemoveSource(current, source, .defaultMode)
            loop.withLockUnchecked { $0 = nil }
        }
        guard ready.wait(timeout: .now() + 1) == .success, healthy, !gate.interrupted else {
            stop()
            throw DesktopInputFailure.access
        }
    }

    func stop() {
        gate.stop()
        CFMachPortInvalidate(port)
        loop.withLockUnchecked { if let current = $0 { CFRunLoopStop(current) } }
    }
}
