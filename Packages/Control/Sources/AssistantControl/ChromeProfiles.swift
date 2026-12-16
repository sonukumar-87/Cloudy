import ApplicationServices
import Foundation

/// User-directed selection in the Mac menu bar. This never enters the browser's
/// document tree. The application verifies the frontmost Chrome PID first.
public enum ChromeProfiles {
    public enum Outcome: Equatable, Sendable {
        case selected, current, missing, ambiguous, access, inactive, unavailable, unverified
    }

    struct Row: Equatable {
        let label: String
        let enabled: Bool
        let checked: Bool
        init(_ label: String, enabled: Bool = true, checked: Bool = false) {
            self.label = label
            self.enabled = enabled
            self.checked = checked
        }
    }
    protocol Menu {
        func rows() throws -> [Row]
        func select(_ index: Int, matching snapshot: [Row]) throws -> Bool
    }

    static func normalize(_ label: String) -> String {
        label.precomposedStringWithCanonicalMapping.split(whereSeparator:\.isWhitespace)
            .joined(separator:" ").lowercased()
    }

    /// Chromium places profile names before the separator that precedes
    /// management commands. A menu without that boundary cannot be trusted.
    static func profileRows(_ rows: [Row]) -> [Row]? {
        guard let end = rows.firstIndex(where:{ $0.label.isEmpty && !$0.enabled }),
              end > 0, rows[..<end].allSatisfy({ !$0.label.isEmpty }) else { return nil }
        return Array(rows[..<end])
    }

    enum Failure: Error { case changed, unavailable, inactive, access }
    /// Read-only corroboration for the vision operator. No names leave the
    /// menu, no controls are pressed, and the answer cannot select a target.
    static func evidence(_ rows:[Row], request:String) -> String? {
        let words = normalize(request).split { !$0.isLetter && !$0.isNumber }
        guard words.contains("profile") || words.contains("profiles"),
              !rows.isEmpty, rows.filter(\.checked).count == 1 else { return nil }
        let query = " " + normalize(request) + " "
        let matches = rows.filter { row in
            let name = normalize(row.label)
            return !name.isEmpty && query.contains(" "+name+" ")
        }
        guard matches.count == 1, let only = matches.first else {
            return matches.isEmpty ? "No complete profile label matched the request in the Chrome menu." : nil
        }
        return only.checked ? "Matching Chrome profile is checked. Exact profile already active." : "Matching Chrome profile is not checked."
    }

    public static func checkedState(request:String, browserPID:pid_t) async -> String? {
        guard browserPID > 0, AXIsProcessTrusted(),request.lowercased().contains("profile") else { return nil }
        return await Task.detached(priority:.userInitiated) {
            let menu = NativeMenu(app:AXUIElementCreateApplication(browserPID),deadline:.now.advanced(by:.milliseconds(250)))
            guard let rows = try? menu.rows() else { return nil as String? }
            return evidence(rows, request:request)
        }.value
    }
    static func choose(_ name: String, in menu: some Menu, until deadline: ContinuousClock.Instant) async -> Outcome {
        let key = normalize(name)
        guard !key.isEmpty else { return .missing }
        var pressed = false
        do {
            while !Task.isCancelled && ContinuousClock.now < deadline {
                let items: [Row]
                do { items = try menu.rows() }
                catch Failure.unavailable {
                    try await Task.sleep(for:.milliseconds(65))
                    continue
                }
                let matches = items.indices.filter { normalize(items[$0].label) == key }
                if pressed {
                    if matches.count == 1, let index = matches.first, items[index].checked { return .selected }
                    try await Task.sleep(for:.milliseconds(45))
                    continue
                }
                guard let index = matches.first else { return .missing }
                guard matches.count == 1 else { return .ambiguous }
                if items[index].checked { return .current }
                guard items[index].enabled, !Task.isCancelled, ContinuousClock.now < deadline else { return .unavailable }
                // A slow AXPress can return an error even when delivered.
                // Never press twice, even when verification times out.
                pressed = true
                guard try menu.select(index, matching:items) else { return .unverified }
            }
        } catch Failure.access { return .access }
          catch Failure.inactive { return pressed ? .unverified : .inactive }
          catch Failure.changed { return .unavailable }
          catch {}
        return pressed ? .unverified : .unavailable
    }

