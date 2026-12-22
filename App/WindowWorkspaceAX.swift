import ApplicationServices
import Carbon
import Foundation
import Synchronization

/// All AX objects, including the retained window and controls, stay on this
/// actor. Only scalar window metadata and rendered text cross the boundary.
actor WindowWorkspaceAX {
    typealias Policy = WindowWorkspacePolicy
    typealias Failure = WindowWorkspace.Failure

#if DEBUG
    // Bound only by the signed fixture. Its four fixed side names are the
    // only identifiers logged. No row text, values, handles or process IDs.
    @TaskLocal static var fixtureSide: String?
#endif

    // Compare AX objects within their owning actor. A hash or a rectangle
    // alone cannot distinguish two documents belonging to the same app.
    struct Handle: Hashable {
        fileprivate let element: AXUIElement
        init(_ element: AXUIElement) { self.element = element }
        static func == (a: Self, b: Self) -> Bool { CFEqual(a.element, b.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    static func requireRecipient<Window: Equatable>(_ current: Window, expected: Window) throws {
        guard current == expected else { throw Failure.stale }
    }

    private typealias Entry = WindowWorkspaceRows<Handle>.Entry
    private let closed = Atomic(false)
    private var pinned: Handle?
    private let localMatch:Bool
    init(localMatch:Bool=false) {self.localMatch=localMatch}
    private var chessWindow: Policy.Window?
    private var boardGeometry:[String:CGPoint]=[:]
    private var boardTips:[String:CGPoint]=[:]
    private var staged: [Entry]?
    private var rows = WindowWorkspaceRows<Handle>()

    // A suspended or busy app can miss several short AX deadlines in a row.
    // Let the existing bounded re-read give that app one longer opportunity.
    // This applies only to reads. A failed dispatch is never repeated.
    struct ReadBudget {
        // A retry restarts at the first scan, even if the second scan or
        // the last recipient check timed out. Retire only the allowance
        // belonging to the phase that just succeeded.
        enum Phase: String, Hashable { case prepare, publish, rescan, recipient }
        private(set) var timedOut = false
        var phase: Phase = .prepare { didSet { timedOut = false } }
        private let normal: Float
        private var delayed = Set<Phase>()
        var seconds: Float { delayed.contains(phase) ? 0.8 : normal }

        init(seconds: Float = 0.25) { normal = seconds }

        mutating func accepted(_ status:AXError) throws -> Bool {
            timedOut = status == .cannotComplete
#if DEBUG
            if let side = WindowWorkspaceAX.fixtureSide, status == .cannotComplete || status == .invalidUIElement {
                print("Workspace fixture AX read", side, phase.rawValue,
                      status == .cannotComplete ? "cannotComplete" : "invalidUIElement",
                      "timeout-ms", Int((seconds * 1000).rounded()))
            }
#endif
            switch status {
            case .success: return true
            case .cannotComplete:
                delayed.insert(phase)
                throw Failure.stale
            case .apiDisabled: throw Failure.permissions
            case .invalidUIElement: throw Failure.stale
            default: return false
            }
        }

        mutating func completedScan() {
            timedOut = false
            guard delayed.remove(phase) != nil else { return }
#if DEBUG
            if let side = WindowWorkspaceAX.fixtureSide {
                print("Workspace fixture AX read recovered", side, phase.rawValue)
            }
#endif
        }
    }
    private var budget = ReadBudget()

    // This flag is meaningful for the current snapshot only. A timeout
    // verifying or delivering input is never an invitation to send it twice.
    var snapshotReadTimedOut: Bool {
        budget.timedOut && (budget.phase == .prepare || budget.phase == .publish)
    }

    // Only discovery may distinguish a busy process from a stale recipient.
    // Input delivery always fails shut, even on a transient timeout.
    struct MenuReadTimeout: Error {}

    // Keep the final recipient checks synchronous with menu delivery.
    @MainActor static func menuRecipient(pid: pid_t) throws -> Handle {
        try readMenuRecipient(pid: pid, timeout: 0.08, discovering: false)
    }

    // A busy app must not stall other windows on the main actor. Only the
    // new handle crosses back. No previously observed AX object is shared.
    @concurrent nonisolated static func probeMenuRecipient(
        pid: pid_t, recovering: Bool = false,
        read: @Sendable (pid_t, Float, Bool) throws -> sending Handle = readMenuRecipient
    ) async throws -> sending Handle {
        try read(pid, recovering ? 0.08 : 0.025, !recovering)
    }

    private nonisolated static func readMenuRecipient(pid: pid_t, timeout: Float,
                                                       discovering: Bool) throws -> sending Handle {
        try Task.checkCancellation()
        guard pid > 0 else { throw Failure.stale }
        guard AXIsProcessTrusted() else { throw Failure.permissions }
        guard !IsSecureEventInputEnabled() else { throw Failure.blocked }
        let app = AXUIElementCreateApplication(pid)
        let keys = [kAXMainWindowAttribute, kAXFrontmostAttribute]
        var raw: CFArray?
        guard AXUIElementSetMessagingTimeout(app, timeout) == .success else { throw Failure.stale }
        let status = AXUIElementCopyMultipleAttributeValues(app, keys as CFArray, [], &raw)
        if discovering, status == .cannotComplete { throw MenuReadTimeout() }
        guard status == .success, let values = raw as? [Any], values.count == keys.count,
              CFGetTypeID(values[0] as CFTypeRef) == AXUIElementGetTypeID() else { throw Failure.stale }
        guard values[1] as? Bool == false else { throw Failure.foreground }
        let main = values[0] as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(main, &owner) == .success, owner == pid else { throw Failure.stale }
        guard !IsSecureEventInputEnabled() else { throw Failure.blocked }
        return Handle(main)
    }

    @MainActor static func verifyMenuWindow(_ expected: Handle, pid: pid_t, id: CGWindowID) throws {
        let frameKeys = [kAXPositionAttribute, kAXSizeAttribute]
        var frame: CFArray?
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String:Any]],
              rows.count == 1, let row = rows.first,
              row[kCGWindowNumber as String] as? CGWindowID == id,
              row[kCGWindowOwnerPID as String] as? pid_t == pid,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let box = row[kCGWindowBounds as String] as? NSDictionary,
              let selected = CGRect(dictionaryRepresentation: box),
              AXUIElementSetMessagingTimeout(expected.element, 0.08) == .success,
              AXUIElementCopyMultipleAttributeValues(expected.element, frameKeys as CFArray, [], &frame) == .success,
              let parts = frame as? [Any], parts.count == frameKeys.count,
              let actual = Self.bounds(Dictionary(uniqueKeysWithValues: zip(frameKeys, parts))),
              Policy.matches(actual, selected) else { throw Failure.stale }
        guard !IsSecureEventInputEnabled() else { throw Failure.blocked }
    }

    func browserTabs(pid: pid_t,for action:NativeShortcut) throws -> BrowserTabState? {
        try check()
        guard let pinned else { throw Failure.stale }
        return try BrowserTabState.scan(pid: pid,for:action,mainWindow:pinned)
    }

    nonisolated func close() { closed.store(true, ordering: .releasing) }

    private func check() throws {
        try Task.checkCancellation()
        guard !closed.load(ordering: .acquiring) else { throw Failure.closed }
        guard !IsSecureEventInputEnabled() else { throw Failure.blocked }
    }

    func prepare(_ window: Policy.Window, firstScan: Bool = true, requireMain: Bool = false) throws {
        if firstScan { budget = ReadBudget() }
        chessWindow = nil
        staged = nil
        budget.phase = .prepare
        staged = try scan(window, requireMain: requireMain)
        budget.completedScan()
    }

    func publish(_ window: Policy.Window, chess:Bool) throws -> (text: String, squares: [Int: String], turn:ChessTurn?, centers: [Int: CGPoint], readback: WindowReadback) {
        defer { staged = nil }
        budget.phase = .publish
        let entries = try scan(window)
        guard let staged, WindowWorkspaceRows<Handle>.consistent(staged, entries) else { throw Failure.stale }
        var turn:ChessTurn?
        if chess,let pinned {
            let values=try attributes(pinned.element,[kAXTitleAttribute])
            let title = values[kAXTitleAttribute] as? String ?? ""
            guard !Policy.privateText(title) else { throw Failure.blocked }
            turn = ChessTurn(title)
        }
        var published=rows
        let text=try published.publish(entries)
        // Do not let a long list of toggles add an unbounded IPC pass.
        // Missing levels leave those actions unverified.
        let until=ContinuousClock.now.advanced(by:.milliseconds(100))
        var readback=try published.withLevels { handle in
            guard ContinuousClock.now<until else {return nil}
            let value=try attributes(handle.element,[kAXValueAttribute])[kAXValueAttribute]
            return (value as? NSNumber)?.doubleValue
        }
        rows=published
        if turn != nil && rows.squares.count != 64 {throw Failure.stale}
        chessWindow = chess && rows.squares.count == 64 ? window : nil
        var centers=rows.centers
        if chessWindow != nil, let parent=entries.first(where:{$0.control.square != nil})?.parent,
           let fields=try? attributes(parent.element,[kAXPositionAttribute,kAXSizeAttribute]),
           let view=Self.bounds(fields),Policy.valid(view),window.bounds.intersects(view) {
            // Metal Chess's square proxies can return projected bottom-up Y
            // inside the board view. Anchor the conversion to its actual frame,
            // including title-bar inset, and leave all AX actions untouched.
            let grid=Dictionary(uniqueKeysWithValues:rows.squares.compactMap { index,label -> (String,CGPoint)? in
                guard let p=centers[index] else {return nil}
                return (String(label.suffix(2)),p)
            })
            if grid.count==64 {
                if grid != boardGeometry {
                    boardTips=Self.align(grid,view:view,pid:window.pid)
                    boardGeometry=grid
                }
                for (index,label) in rows.squares {
                    centers[index]=boardTips[String(label.suffix(2))]
                }
            }
        }
        budget.completedScan()
        readback.windowBounds=window.bounds
        return (text, rows.squares, turn, centers, readback)
    }

    nonisolated static func projectedCenter(_ p:CGPoint,in view:CGRect)->CGPoint {
        CGPoint(x:p.x,y:view.minY+view.maxY-p.y)
    }

    // A projection is approximate near the edges of a perspective view.
    // Calibrate once per geometry, without a mouse move or an input event.
    // Cache by square name. Numeric AX row identifiers can change every turn.
    private static func align(_ grid:[String:CGPoint],view:CGRect,pid:pid_t)->[String:CGPoint] {
        let app=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.03)
        // A restored Metal board can take several frames to expose every
        // square. This budget runs only on the first observation per layout.
        let deadline=ContinuousClock.now.advanced(by:.milliseconds(420))
        func square(_ point:CGPoint)->String? {
            guard !Task.isCancelled,ContinuousClock.now<deadline,view.contains(point) else {return nil}
            var element:AXUIElement?,title:CFTypeRef?
            guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&element) == .success,
                  let element,AXUIElementCopyAttributeValue(element,kAXTitleAttribute as CFString,&title) == .success,
                  let label=title as? String else {return nil}
            let key=String(label.suffix(2))
            return grid[key] == nil ? nil:key
        }
        let sample=grid.max {abs($0.value.y-view.midY)<abs($1.value.y-view.midY)}
        let invert=sample.map {square($0.value) != $0.key} ?? true
        let positions=invert ? grid.mapValues{projectedCenter($0,in:view)} : grid
        var result=positions
        // Check every square once before spending more of the time budget on
        // perspective errors around the near and far ranks.
        var misses=[(String,CGPoint,CGPoint?)]()
        for (key,point) in positions {
            let hit=square(point)
            if hit != key { misses.append((key,point,hit.flatMap{positions[$0]})) }
        }
        for (key,point,neighbor) in misses {
            guard ContinuousClock.now<deadline,!Task.isCancelled else {break}
            let candidates=tipCandidates(point,neighbor:neighbor,grid:Array(positions.values))
            if let actual=candidates.first(where:{square($0)==key}) {result[key]=actual}
            }
        return result
    }

    // Hit-test fixed fractions of the local square pitch. Chess projects a
    // tilted board, and a piece can occlude its square's nominal center.
    // Only the drawing tip changes. The press always uses the AX button.
    nonisolated static func tipCandidates(_ point:CGPoint,neighbor:CGPoint?,grid:[CGPoint])->[CGPoint] {
        var points=[CGPoint]()
        if let neighbor {
            for fraction:CGFloat in [0.3,0.55,0.8,1] {
                points.append(CGPoint(x:point.x+(point.x-neighbor.x)*fraction,
                                      y:point.y+(point.y-neighbor.y)*fraction))
            }
        }
        guard let pitch=grid.map({hypot($0.x-point.x,$0.y-point.y)}).filter({$0>1 && $0.isFinite}).min() else {return points}
        for offset in [0.3*pitch,0.6*pitch,0.9*pitch] {
            for dy:CGFloat in [-1,1,0] {
                for dx:CGFloat in [0,1,-1] where dx != 0 || dy != 0 {
                    points.append(CGPoint(x:point.x+dx*offset,y:point.y+dy*offset))
                }
            }
        }
        return points
    }

    /// A polling hint only. Never refresh numbered controls or authorize
    /// delivery from a title. The caller still needs a full board observation.
    func chessTurn(_ window: Policy.Window) throws -> ChessTurn? {
        try check()
        guard let chessWindow else { return nil }
        guard window == chessWindow, let pinned else { throw Failure.stale }

        // Give each polling IPC a short timeout without changing the adaptive
        // budget of the next full scan. There is no suspension in this scope.
        let saved = budget
        budget = ReadBudget(seconds: 0.08)
        defer { budget = saved }
        let root = try resolve(window)
        guard CFEqual(root, pinned.element) else { throw Failure.stale }
        let node = try inspect(pinned.element, root: root, window: window, inherited: false, titleOnly: true)
        try background(window.pid)
        try check()
        guard let control = node.control, control.enabled else { return nil }
        return ChessTurn(control.title)
    }

    private func verifiedElement(_ index: Int, _ operation: Policy.Operation, window: Policy.Window,
                                validate: @MainActor @Sendable () throws -> Void) async throws -> AXUIElement {
        try check()
        if localMatch {
            guard case .press=operation,rows.squares.count==64,rows.squares[index] != nil,
                  chessWindow==window else {throw Failure.unsupported}
        }
        _ = try rows.lookup(index, operation)
        budget.phase = .rescan
        let fresh = try scan(window)
        budget.completedScan()
        let reference = try rows.verify(index, operation, fresh: fresh)
        try await validate()

        budget.phase = .recipient
        // The window, owning process and element are verified again after the
        // last suspension. Use the exact object, never a path or an ordinal.
        let root = try resolve(window)
        let container = try inspect(root, root: root, window: window, inherited: false)
        let element = reference.identity.element
        let info = try inspect(element, root: root, window: window, inherited: container.restricted)
        guard var control = info.control else { throw Failure.stale }
        try readField(element, control: &control)
        // The full scan above binds a virtual square to this exact handle.
        // Never substitute another handle after the last suspension.
        guard control == reference.control else { throw Failure.stale }
        try control.authorize(operation)
        // Numeric levels are separate from the published control. After
        // the last suspension, require the opposite binary state on the
        // exact authorized object. Never flip a newly satisfied setting.
        if let target=WindowPlan.checkboxPress {
            guard case .press=operation,index==target.row,control.role==kAXCheckBoxRole else {throw Failure.unsupported}
            let value=try attributes(element,[kAXValueAttribute])[kAXValueAttribute] as? NSNumber
            guard value?.doubleValue==(target.on ? 0:1) else {throw WindowPlanError.expired}
        }
        try background(window.pid)
        try check()
        return element
    }

    func perform(_ index: Int, _ operation: Policy.Operation, window: Policy.Window,
                 validate: @MainActor @Sendable () throws -> Void) async throws {
        defer { budget = ReadBudget() }
        let element:AXUIElement
        do {
            element=try await verifiedElement(index,operation,window:window,validate:validate)
        } catch Failure.stale {
#if DEBUG
            if let side = Self.fixtureSide {
                print("Workspace fixture AX verification retry", side, "last-phase", budget.phase.rawValue)
            }
#endif
            // A delayed Accessibility read is recoverable *before* delivery.
            // Keep the pinned window, published row and requested operation.
            // Never use a new index or a newly resolved substitute control.
            try await Task.sleep(for:.milliseconds(55))
            try await validate()
            element=try await verifiedElement(index,operation,window:window,validate:validate)
        }
        try check()
        // Verification may have needed a longer read timeout. Restore the
        // ordinary action deadline on the exact handle before delivery.
        guard AXUIElementSetMessagingTimeout(element, 0.25) == .success else { throw Failure.stale }
        let result: AXError
        switch operation {
        case .press:
            result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        case .set(let value):
            result = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, value as CFString)
        case .scroll(let down):
            let action = down ? kAXIncrementAction : kAXDecrementAction
            result = AXUIElementPerformAction(element, action as CFString)
        }
        switch result {
        case .success:
            rows.completed(index, operation)
            budget.completedScan()
        case .actionUnsupported, .attributeUnsupported: throw Failure.unsupported
        case .apiDisabled: throw Failure.permissions
        case .invalidUIElement:
#if DEBUG
            if let side = Self.fixtureSide { print("Workspace fixture AX dispatch", side, "invalidUIElement") }
#endif
            throw Failure.stale
        default: throw Failure.uncertain
        }
    }

    private func background(_ pid: pid_t) throws {
        let app = AXUIElementCreateApplication(pid)
        let flags = try attributes(app, [kAXFrontmostAttribute, kAXHiddenAttribute])
        guard localMatch || flags[kAXFrontmostAttribute] as? Bool == false else { throw Failure.foreground }
        guard flags[kAXHiddenAttribute] as? Bool != true else { throw Failure.stale }
    }

    private func resolve(_ window: Policy.Window, requireMain: Bool = false) throws -> AXUIElement {
        try check()
        let app = AXUIElementCreateApplication(window.pid)
        var keys = [kAXFrontmostAttribute, kAXWindowsAttribute]
        if requireMain { keys.append(kAXMainWindowAttribute) }
        let info = try attributes(app, keys)
        guard localMatch || info[kAXFrontmostAttribute] as? Bool == false else { throw Failure.foreground }
        let windows = try elements(info[kAXWindowsAttribute])
        guard (1...64).contains(windows.count) else { throw Failure.stale }
        var frames: [CGRect] = []
        var candidates: [AXUIElement] = []
        var standard = Set<Int>()
        for item in windows {
            try owned(item, by: window.pid)
            let fields = try attributes(item, [kAXRoleAttribute,kAXSubroleAttribute,kAXModalAttribute,
                                               kAXMinimizedAttribute,kAXPositionAttribute,kAXSizeAttribute])
            guard let role = fields[kAXRoleAttribute] as? String, let frame = Self.bounds(fields) else {
                throw Failure.stale
            }
            let subrole = fields[kAXSubroleAttribute] as? String ?? ""
            // macOS retains the old screen frame when a finished document
            // is in the Dock. It cannot be the selected on-screen window.
            if Policy.inDock(role:role,subrole:subrole,modal:fields[kAXModalAttribute] as? Bool,
                             minimized:fields[kAXMinimizedAttribute] as? Bool) {continue}
            let index=candidates.count
            candidates.append(item)
            // AppKit exposes nonmodal utility panels alongside a document.
            // Retain their geometry to detect ambiguity. Never operate on one.
            if Policy.nonmodalSibling(role:role,subrole:subrole,modal:fields[kAXModalAttribute] as? Bool,
                                      frame:frame,selected:window.bounds) {
                frames.append(frame)
                continue
            }
            try Policy.checkNode(role: role, subrole: subrole, protected: false,
                                 modal: fields[kAXModalAttribute] as? Bool == true, labels: [])
            if role == kAXWindowRole, subrole == kAXStandardWindowSubrole,
               fields[kAXModalAttribute] as? Bool == false,
               fields[kAXMinimizedAttribute] as? Bool != true { standard.insert(index) }
            frames.append(frame)
        }
        let index = try window.pair(frames)
        guard standard.contains(index) else { throw Failure.stale }
        let target = Handle(candidates[index])
        if let pinned, pinned != target { throw Failure.stale }
        // For menu dispatch compare AXMainWindow to the actual selected
        // AXWindows entry from this same read, including on a rescan.
        if requireMain {
            guard let main = handle(info[kAXMainWindowAttribute]) else { throw Failure.stale }
            try Self.requireRecipient(Handle(main), expected: target)
        }
        pinned = target
        return target.element
    }

    private struct Node {
        let children: [AXUIElement]
        let control: Policy.Control?
        let restricted: Bool
    }

    private func scan(_ window: Policy.Window, requireMain: Bool = false) throws -> [Entry] {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        let root = try resolve(window, requireMain: requireMain)
        var queue: [(AXUIElement, Bool, Handle?)] = [(root, false, nil)]
        var entries = [Entry]()
        var seen = Set<Handle>()
        var cursor = 0
        while cursor < queue.count {
            guard ContinuousClock.now < deadline else { throw Failure.stale }
            let (element, inherited, parent) = queue[cursor]
            cursor += 1
            let identity = Handle(element)
            guard seen.insert(identity).inserted else { throw Failure.stale }
            let node = try inspect(element, root: root, window: window, inherited: inherited)
            if let control = node.control {
                entries.append(Entry(identity: identity, control: control, parent: parent))
            }
            // A partial tree could conceal a sheet or a private input.
            guard node.children.count <= 512 - queue.count else { throw Failure.unsupported }
            queue.append(contentsOf: node.children.map { ($0, node.restricted, identity) })
        }
        // A complete, verified window can contain only a canvas. The caller
        // may read its pixels but will get no addressable AX controls.
        // Finish checking every sibling for a sheet, a secure field or a
        // credential label before asking for any editable field's AXValue.
        for index in entries.indices where entries[index].control.editable {
            guard ContinuousClock.now < deadline else { throw Failure.stale }
            let element = entries[index].identity.element
            let previous = entries[index].control
            let current = try inspect(element, root: root, window: window, inherited: previous.restrictedAncestor)
            guard current.control == previous else { throw Failure.stale }
            try readField(element, control: &entries[index].control)
        }
        try background(window.pid)
        return entries
    }

    private func readField(_ element: AXUIElement, control: inout Policy.Control) throws {
        guard control.editable, !control.restricted,
              let text = try attributes(element, [kAXValueAttribute])[kAXValueAttribute] as? String else { return }
        guard !Policy.privateField(text) else { throw Failure.blocked }
        guard text.utf8.count <= 2048 else { return }
        control.value = text
        var writable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable)
        control.writable = try budget.accepted(status) && writable.boolValue
    }

    private func inspect(_ element: AXUIElement, root: AXUIElement,
                         window: Policy.Window, inherited: Bool, titleOnly: Bool = false) throws -> Node {
        try owned(element, by: window.pid)
        let isRoot = CFEqual(root, element)
        var names = [kAXRoleAttribute,kAXSubroleAttribute,kAXTitleAttribute,kAXDescriptionAttribute,
                     kAXIdentifierAttribute,kAXHelpAttribute,kAXPlaceholderValueAttribute,kAXModalAttribute,
                     kAXPositionAttribute,kAXSizeAttribute,kAXEnabledAttribute]
        if titleOnly {
            guard isRoot else { throw Failure.stale }
            names.append(kAXMinimizedAttribute)
        } else {
            names += [kAXChildrenAttribute,kAXOrientationAttribute,kAXWindowAttribute,
                      kAXTopLevelUIElementAttribute,kAXParentAttribute]
        }
        // Some providers advertise supplementary protection and sheet flags.
        // Only read provider-advertised extensions via the public AX API.
        var raw: CFArray?
        guard AXUIElementSetMessagingTimeout(element, budget.seconds) == .success,
              try budget.accepted(AXUIElementCopyAttributeNames(element, &raw)),
              let advertised = raw as? [String] else { throw Failure.stale }
        names += advertised.filter {
            $0 == "AXProtectedContent" || $0 == "AXSheets" || $0 == kAXVerticalScrollBarAttribute
        }
        let fields = try attributes(element, names)
        guard let role = fields[kAXRoleAttribute] as? String, !role.isEmpty else { throw Failure.stale }
        let subrole = fields[kAXSubroleAttribute] as? String ?? ""
        var control = Policy.Control(role: role, subrole: subrole,
                                     title: fields[kAXTitleAttribute] as? String ?? "",
                                     detail: fields[kAXDescriptionAttribute] as? String ?? "",
                                     placeholder: fields[kAXPlaceholderValueAttribute] as? String ?? "",
                                     identifier: fields[kAXIdentifierAttribute] as? String ?? "",
                                     help: fields[kAXHelpAttribute] as? String ?? "",
                                     bounds: Self.bounds(fields) ?? .null,
                                     enabled: fields[kAXEnabledAttribute] as? Bool == true,
                                     vertical: fields[kAXOrientationAttribute] as? String == kAXVerticalOrientationValue,
                                     restrictedAncestor: inherited)
        let protected = advertised.contains("AXProtectedContent") && fields["AXProtectedContent"] as? Bool != false
        try Policy.checkNode(role: role, subrole: subrole, protected: protected,
                             modal: fields[kAXModalAttribute] as? Bool == true, labels: control.metadata)
        guard try elements(fields["AXSheets"]).isEmpty else { throw Failure.stale }
        if isRoot {
            guard role == kAXWindowRole, subrole == kAXStandardWindowSubrole,
                  Policy.matches(control.bounds, window.bounds) else { throw Failure.stale }
            if titleOnly {
                guard fields[kAXModalAttribute] as? Bool == false,
                      fields[kAXMinimizedAttribute] as? Bool != true else { throw Failure.stale }
                return Node(children: [], control: control, restricted: control.restricted)
            }
        } else {
            guard role != kAXWindowRole else {throw Failure.stale}
            if let value=fields[kAXWindowAttribute] {
                guard let owner=handle(value),CFEqual(root,owner) else {throw Failure.stale}
            } else {
                // A Metal board may report only an AXParent. AppKit can
                // insert a content view between the group and its window.
                // The group itself is never actionable.
                guard role == kAXGroupRole,let parent=handle(fields[kAXParentAttribute]) else {throw Failure.stale}
                if !CFEqual(parent,root) {
                    try owned(parent,by:window.pid)
                    let ancestor=try attributes(parent,[kAXWindowAttribute])
                    guard let outer=handle(ancestor[kAXWindowAttribute]),CFEqual(outer,root) else {throw Failure.stale}
                }
            }
            if let top = fields[kAXTopLevelUIElementAttribute] {
                guard let container = handle(top), CFEqual(root, container) else { throw Failure.stale }
            }
        }
        var children = try elements(fields[kAXChildrenAttribute])
        if role == kAXScrollAreaRole, let bar = handle(fields[kAXVerticalScrollBarAttribute]),
           !children.contains(where: { CFEqual($0, bar) }) {
            children.append(bar)
        }
        let restricted = control.restricted
        let skip = Node(children: children, control: nil, restricted: restricted)
        if isRoot { return skip }

        if role == kAXStaticTextRole {
            let value = try attributes(element, [kAXValueAttribute])[kAXValueAttribute]
            let text = value as? String ?? (value as? NSNumber)?.stringValue
            if let text, Policy.privateText(text) { throw Failure.blocked }
            if control.title.isEmpty { control.title = text ?? "" }
        }
        guard Policy.valid(control.bounds), control.bounds.intersects(window.bounds) else { return skip }
        switch role {
        case kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXScrollBarRole:
            if !subrole.isEmpty && role != kAXScrollBarRole { return skip }
            var actions: CFArray?
            if try budget.accepted(AXUIElementCopyActionNames(element, &actions)), let names = actions as? [String] {
                control.actions = Set(names)
            }
        case kAXStaticTextRole, kAXTextFieldRole, kAXTextAreaRole:
            if role == kAXStaticTextRole && control.label.isEmpty { return skip }
            if role == kAXStaticTextRole { control.enabled = true }
        default: return skip
        }
        return Node(children: children, control: control, restricted: restricted)
    }

    private func owned(_ element: AXUIElement, by pid: pid_t) throws {
        try check()
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { throw Failure.stale }
    }

    private func handle(_ raw: Any?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
        return (raw as! AXUIElement)
    }

    private func elements(_ raw: Any?) throws -> [AXUIElement] {
        guard let raw else { return [] }
        guard let list = raw as? [Any], list.count <= 512 else { throw Failure.unsupported }
        return try list.map { item in
            guard let element = handle(item) else { throw Failure.stale }
            return element
        }
    }

    private static func bounds(_ fields: [String: Any]) -> CGRect? {
        guard let origin = fields[kAXPositionAttribute], let dimensions = fields[kAXSizeAttribute],
              CFGetTypeID(origin as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(dimensions as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(origin as! AXValue, .cgPoint, &point),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    /// Missing optional attributes are common. An IPC failure, even for one
    /// field in a successful multi-read, must invalidate the observation.
    private func attributes(_ element: AXUIElement, _ names: [String]) throws -> [String: Any] {
        try check()
        var result: CFArray?
        guard AXUIElementSetMessagingTimeout(element, budget.seconds) == .success,
              try budget.accepted(AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &result)),
              let values = result as? [Any], values.count == names.count else { throw Failure.stale }
        var fields = [String: Any]()
        for (key, value) in zip(names, values) {
            if value is NSNull { continue }
            if CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(),
               AXValueGetType(value as! AXValue) == .axError {
                var error = AXError.failure
                guard AXValueGetValue(value as! AXValue, .axError, &error) else { throw Failure.stale }
                _ = try budget.accepted(error)
                guard error == .attributeUnsupported || error == .noValue else { throw Failure.stale }
                continue
            }
            fields[key] = value
        }
        return fields
    }
}
