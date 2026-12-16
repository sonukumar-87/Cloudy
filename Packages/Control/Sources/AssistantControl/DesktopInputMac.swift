import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// A system search panel may own the keyboard without activating its app.
/// Never direct a search string to the application behind such a panel.
@MainActor public enum DesktopFocus {
    public static func target() -> NSRunningApplication? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.isActive else { return nil }
        return resolve(front:front,owner:keyboardOwner())
    }
    /// A newly opened app can take seconds to answer the first AX query.
    /// Keep that wait away from the microphone and animation executor.
    public static func observationTarget() async throws -> NSRunningApplication? {
        guard let front = NSWorkspace.shared.frontmostApplication,front.isActive else {return nil}
        let owner = await readOwner()
        try Task.checkCancellation()
        guard front.isActive,NSWorkspace.shared.frontmostApplication?.processIdentifier == front.processIdentifier else {return nil}
        return resolve(front:front,owner:owner)
    }
    @concurrent private nonisolated static func readOwner() async -> pid_t? {keyboardOwner()}
    private nonisolated static func keyboardOwner()->pid_t? {
        var owner:CFTypeRef?
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementCopyAttributeValue(system,kAXFocusedUIElementAttribute as CFString,&owner) == .success,
              let owner, CFGetTypeID(owner) == AXUIElementGetTypeID() else { return nil }
        var pid:pid_t = 0
        return AXUIElementGetPid(owner as! AXUIElement,&pid) == .success && pid > 0 ? pid : nil
    }
    private static func resolve(front:NSRunningApplication,owner:pid_t?)->NSRunningApplication {
        guard let pid=owner,pid != front.processIdentifier, let app = NSRunningApplication(processIdentifier:pid),
              app.bundleIdentifier?.lowercased() == "com.apple.spotlight" else { return front }
        return app
    }
}

@MainActor final class MacInputDevice: DesktopInputDevice {
    private var gate: DesktopEventGate?
    private var monitor: DesktopInputMonitor?
    private var source: CGEventSource?
    private var textFocus: AXUIElement?
    private var textPID: pid_t?
    private var validatedPID: pid_t?
    private let pointer = PointerDelivery()

    var now: Double { ProcessInfo.processInfo.systemUptime }
    var doubleClickInterval: Double { NSEvent.doubleClickInterval }
    var interrupted: Bool {
        if let monitor, !monitor.healthy { gate?.observe(nil) }
        return gate?.interrupted ?? false
    }

    private var permitted: Bool {
        AXIsProcessTrusted() && CGPreflightListenEventAccess() && CGPreflightPostEventAccess()
    }

    func start(_ interrupt: @escaping @MainActor @Sendable () -> Void) throws {
        guard permitted, let source = CGEventSource(stateID: .privateState) else {
            throw DesktopInputFailure.access
        }
        source.localEventsSuppressionInterval = 0
        let allow: CGEventFilterMask = [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents]
        source.setLocalEventsFilterDuringSuppressionState(allow, state: .eventSuppressionStateRemoteMouseDrag)
        source.setLocalEventsFilterDuringSuppressionState(allow, state: .eventSuppressionStateSuppressionInterval)
        self.source = source
        let gate = DesktopEventGate {
            Task { @MainActor in interrupt() }
        }
        self.gate = gate
        let monitor = try DesktopInputMonitor(gate: gate)
        self.monitor = monitor
        try monitor.start()
        // A held modifier or button may predate the first tap callback.
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        if !CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty ||
            [CGMouseButton.left, .right, .center].contains(where: {
                CGEventSource.buttonState(.hidSystemState, button: $0)
            }) {
            gate.observe(nil)
            throw DesktopInputFailure.interrupted
        }
    }

    func stop() {
        monitor?.stop()
        monitor = nil
        source = nil
        validatedPID = nil
    }