    public static func choose(_ name: String, browserPID: pid_t) async -> Outcome {
        guard browserPID > 0, !Task.isCancelled else { return .inactive }
        guard AXIsProcessTrusted() else { return .access }
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(1500))
        let worker = Task.detached(priority:.userInitiated) {
            let menu = NativeMenu(app:AXUIElementCreateApplication(browserPID), deadline:deadline)
            return await choose(name, in:menu, until:deadline)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private struct NativeMenu: Menu {
        let app: AXUIElement
        let deadline: ContinuousClock.Instant
        private func check(_ node: AXUIElement) throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, AXUIElementSetMessagingTimeout(node,0.12) == .success
            else { throw Failure.unavailable }
        }
        private func read(_ node: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
            try check(node)
            var result: CFTypeRef?
            switch AXUIElementCopyAttributeValue(node,attribute as CFString,&result) {
            case .success: return result
            case .attributeUnsupported, .noValue: return nil
            case .apiDisabled: throw Failure.access
            default: throw Failure.unavailable
            }
        }
        private func children(_ node: AXUIElement) throws -> [AXUIElement] {
            guard let values = try read(node,kAXChildrenAttribute) as? [AXUIElement],
                  (1...128).contains(values.count) else { throw Failure.unavailable }
            return values
        }
        private func active() throws {
            guard AXIsProcessTrusted() else { throw Failure.access }
            guard try read(app,kAXFrontmostAttribute) as? Bool == true else { throw Failure.inactive }
        }
        private func snapshot() throws -> ([Row],[AXUIElement]) {
            try active()
            guard let bar = try read(app,kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID()
            else { throw Failure.unavailable }
            let headings = try children(bar as! AXUIElement).filter { node in
                guard let title = try read(node,kAXTitleAttribute) as? String,
                      ["Profiles","People"].contains(title) else { return false }
                return try read(node,kAXRoleAttribute) as? String == kAXMenuBarItemRole
            }
            guard headings.count == 1, let heading = headings.first,
                  let menu = try children(heading).first, try read(menu,kAXRoleAttribute) as? String == kAXMenuRole
            else { throw Failure.unavailable }
            let nodes = try children(menu)
            var rows:[Row] = []
            for node in nodes {
                guard try read(node,kAXRoleAttribute) as? String == kAXMenuItemRole else { throw Failure.unavailable }
                let title = try read(node,kAXTitleAttribute) as? String ?? ""
                let enabled = try read(node,kAXEnabledAttribute) as? Bool ?? false
                let mark = try read(node,kAXMenuItemMarkCharAttribute) as? String ?? ""
                rows.append(Row(title,enabled:enabled,checked:!mark.isEmpty))
                if title.isEmpty && !enabled { break }
            }
            guard let profiles = profileRows(rows) else { throw Failure.unavailable }
            return (profiles,Array(nodes.prefix(profiles.count)))
        }
        func rows() throws -> [Row] { try snapshot().0 }
        func select(_ index: Int, matching prior: [Row]) throws -> Bool {
            let (rows,nodes) = try snapshot()
            guard rows == prior, nodes.indices.contains(index),rows[index].enabled,
                  !rows[index].checked else { throw Failure.changed }
            let target = nodes[index]
            try active()
            guard try read(target,kAXTitleAttribute) as? String == rows[index].label,
                  try read(target,kAXEnabledAttribute) as? Bool == true else { throw Failure.changed }
            try check(target)
            return AXUIElementPerformAction(target,kAXPressAction as CFString) == .success
        }
    }
}
