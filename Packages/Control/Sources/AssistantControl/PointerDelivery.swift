import AppKit

/// A move is addressed to the observed app. There is no global mouse
/// injection fallback. The next observation verifies the result.
struct PointerWindow: Equatable {
    let pid: pid_t
    let number: Int64
    let bounds: CGRect

    static func front(at point: CGPoint, pid: pid_t, windows: [[String: Any]]) -> PointerWindow? {
        for entry in windows {
            guard let owner = entry[kCGWindowOwnerPID as String] as? NSNumber,
                  owner.int32Value == pid,
                  let id = entry[kCGWindowNumber as String] as? NSNumber,
                  id.int64Value > 0,
                  let frame = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: frame as CFDictionary),
                  rect.contains(point),
                  (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 >= 0
            else { continue }
            return PointerWindow(pid: pid, number: id.int64Value, bounds: rect)
        }
        return nil
    }

    @MainActor static func resolve(at point: CGPoint, pid: pid_t) -> PointerWindow? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        return front(at: point, pid: pid, windows: windows)
    }

    /// AppKit needs a window-relative position for button, scroll and
    /// drag events posted directly to another process. Its event factory
    /// flips Y around the primary display. A subsequent global location
    /// assignment would invalidate this coordinate on the receiving Mac.
    func localEventLocation(_ point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        .init(x:point.x-bounds.minX,y:primaryHeight-(point.y-bounds.minY))
    }

    /// Plain hover is a screen event. Button up always retains the original window.
    func address(_ event: CGEvent, at point: CGPoint) {
        if event.type == .mouseMoved { event.location = point }
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: number)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: number)
    }
}

@MainActor final class PointerDelivery {
    private var held: [CGMouseButton.RawValue: PointerWindow] = [:]
    private var last: CGPoint?
    private let windowAt: @MainActor (CGPoint,pid_t) -> PointerWindow?
    private let deliver: (CGEvent,pid_t) -> Void

    init(windowAt: @escaping @MainActor (CGPoint,pid_t) -> PointerWindow? = PointerWindow.resolve,
         deliver: @escaping (CGEvent,pid_t) -> Void = { $0.postToPid($1) }) {
        self.windowAt = windowAt
        self.deliver = deliver
    }

    /// Resolve the actual destination again after hover. A missing window
    /// here is unambiguously before button-down and safe to check again.
    func buttonTarget(at point: CGPoint, pid: pid_t) throws -> PointerWindow {
        guard let window = windowAt(point, pid), window.pid == pid,
              window.number > 0, window.bounds.contains(point) else {
            throw DesktopInputFailure.pointerWindow
        }
        return window
    }

    func send(_ event: CGEvent, action: DesktopEvent, to pid: pid_t, at point: CGPoint,
              downTarget: PointerWindow? = nil) throws {
        let target: PointerWindow
        switch action {
        case let .button(button, down: false, count: _):
            guard let original = held[button.rawValue] else { throw DesktopInputFailure.held }
            target = original
        case .move(.some(let button)):
            guard let original = held[button.rawValue] else { throw DesktopInputFailure.held }
            target = original
        case .move(nil):
            // Visual flight may start outside the target application.
            // Passing another window never sends input to it.
            // The executor only posts the final hover. A menu or sheet
            // may have replaced the earlier window at that exact point.
            guard let window = windowAt(point,pid) else { return }
            target = window
        case let .button(button, down: true, count: _):
            guard held[button.rawValue] == nil else { throw DesktopInputFailure.held }
            target = try downTarget ?? buttonTarget(at: point, pid: pid)
            guard target.pid == pid, target.number > 0, target.bounds.contains(point) else {
                throw DesktopInputFailure.pointerWindow
            }
        case .scroll:
            guard let window = windowAt(point,pid) else { throw DesktopInputFailure.pointerWindow }
            target = window
        case .key: throw DesktopInputFailure.invalid
        }
        var event = event
        if event.type != .mouseMoved {
            guard let type = NSEvent.EventType(rawValue:UInt(event.type.rawValue)),
                  let wrapped = NSEvent.mouseEvent(with:type == .scrollWheel ? .mouseMoved : type,
                            location:target.localEventLocation(point,primaryHeight:CGDisplayBounds(CGMainDisplayID()).height),
                            modifierFlags:NSEvent.ModifierFlags(rawValue:UInt(event.flags.rawValue)),
                            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:Int(target.number),context:nil,
                            eventNumber:Int(event.getIntegerValueField(.mouseEventNumber)),
                            clickCount:Int(event.getIntegerValueField(.mouseEventClickState)),pressure:Float(event.getDoubleValueField(.mouseEventPressure)))?.cgEvent
            else { throw DesktopInputFailure.invalid }
            if type == .scrollWheel {
                wrapped.type = .scrollWheel
                for field:CGEventField in [.scrollWheelEventDeltaAxis1,.scrollWheelEventDeltaAxis2,
                    .scrollWheelEventPointDeltaAxis1,.scrollWheelEventPointDeltaAxis2,
                    .scrollWheelEventFixedPtDeltaAxis1,.scrollWheelEventFixedPtDeltaAxis2,
                    .scrollWheelEventIsContinuous] {
                    wrapped.setIntegerValueField(field,value:event.getIntegerValueField(field))
                }
            } else {
                wrapped.setIntegerValueField(.mouseEventButtonNumber,value:event.getIntegerValueField(.mouseEventButtonNumber))
            }
            wrapped.setIntegerValueField(.eventSourceUserData,value:event.getIntegerValueField(.eventSourceUserData))
            wrapped.flags = event.flags
            wrapped.timestamp = event.timestamp
            event = wrapped
        }
        target.address(event, at: point)
        if case .move = action {
            event.flags.insert(.maskNonCoalesced)
            if let last {
                event.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - last.x).rounded()))
                event.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - last.y).rounded()))
            }
        }
        last = point
        if case .button(let button,let down,_) = action {
            held[button.rawValue] = down ? target : nil
        }
        deliver(event,target.pid)
    }
}
