import AppKit
import ApplicationServices
import AssistantScreenText

// A snapshot of the extended desktop in global, top-down points. Neither
// the key window's NSScreen.main nor the pointer identifies the primary.
nonisolated struct WindowScreens: Equatable, Sendable {
    struct Display: Equatable, Sendable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let area: CGRect
    }
    let main: CGDirectDisplayID
    let displays: [Display]
    let locked: Bool

    @MainActor static func current(locked: Bool) -> Self? {
        let main = CGMainDisplayID()
        var displays: [Display] = []
        for screen in NSScreen.screens {
            guard let id = AgentCapture.displayID(screen), CGDisplayIsActive(id) != 0,
                  CGDisplayIsOnline(id) != 0, CGDisplayIsInMirrorSet(id) == 0 else { return nil }
            let bounds = CGDisplayBounds(id)
            guard let area = WindowPlacement.visibleArea(display: bounds, screen: screen.frame,
                                                         visible: screen.visibleFrame) else { return nil }
            displays.append(Display(id: id, bounds: bounds, area: area))
        }
        guard main == CGMainDisplayID() else { return nil }
        return Self(main: main, displays: displays.sorted { $0.id < $1.id }, locked: locked)
    }
}

nonisolated enum WindowPlacement: String, CaseIterable, Sendable {
    case left, right, top, bottom
    case topLeft = "top-left", topRight = "top-right"
    case bottomLeft = "bottom-left", bottomRight = "bottom-right"
    case fill, center
    case shrink
    case otherDisplay = "other-display", mainDisplay = "main-display"
    case leftDisplay = "left-display", rightDisplay = "right-display"
    case aboveDisplay = "above-display", belowDisplay = "below-display"

    var changesDisplay: Bool {
        switch self {
        case .otherDisplay, .mainDisplay, .leftDisplay, .rightDisplay, .aboveDisplay, .belowDisplay: return true
        default: return false
        }
    }
    private var layout: Self { changesDisplay ? .center : self }
    var requiresExplicitWindow: Bool { changesDisplay || self == .shrink }
    // These describe a state. A relative shrink or transfer is an action
    // and cannot be inferred from the shape of the current window.
    static let layouts = allCases.filter { !$0.requiresExplicitWindow }

    enum Unavailable: String, Error {
        case screens = "I couldn’t identify the active displays."
        case locked = "Limit to a single display is on."
        case single = "There’s no other display available."
        case noNeighbor = "There’s no display in that direction."
        case ambiguous = "There’s more than one other display. Which one do you mean?"
        case window = "I couldn’t identify the current window on one display."
        case size = "I couldn’t determine a smaller size for this window."
    }

    struct Plan: Sendable {
        let placement: WindowPlacement
        let destination: WindowScreens.Display
        let screens: WindowScreens?
        let target: CGRect

        func accepts(_ frame: AgentFrame) -> Bool {
            frame.space.displayID == destination.id && frame.space.bounds == destination.bounds &&
            frame.workArea == destination.area && (screens == nil || screens == frame.windowScreens)
        }
    }

    // Resolve transfers against the original observation. Recomputing after
    // the move could reverse it or send the window one display farther.
    func plan(in frame: AgentFrame) throws -> Plan {
        let lease = frame.ax.lease
        guard let current = Self.verifiedBounds(lease, for: lease), let area = frame.workArea,
              Self.valid(area) else { throw Unavailable.window }
        let source = WindowScreens.Display(id: frame.space.displayID, bounds: frame.space.bounds, area: area)
        if requiresExplicitWindow {
            guard source.id != 0, Self.valid(source.bounds), source.bounds.contains(area),
                  !source.bounds.intersection(current).isEmpty else { throw Unavailable.window }
        }
        var destination = source
        if changesDisplay {
            guard let screens = frame.windowScreens,
                  Set(screens.displays.map(\.id)).count == screens.displays.count,
                  screens.displays.contains(source),
                  let main = screens.displays.first(where: { $0.id == screens.main }),
                  screens.displays.allSatisfy({ $0.id != 0 && Self.valid($0.bounds) &&
                      Self.valid($0.area) && $0.bounds.contains($0.area) }) else { throw Unavailable.screens }
            let others = screens.displays.filter { $0.id != source.id }
            // A split window with equal areas must not pick a side by mouse position.
            let overlap = source.bounds.intersection(current)
            guard others.allSatisfy({ other in
                let part = other.bounds.intersection(current)
                return part.isEmpty || part.width * part.height < overlap.width * overlap.height
            }) else { throw Unavailable.window }
            if self == .mainDisplay {
                destination = main
            } else if self == .otherDisplay {
                guard let other = others.first else { throw Unavailable.single }
                guard others.count == 1 else { throw Unavailable.ambiguous }
                destination = other
            } else {
                destination = try neighbor(from: source.bounds, among: others)
            }
            if destination.id == source.id {
                // Already on main. Preserve position even when off-center.
                return Plan(placement: self, destination: source, screens: screens, target: current)
            }
            guard !screens.locked else { throw Unavailable.locked }
        }
        guard let target = Self.target(self, in: destination.area, current: current) else {
            throw self == .shrink ? Unavailable.size : Unavailable.window
        }
        return Plan(placement: self, destination: destination,
                    screens: changesDisplay ? frame.windowScreens : nil, target: target)
    }

    // Use physical edges in global top-left coordinates. Menu and Dock insets
    // affect the final placement only. Display IDs never break a geometry tie.
    private func neighbor(from source: CGRect, among others: [WindowScreens.Display]) throws -> WindowScreens.Display {
        guard !others.isEmpty else { throw Unavailable.single }
        let horizontal = self == .leftDisplay || self == .rightDisplay
        var candidates: [(display: WindowScreens.Display, rank: (CGFloat, CGFloat, CGFloat))] = []
        for (index, display) in others.enumerated() {
            let box = display.bounds
            guard source.intersection(box).isEmpty,
                  others.dropFirst(index + 1).allSatisfy({ box.intersection($0.bounds).isEmpty })
            else { throw Unavailable.screens }
            let gap: CGFloat
            switch self {
            case .leftDisplay: gap = source.minX - box.maxX
            case .rightDisplay: gap = box.minX - source.maxX
            case .aboveDisplay: gap = source.minY - box.maxY
            case .belowDisplay: gap = box.minY - source.maxY
            default: throw Unavailable.screens
            }
            let overlap = horizontal
                ? min(source.maxY, box.maxY) - max(source.minY, box.minY)
                : min(source.maxX, box.maxX) - max(source.minX, box.minX)
            guard gap >= 0, overlap > 0 else { continue }
            let offset = horizontal ? abs(source.midY - box.midY) : abs(source.midX - box.midX)
            candidates.append((display, (gap, -overlap, offset)))
        }
        candidates.sort { $0.rank < $1.rank }
        guard let best = candidates.first else { throw Unavailable.noNeighbor }
        if candidates.count > 1 && candidates[1].rank == best.rank { throw Unavailable.ambiguous }
        return best.display
    }

    // AppKit's visibleFrame is bottom-up. Convert the insets on this particular
    // display to top-down, global AX points, independent of the capture scale.
    static func visibleArea(display: CGRect, screen: CGRect, visible: CGRect) -> CGRect? {
        guard valid(display), valid(screen), valid(visible), screen.contains(visible) else { return nil }
        let sx = display.width / screen.width, sy = display.height / screen.height
        let area = CGRect(x: display.minX + (visible.minX - screen.minX) * sx,
                          y: display.minY + (screen.maxY - visible.maxY) * sy,
                          width: visible.width * sx, height: visible.height * sy)
        return valid(area) ? area : nil
    }

    static func target(_ placement: Self, in area: CGRect, current: CGRect) -> CGRect? {
        guard valid(area), valid(current) else { return nil }
        // Share a single cut so odd dimensions leave neither seams nor overlaps.
        let leftWidth = floor(area.width / 2), topHeight = floor(area.height / 2)
        var size = area.size
        switch placement.layout {
        case .left, .topLeft, .bottomLeft: size.width = leftWidth
        case .right, .topRight, .bottomRight: size.width -= leftWidth
        case .center: size.width = min(current.width, area.width)
        case .shrink: size.width = min(floor(current.width * 0.8), area.width)
        default: break
        }
        switch placement.layout {
        case .top, .topLeft, .topRight: size.height = topHeight
        case .bottom, .bottomLeft, .bottomRight: size.height -= topHeight
        case .center: size.height = min(current.height, area.height)
        case .shrink: size.height = min(floor(current.height * 0.8), area.height)
        default: break
        }
        // A one-point edge tolerance must never count an unchanged tiny
        // window as a successful shrink.
        if placement == .shrink && (current.width - size.width <= 2 || current.height - size.height <= 2) {
            return nil
        }
        let result = CGRect(origin: placement.origin(for: size, in: area, from: current), size: size)
        return valid(result) ? result : nil
    }

    private func origin(for size: CGSize, in area: CGRect, from current: CGRect) -> CGPoint {
        let dx = max(0, area.width - size.width), dy = max(0, area.height - size.height)
        var point = area.origin
        switch layout {
        case .right, .topRight, .bottomRight: point.x += dx
        case .center: point.x += floor(dx / 2)
        case .shrink: point.x += min(dx, max(0, floor(current.midX - size.width / 2) - area.minX))
        default: break
        }
        switch layout {
        case .bottom, .bottomLeft, .bottomRight: point.y += dy
        case .center: point.y += floor(dy / 2)
        case .shrink: point.y += min(dy, max(0, floor(current.midY - size.height / 2) - area.minY))
        default: break
        }
        return point
    }

    private static func valid(_ box: CGRect) -> Bool {
        !box.isInfinite && box.size.width > 0 && box.size.height > 0 &&
        box.origin.x.isFinite && box.origin.y.isFinite && box.maxX.isFinite && box.maxY.isFinite
    }

    static func matches(_ actual: CGRect, target: CGRect) -> Bool {
        valid(actual) && valid(target) &&
        abs(actual.minX - target.minX) <= 1 && abs(actual.minY - target.minY) <= 1 &&
        abs(actual.maxX - target.maxX) <= 1 && abs(actual.maxY - target.maxY) <= 1
    }

    // Only readback may differ in geometry. Before a write, require the exact
    // bounds from the original observation or the immediately preceding read.
    static func verifiedBounds(_ fresh: FocusLease, for lease: FocusLease, expected: CGRect? = nil) -> CGRect? {
        guard lease.pid > 0, lease.window != 0, fresh.pid == lease.pid,
              fresh.window == lease.window, fresh.focus == lease.focus,
              let bounds = fresh.bounds, valid(bounds), expected == nil || expected == bounds else { return nil }
        return bounds
    }

    @MainActor
    func apply(to frame: AgentFrame, validate: @MainActor () throws -> Void,
               checkActivity: @MainActor () throws -> Void = {}) async throws -> String {
        try Task.checkCancellation()
        let lease = frame.ax.lease
        @MainActor func validateGeometry() throws {
            try Task.checkCancellation()
            guard try AgentCapture.foreground().processIdentifier == lease.pid,
                  CGDisplayIsActive(frame.space.displayID) != 0 else { throw AgentFailure.stale }
            guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { throw AgentFailure.permissions }
            let screen = try AgentCapture.screen(frame.space)
            guard let area = Self.visibleArea(display: frame.space.bounds, screen: screen.frame,
                                             visible: screen.visibleFrame), area == frame.workArea
            else { throw AgentFailure.stale }
            if changesDisplay {
                guard let screens = frame.windowScreens,
                      screens == WindowScreens.current(locked: screens.locked) else { throw AgentFailure.stale }
            }
        }

        // The caller's original lease includes geometry. It is only valid up
        // to the first write. Subsequent writes are pinned to the AX object.
        try validate()
        try checkActivity()
        try validateGeometry()
        guard let start = Self.verifiedBounds(lease, for: lease),
              !start.intersection(frame.space.bounds).isEmpty,
              let plan = try? plan(in: frame) else { throw AgentFailure.stale }
        if changesDisplay && plan.destination.id == frame.space.displayID {
            return "Window already on the main display."
        }
        let window = PlacementWindow(lease: lease, display: frame.space.bounds)
        do {
            try await window.prepare()
            let result = try await place(in: plan.destination.area, current: start, write: { change, before in
                try await window.write(change, from: before) {
                    try validateGeometry()
                    try checkActivity()
                }
            }, read: {
                try await window.settledBounds(checkActivity:checkActivity)
            }, checkActivity: checkActivity)
            try validateGeometry()
            try checkActivity()
            return result
        } catch let reason as PlacementWindow.Unavailable {
            try Task.checkCancellation()
            try checkActivity()
            return "Window \(rawValue) unavailable. \(reason.rawValue)"
        }
    }

    enum Change: Equatable, Sendable {
        case resize(CGSize), move(CGPoint)

        func observed(in bounds: CGRect) -> Bool {
            switch self {
            case .resize(let size): bounds.size == size
            case .move(let point): bounds.origin == point
            }
        }
    }

    /// Read after each distinct operation. A slow or ambiguous write is never
    /// replayed. The next operation uses the size the app actually accepted.
    @MainActor
    func place(in area: CGRect, current: CGRect,
               write: (Change, CGRect) async throws -> AXError,
               read: () async throws -> CGRect,
               checkActivity: @MainActor () throws -> Void = {},
               wait: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> String {
        func check() throws {
            try Task.checkCancellation()
            try checkActivity()
        }
        try check()
        guard let target = Self.target(self, in: area, current: current) else { throw AgentFailure.stale }
        var actual = current
        func receipt() -> String {
            func describe(_ rect: CGRect) -> String {
                String(format: "%.8g×%.8g at (%.8g,%.8g) pt", rect.width, rect.height, rect.minX, rect.minY)
            }
            let result = "Window \(rawValue)"
            if Self.matches(actual, target: target) { return "\(result) verified. Actual \(describe(actual))." }
            return "\(result) did not fit. Actual \(describe(actual)). Target \(describe(target))."
        }
        if Self.matches(actual, target: target) { return receipt() }

        func perform(_ change: Change) async throws -> Bool {
            if change.observed(in: actual) { return true }
            try check()
            let before = actual
            let status = try await write(change, before)
            #if DEBUG
            if CommandLine.arguments.contains("--layout-observe") {print("Layout requested",change,status.rawValue)}
            #endif
            // Allow delayed application and animations to settle. A fixed
            // minimum size can stabilize short of the requested dimensions.
            for delay in [0, 20, 40, 80, 120, 160] {
                try check()
                if delay > 0 {
                    try await wait(.milliseconds(delay))
                    try check()
                }
                let previous = actual
                actual = try await read()
                #if DEBUG
                if CommandLine.arguments.contains("--layout-observe"),delay==0 || actual != previous {print("Layout read",actual)}
                #endif
                try check()
                guard Self.valid(actual) else { throw AgentFailure.stale }
                if change.observed(in: actual) { return true }
                if status != .success && status != .cannotComplete { return false }
                if delay >= 80 && actual == previous && actual != before { break }
            }
            return status == .success
        }

        // Defer growth that would run past an edge at the old position. This
        // avoids asking macOS to grow a window through the Dock or another display.
        let growX = target.width > current.width && current.minX + target.width > area.maxX
        let growY = target.height > current.height && current.minY + target.height > area.maxY
        let movingBeforeGrowth = (growX || growY) && current.width<=target.width && current.height<=target.height
        let first = movingBeforeGrowth ? current.size : CGSize(width: growX ? current.width : target.width,
                                                              height: growY ? current.height : target.height)
        guard try await perform(.resize(first)) else { return receipt() }
        let final = movingBeforeGrowth ? target.size : CGSize(width: growX ? target.width : actual.width,
                                                             height: growY ? target.height : actual.height)
        // Do not relocate a window that refused the requested shrink, or
        // move an oversized window onto a screen where it cannot fit.
        if requiresExplicitWindow && actual.size != target.size { return receipt() }
        let point = origin(for: final, in: area, from: current)
        guard try await perform(.move(point)) else { return receipt() }
        if (growX || growY) && abs(actual.minX - point.x) <= 1 && abs(actual.minY - point.y) <= 1 {
            let moved = actual.origin
            guard try await perform(.resize(final)) else { return receipt() }
            // An app may cap the deferred growth or reposition on resize.
            let aligned = origin(for: actual.size, in: area, from: current)
            if aligned != point || actual.origin != moved {
                _ = try await perform(.move(aligned))
            }
        }
        return receipt()
    }
}

/// The retrieved AX objects stay on this executor.
private actor PlacementWindow {
    enum Unavailable: String, Error {
        case unsuitable = "The focused window is modal, minimized or nonstandard."
        case sheet = "A sheet is open."
        case fullScreen = "The window is full screen."
    }

    private let lease: FocusLease
    private let display: CGRect
    private let app: AXUIElement
    private var pinned: AXUIElement?
    private var trackedWindow:CGWindowID?

    // AX can report the animation's destination while the compositor is
    // still moving the actual window. Sending the next resize at that moment
    // can cancel the previous move. Pin one matching geometry, never a title.
    private func presentation(_ id:CGWindowID?,matching rect:CGRect? = nil)->(CGWindowID,CGRect)? {
        let options:CGWindowListOption = id == nil ? [.optionOnScreenOnly,.excludeDesktopElements] : .optionIncludingWindow
        guard let rows=CGWindowListCopyWindowInfo(options,id ?? kCGNullWindowID) as? [[String:Any]] else {return nil}
        var match:(CGWindowID,CGRect)?
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? Int==Int(lease.pid),
                  row[kCGWindowLayer as String] as? Int==0,
                  let number=row[kCGWindowNumber as String] as? UInt32,
                  id==nil || id==number,
                  let data=row[kCGWindowBounds as String] as? [String:Any],
                  let box=CGRect(dictionaryRepresentation:data as CFDictionary),
                  rect.map({WindowPlacement.matches(box,target:$0)}) ?? true else {continue}
            // A pile of identically sized windows has no unambiguous
            // correspondence with the AX object. Keep using the pinned AX
            // object in that case instead of tracking a neighbouring window.
            if match != nil {return nil}
            match=(number,box)
        }
        return match
    }

    private func observedBounds() async throws -> CGRect {
        // A browser may retire its AX focused child during resize. A transient
        // read failure can be retried without repeating an input. A different
        // window or an actual focus change still invalidates the observation.
        for delay in [20,55,100] {
            do {return try bounds()}
            catch WindowReader.Failure.stale {try await Task.sleep(for:.milliseconds(delay))}
        }
        return try bounds()
    }
    func settledBounds(checkActivity:@MainActor ()throws->Void) async throws -> CGRect {
        var actual=try await observedBounds()
        guard let id=trackedWindow else {
            try await Task.sleep(for:.milliseconds(20))
            try await checkActivity()
            return try await observedBounds()
        }
        let deadline=ContinuousClock.now.advanced(by:.milliseconds(650))
        var previous:CGRect?
        var stable=0
        while let (_,visible)=presentation(id) {
            let aligned=WindowPlacement.matches(visible,target:actual)
            if aligned,let previous,WindowPlacement.matches(previous,target:actual) {
                let latest=try await observedBounds()
                if WindowPlacement.matches(visible,target:latest) {return latest}
                actual=latest
            }
            #if DEBUG
            if !aligned,CommandLine.arguments.contains("--layout-observe") {print("Settling visible",visible,"to",actual)}
            #endif
            guard ContinuousClock.now < deadline else {
                #if DEBUG
                if CommandLine.arguments.contains("--layout-observe") {print("Geometry still moving after settling budget")}
                #endif
                throw AgentFailure.stale
            }
            try await checkActivity()
            try await Task.sleep(for:.milliseconds(20))
            stable=previous==visible ? stable+1 : 0
            previous=visible
            // Read the AX end state again once an animation settles. Avoid a
            // competing AX traversal on every animation frame.
            if stable>=2 {actual=try await observedBounds();stable=0}
        }
        throw AgentFailure.stale
    }

    init(lease: FocusLease, display: CGRect) {
        self.lease = lease
        self.display = display
        self.app = AXUIElementCreateApplication(lease.pid)
    }

    private func value(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
        try Task.checkCancellation()
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, key as CFString, &result) {
        case .success: return result
        case .attributeUnsupported, .noValue: return nil
        case .cannotComplete: throw WindowReader.Failure.stale
        default: throw AgentFailure.stale
        }
    }

    private func focused() throws -> AXUIElement {
        guard try value(app, kAXFrontmostAttribute) as? Bool == true,
              let raw = try value(app, kAXFocusedWindowAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID(),
              Int(bitPattern: CFHash(raw)) == lease.window else { throw AgentFailure.stale }
        let window = raw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == lease.pid,
              pinned.map({ CFEqual($0, window) }) ?? true else { throw AgentFailure.stale }
        return pinned ?? window
    }

    func bounds(expected: CGRect? = nil) throws -> CGRect {
        try Task.checkCancellation()
        let fresh = try WindowReader.lease(pid: lease.pid)
        #if DEBUG
        if CommandLine.arguments.contains("--layout-observe"), WindowPlacement.verifiedBounds(fresh, for:lease,expected:expected)==nil {
            print("Window mismatch",fresh.window != lease.window,"focus changed",fresh.focus != lease.focus,"new bounds",fresh.bounds ?? .zero,"expected",expected ?? .zero)
        }
        #endif
        guard let bounds = WindowPlacement.verifiedBounds(fresh, for: lease, expected: expected)
        else { throw AgentFailure.stale }
        _ = try focused()
        return bounds
    }

    func prepare() throws {
        guard AXUIElementSetMessagingTimeout(app, 0.12) == .success else { throw AgentFailure.stale }
        let window = try focused()
        guard AXUIElementSetMessagingTimeout(window, 0.15) == .success else { throw AgentFailure.stale }
        pinned = window
        let original = try bounds(expected: lease.bounds)
        trackedWindow=presentation(nil,matching:original)?.0
        try checkStandard(window, bounds: original)
    }

    private func checkStandard(_ window: AXUIElement, bounds: CGRect) throws {
        guard try value(window, kAXRoleAttribute) as? String == kAXWindowRole,
              try value(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              try value(window, kAXModalAttribute) as? Bool != true,
              try value(window, kAXMinimizedAttribute) as? Bool != true else { throw Unavailable.unsuitable }
        let fullScreen = try value(window, "AXFullScreen") as? Bool
        guard fullScreen != true, fullScreen != nil || bounds != display else { throw Unavailable.fullScreen }
        if let sheets = try value(window, "AXSheets") as? [AXUIElement] {
            guard sheets.isEmpty else { throw Unavailable.sheet }
        } else if let children = try value(window, kAXChildrenAttribute) as? [AXUIElement] {
            // Some native apps expose an attached sheet only as a direct child.
            for child in children {
                guard AXUIElementSetMessagingTimeout(child, 0.06) == .success else { throw AgentFailure.stale }
                if try value(child, kAXRoleAttribute) as? String == kAXSheetRole { throw Unavailable.sheet }
            }
        }
    }

    func write(_ change: WindowPlacement.Change, from before: CGRect,
               authorize: @MainActor () throws -> Void) async throws -> AXError {
        guard let window = pinned else { throw AgentFailure.stale }
        try checkStandard(window, bounds: before)
        let key: String, payload: AXValue?
        switch change {
        case .move(var point):
            key = kAXPositionAttribute
            payload = AXValueCreate(.cgPoint, &point)
        case .resize(var size):
            key = kAXSizeAttribute
            payload = AXValueCreate(.cgSize, &size)
        }
        guard let payload else { throw AgentFailure.invalid }
        var writable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(window, key as CFString, &writable)
        guard status == .success else { return status }
        guard writable.boolValue else { return .attributeUnsupported }
        // Recheck the live input monitor after the potentially slow sheet and
        // writability lookups, then verify the pinned window before dispatch.
        try await authorize()
        _ = try bounds(expected: before)
        try Task.checkCancellation()
        return AXUIElementSetAttributeValue(window, key as CFString, payload)
    }
}
