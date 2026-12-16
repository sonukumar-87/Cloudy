import ApplicationServices
import Carbon
import Foundation
import Synchronization

/// All AX objects, including the retained window and controls, stay on this
/// actor. Only scalar window metadata and rendered text cross the boundary.
actor WindowWorkspaceAX {
    typealias Policy = WindowWorkspacePolicy
    typealias Failure = WindowWorkspace.Failure

    private struct Handle: Hashable {
        let element: AXUIElement
        static func == (a: Self, b: Self) -> Bool { CFEqual(a.element, b.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    private typealias Entry = WindowWorkspaceRows<Handle>.Entry
    private let closed = Atomic(false)
    private var pinned: Handle?
    private var staged: [Entry]?
    private var rows = WindowWorkspaceRows<Handle>()

    // A suspended or busy app can miss several short AX deadlines in a row.
    // Let the existing bounded re-read give that app one longer opportunity.
    // This applies only to reads. A failed dispatch is never repeated.
    struct ReadBudget {
        private(set) var seconds:Float = 0.25

        mutating func accepted(_ status:AXError) throws -> Bool {
            switch status {
            case .success: return true
            case .cannotComplete:
                seconds = 0.8
                throw Failure.stale
            case .apiDisabled: throw Failure.permissions
            case .invalidUIElement: throw Failure.stale
            default: return false
            }
        }

        mutating func completedScan() { seconds = 0.25 }
    }
    private var budget = ReadBudget()

    nonisolated func close() { closed.store(true, ordering: .releasing) }

    private func check() throws {
        try Task.checkCancellation()
        guard !closed.load(ordering: .acquiring) else { throw Failure.closed }
        guard !IsSecureEventInputEnabled() else { throw Failure.blocked }
    }

    func prepare(_ window: Policy.Window) throws {
        staged = nil
        staged = try scan(window)
    }

    func publish(_ window: Policy.Window) throws -> String {
        defer { staged = nil }
        let entries = try scan(window)
        guard entries == staged else { throw Failure.stale }
        return try rows.publish(entries)
    }

    private func verifiedElement(_ index: Int, _ operation: Policy.Operation, window: Policy.Window,
                                validate: @MainActor @Sendable () throws -> Void) async throws -> AXUIElement {
        try check()
        _ = try rows.lookup(index, operation)
        let fresh = try scan(window)
        let reference = try rows.verify(index, operation, fresh: fresh)
        try await validate()

        // The window, owning process and element are verified again after the
        // last suspension. Use the exact object, never a path or an ordinal.
        let root = try resolve(window)
        let container = try inspect(root, root: root, window: window, inherited: false)
        let element = reference.identity.element
        let info = try inspect(element, root: root, window: window, inherited: container.restricted)
        guard var control = info.control else { throw Failure.stale }
        try readField(element, control: &control)
        _ = try rows.verify(index, operation, fresh: [Entry(identity: reference.identity, control: control)])
        try background(window.pid)
        try check()
        return element
    }

    func perform(_ index: Int, _ operation: Policy.Operation, window: Policy.Window,
                 validate: @MainActor @Sendable () throws -> Void) async throws {
        let element:AXUIElement
        do {
            element=try await verifiedElement(index,operation,window:window,validate:validate)
        } catch Failure.stale {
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
        case .success: rows.completed(index, operation)
        case .actionUnsupported, .attributeUnsupported: throw Failure.unsupported
        case .apiDisabled: throw Failure.permissions
        case .invalidUIElement: throw Failure.stale
        default: throw Failure.uncertain
        }
    }

    private func background(_ pid: pid_t) throws {
        let app = AXUIElementCreateApplication(pid)
        let flags = try attributes(app, [kAXFrontmostAttribute, kAXHiddenAttribute])
        guard flags[kAXFrontmostAttribute] as? Bool == false else { throw Failure.foreground }
        guard flags[kAXHiddenAttribute] as? Bool != true else { throw Failure.stale }
    }

    private func resolve(_ window: Policy.Window) throws -> AXUIElement {
        try check()
        let app = AXUIElementCreateApplication(window.pid)
        let info = try attributes(app, [kAXFrontmostAttribute, kAXWindowsAttribute])
        guard info[kAXFrontmostAttribute] as? Bool == false else { throw Failure.foreground }
        let windows = try elements(info[kAXWindowsAttribute])
        guard (1...64).contains(windows.count) else { throw Failure.stale }
        var frames: [CGRect] = []
        var standard = Set<Int>()
        for (index, item) in windows.enumerated() {
            try owned(item, by: window.pid)
            let fields = try attributes(item, [kAXRoleAttribute,kAXSubroleAttribute,kAXModalAttribute,
                                               kAXMinimizedAttribute,kAXPositionAttribute,kAXSizeAttribute])
            guard let role = fields[kAXRoleAttribute] as? String, let frame = bounds(fields) else {
                throw Failure.stale
            }
            let subrole = fields[kAXSubroleAttribute] as? String ?? ""
            try Policy.checkNode(role: role, subrole: subrole, protected: false,
                                 modal: fields[kAXModalAttribute] as? Bool == true, labels: [])
            if role == kAXWindowRole, subrole == kAXStandardWindowSubrole,
               fields[kAXModalAttribute] as? Bool == false,
               fields[kAXMinimizedAttribute] as? Bool != true { standard.insert(index) }
            frames.append(frame)
        }
        let index = try window.pair(frames)
        guard standard.contains(index) else { throw Failure.stale }
        let target = Handle(element: windows[index])
        if let pinned, pinned != target { throw Failure.stale }
        pinned = target
        return target.element
    }

    private struct Node {
        let children: [AXUIElement]
        let control: Policy.Control?
        let restricted: Bool
    }

    private func scan(_ window: Policy.Window) throws -> [Entry] {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1500))
        let root = try resolve(window)
        var queue = [(root, false)]
        var entries = [Entry]()
        var seen = Set<Handle>()
        var cursor = 0
        while cursor < queue.count {
            guard ContinuousClock.now < deadline else { throw Failure.stale }
            let (element, inherited) = queue[cursor]
            cursor += 1
            let identity = Handle(element: element)
            guard seen.insert(identity).inserted else { throw Failure.stale }
            let node = try inspect(element, root: root, window: window, inherited: inherited)
            if let control = node.control { entries.append(Entry(identity: identity, control: control)) }
            // A partial tree could conceal a sheet or a private input.
            guard node.children.count <= 512 - queue.count else { throw Failure.unsupported }
            queue.append(contentsOf: node.children.map { ($0, node.restricted) })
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
        budget.completedScan()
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
                         window: Policy.Window, inherited: Bool) throws -> Node {
        try owned(element, by: window.pid)
        let isRoot = CFEqual(root, element)
        var names = [kAXRoleAttribute,kAXSubroleAttribute,kAXTitleAttribute,kAXDescriptionAttribute,
                     kAXIdentifierAttribute,kAXHelpAttribute,kAXPlaceholderValueAttribute,kAXModalAttribute,
                     kAXPositionAttribute,kAXSizeAttribute,kAXChildrenAttribute,kAXEnabledAttribute,
                     kAXOrientationAttribute,kAXWindowAttribute,kAXTopLevelUIElementAttribute]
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
                                     bounds: bounds(fields) ?? .null,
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
        } else {
            guard role != kAXWindowRole, let owner = handle(fields[kAXWindowAttribute]), CFEqual(root, owner)
            else { throw Failure.stale }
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

    private func bounds(_ fields: [String: Any]) -> CGRect? {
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