    func sleep(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds), tolerance: .zero)
    }

    func validate(_ space: PictureSpace, keyboard: Bool, literal: Bool,commandChord:Bool) throws {
        guard permitted, monitor?.healthy == true else {
            gate?.observe(nil)
            throw DesktopInputFailure.interrupted
        }
        guard CGDisplayIsActive(space.displayID) != 0, CGDisplayBounds(space.displayID) == space.bounds else {
            throw DesktopInputFailure.display
        }
        guard !IsSecureEventInputEnabled() else { throw DesktopInputFailure.protectedFocus }
        guard let pid = DesktopFocus.target()?.processIdentifier, pid > 0,
              validatedPID == nil || validatedPID == pid else { throw DesktopInputFailure.foregroundChanged }
        // Setting a timeout on the system-wide AX object would also change
        // unrelated readers in the host process. Scope it to our handles.
        let app = AXUIElementCreateApplication(pid)
        let appTimeout = AXUIElementSetMessagingTimeout(app, 0.08)
        guard appTimeout == .success else { throw Self.readFailure(appTimeout) }
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &result)
        let source = try Self.focusSource(status, keyboard: keyboard, literal: literal, commandChord: commandChord)
        if source == .pointer {
            // Explicitly no child. Button-down still requires a live CG window
            // of this process at the point, independently of keyboard focus.
            try Self.checkForeground(pid)
            validatedPID = pid
            return
        }
        if source == .window {
            result = try Self.attribute(app, kAXFocusedWindowAttribute)
            guard result != nil else { throw DesktopInputFailure.focusBusy }
        }
        guard let result, CFGetTypeID(result) == AXUIElementGetTypeID() else {
            throw DesktopInputFailure.focusUnavailable
        }
        let element = result as! AXUIElement
        var owner: pid_t = 0
        let ownerStatus = AXUIElementGetPid(element, &owner)
        guard ownerStatus == .success else { throw Self.readFailure(ownerStatus) }
        guard owner == pid else { throw DesktopInputFailure.foregroundChanged }
        let elementTimeout = AXUIElementSetMessagingTimeout(element, 0.08)
        guard elementTimeout == .success else { throw Self.readFailure(elementTimeout) }
        try Self.checkFocus(window: source == .window,
                            role: Self.attribute(element, kAXRoleAttribute),
                            subrole: Self.attribute(element, kAXSubroleAttribute),
                            protected: Self.attribute(element, "AXProtectedContent"))
        try Self.checkForeground(pid)
        if literal {
            guard textPID == nil || textPID == pid,
                  textFocus.map({ CFEqual($0, element) }) ?? true else { throw DesktopInputFailure.focus }
            textFocus = element
            textPID = pid
        }
        validatedPID = pid
    }

    private static func checkForeground(_ pid: pid_t) throws {
        guard DesktopFocus.target()?.processIdentifier == pid else { throw DesktopInputFailure.foregroundChanged }
        guard !IsSecureEventInputEnabled() else { throw DesktopInputFailure.protectedFocus }
    }

    private static func readFailure(_ status: AXError) -> DesktopInputFailure {
        status == .cannotComplete || status == .invalidUIElement ? .focusBusy : .focusUnavailable
    }

    // Some windows have no focused child, or don't implement that attribute.
    // A failed read or an unsafe child must never fall back to the window.
    enum FocusSource { case element, window, pointer }

    static func focusSource(_ status: AXError, keyboard: Bool, literal: Bool, commandChord: Bool) throws -> FocusSource {
        switch status {
        case .success: return .element
        case .noValue, .attributeUnsupported:
            guard !literal, !keyboard || commandChord else { throw DesktopInputFailure.focusUnavailable }
            return status == .noValue && !keyboard ? .pointer : .window
        default: throw readFailure(status)
        }
    }

    static func checkFocus(window: Bool, role: Any?, subrole: @autoclosure () throws -> Any?,
                           protected: @autoclosure () throws -> Any?) throws {
        // Don't let a later AX timeout turn an explicit secure result into
        // a retryable failure.
        guard (role as? String) != kAXSecureTextFieldSubrole else { throw DesktopInputFailure.protectedFocus }
        let subrole = try subrole()
        guard (subrole as? String) != kAXSecureTextFieldSubrole else { throw DesktopInputFailure.protectedFocus }
        let protected = try protected()
        guard protected == nil || (protected as? Bool) == false else { throw DesktopInputFailure.protectedFocus }
        guard let role = role as? String, !role.isEmpty, role != kAXUnknownRole else {
            throw DesktopInputFailure.focusUnknown
        }
        guard !window || role == kAXWindowRole, subrole == nil || subrole is String else {
            throw DesktopInputFailure.focusUnavailable
        }
    }

    /// Only read protection metadata. No AXValue, selection or field contents.
    private static func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        switch status {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: throw readFailure(status)
        }
    }

    static func safeFocus(role: Any?, subrole: Any?, protected: Any?) -> Bool {
        (try? checkFocus(window: false, role: role, subrole: subrole, protected: protected)) != nil
    }

    /// Search suggestions can rebuild the accessibility tree after each
    /// character. Replace only the current selection as one edit when the
    /// focused native control supports it. Never retry an uncertain write.
    func insertSelectionIfSupported(_ text:String) throws -> Bool {
        guard let element = textFocus, let pid = textPID else { throw DesktopInputFailure.focus }
        guard try Self.attribute(element,kAXRoleAttribute) as? String == kAXTextFieldRole else { return false }
        var writable:DarwinBoolean = false
        let key = kAXSelectedTextAttribute as CFString
        guard AXUIElementIsAttributeSettable(element,key,&writable) == .success, writable.boolValue else { return false }
        guard !interrupted, !IsSecureEventInputEnabled(), DesktopFocus.target()?.processIdentifier == pid,
              try Self.attribute(element,kAXFocusedAttribute) as? Bool == true,
              Self.safeFocus(role:try Self.attribute(element,kAXRoleAttribute),
                             subrole:try Self.attribute(element,kAXSubroleAttribute),
                             protected:try Self.attribute(element,"AXProtectedContent")) else {
            throw DesktopInputFailure.focus
        }
        try Task.checkCancellation()
        guard !interrupted else { throw DesktopInputFailure.interrupted }
        guard AXUIElementSetAttributeValue(element,key,text as CFString) == .success else { throw DesktopInputFailure.event }
        return true
    }

    func endText() {
        textFocus = nil
        textPID = nil
    }
    func slider(from:CGPoint,to:CGPoint) -> SliderRecheck? {
        guard let validatedPID,!interrupted else {return nil}
        return RangeAdjustment.prepare(pid:validatedPID,from:from,to:to)
    }

    func prepare(_ action: DesktopEvent, at point: CGPoint) throws -> DesktopPost {
        guard let source, let gate else { throw DesktopInputFailure.inactive }
        let event: CGEvent?
        var release = false
        var destination: pid_t?
        var downTarget: PointerWindow?
        var mouse = true
        switch action {
        case let .key(code, down, literal):
            mouse = false
            release = !down
            event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            if let literal {
                guard let textPID else { throw DesktopInputFailure.focus }
                destination = textPID
                // Unicode payloads preserve whitespace and do not require the
                // pasteboard, a temporary input source or preference changes.
                if down {
                    Array(literal.utf16).withUnsafeBufferPointer { units in
                        event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units.baseAddress!)
                    }
                }
            }
        case let .button(button, down, count):
            release = !down
            if down {
                guard let validatedPID else { throw DesktopInputFailure.foregroundChanged }
                downTarget = try pointer.buttonTarget(at: point, pid: validatedPID)
            }
            let type: CGEventType = switch button {
            case .left: down ? .leftMouseDown : .leftMouseUp
            case .right: down ? .rightMouseDown : .rightMouseUp
            default: down ? .otherMouseDown : .otherMouseUp
            }
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: .zero, mouseButton: button)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
            event?.setDoubleValueField(.mouseEventPressure,value:down ? 1 : 0)
        case .move(let button):
            let type: CGEventType = switch button {
            case .left: .leftMouseDragged
            case .right: .rightMouseDragged
            case .some: .otherMouseDragged
            case .none: .mouseMoved
            }
            event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: .zero,
                            mouseButton: button ?? .left)
            if button != nil {
                event?.setDoubleValueField(.mouseEventPressure,value:1)
                event?.setIntegerValueField(.mouseEventClickState,value:1)
            }
        case let .scroll(dy, dx):
            event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: dy, wheel2: dx, wheel3: 0)
        }
        guard let event else { throw DesktopInputFailure.event }
        return { [mouse, release, destination, validatedPID, pointer, downTarget] point, flags in
            if downTarget != nil, let validatedPID { try Self.checkForeground(validatedPID) }
            event.flags = flags
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            event.setIntegerValueField(.eventSourceUserData, value: try gate.token(release: release))
            if mouse {
                guard let validatedPID else { throw DesktopInputFailure.focus }
                try pointer.send(event, action: action, to: validatedPID, at: point, downTarget: downTarget)
            } else if let destination {
                event.postToPid(destination)
            } else {
                event.post(tap: .cghidEventTap)
            }
        }
    }
}
