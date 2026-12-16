import ApplicationServices
import Foundation

public enum YouTubeResults {
    private static let origin = "https://www.youtube.com"

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static func terms(_ query: String) -> Set<String> {
        words(query).subtracting(["a", "an", "the", "by", "on", "of", "for", "and",
                                  "play", "youtube", "official", "music", "video", "song", "audio"])
    }

    public static func match(title: String, link: URL, query: String) -> URL? {
        guard query.utf8.count <= 512, title.utf8.count <= 2048,
              link.absoluteString.utf8.count <= 4096,
              link.absoluteString.hasPrefix(origin + "/watch?"),
              let parts = URLComponents(url: link, resolvingAgainstBaseURL: true),
              parts.fragment == nil, let items = parts.queryItems else { return nil }
        let ids = items.filter { $0.name == "v" }
        guard ids.count == 1, let id = ids.first?.value, id.utf8.count == 11,
              id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let required = terms(query)
        guard !required.isEmpty, required.isSubset(of: words(title)) else { return nil }
        return URL(string: origin + "/watch?v=" + id)
    }

    private static func isResults(_ url: URL, query: String) -> Bool {
        let prefix = origin + "/results?search_query="
        let raw = url.absoluteString
        guard raw.utf8.count <= 4096, raw.hasPrefix(prefix) else { return false }
        let encoded = raw.dropFirst(prefix.count)
        guard !encoded.contains("&"), !encoded.contains("#") else { return false }
        return encoded.replacingOccurrences(of: "+", with: " ").removingPercentEncoding == query
    }

    /// The caller supplies the browser PID only for an explicit play request.
    public static func find(query: String, browserPID: pid_t) async -> URL? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        let worker = Task.detached(priority: .userInitiated) { () -> URL? in
            guard browserPID > 0, query.utf8.count <= 512, !terms(query).isEmpty,
                  !Task.isCancelled, AXIsProcessTrusted() else { return nil }
            let scan = Scan(app: AXUIElementCreateApplication(browserPID), query: query, deadline: deadline)
            return try? await scan.run()
        }
        return await withTaskCancellationHandler {
            let result = await worker.value
            return Task.isCancelled || ContinuousClock.now >= deadline ? nil : result
        } onCancel: {
            worker.cancel()
        }
    }

    private final class Scan {
        let app: AXUIElement
        let query: String
        let deadline: ContinuousClock.Instant
        private var focusedItem: AXUIElement?

        init(app: AXUIElement, query: String, deadline: ContinuousClock.Instant) {
            self.app = app
            self.query = query
            self.deadline = deadline
        }

        private enum Failure: Error { case unavailable, loading }

        private func check(_ element: AXUIElement) throws {
            guard !Task.isCancelled, ContinuousClock.now < deadline,
                  AXUIElementSetMessagingTimeout(element, 0.12) == .success
            else { throw Failure.unavailable }
        }

        private func read(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
            try check(element)
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, key as CFString, &value) {
            case .success: return value
            case .attributeUnsupported, .noValue: return nil
            default: throw Failure.unavailable
            }
        }

        private func element(_ object: AXUIElement, _ key: String) throws -> AXUIElement {
            guard let value = try read(object, key), CFGetTypeID(value) == AXUIElementGetTypeID()
            else { throw Failure.unavailable }
            return value as! AXUIElement
        }

        private func url(_ object: AXUIElement) throws -> URL? {
            let value = try read(object, kAXURLAttribute)
            if let url = value as? URL { return url }
            guard let text = value as? String, text.utf8.count <= 4096 else { return nil }
            return URL(string: text)
        }

        private func children(_ node: AXUIElement, structural: Bool = false) throws -> [AXUIElement] {
            let keys = structural ? [kAXChildrenAttribute] : [kAXVisibleChildrenAttribute, kAXChildrenAttribute]
            for key in keys {
                try check(node)
                var values: CFArray?
                let status = AXUIElementCopyAttributeValues(node, key as CFString, 0, 96, &values)
                switch status {
                case .attributeUnsupported, .noValue: continue
                case .cannotComplete: throw Failure.loading
                case .success:
                    guard let list = values as? [AXUIElement] else { throw Failure.unavailable }
                    if !list.isEmpty { return list }
                default: throw Failure.unavailable
                }
            }
            return []
        }

        // Only decode the geometry attributes, never the control's value.
        private func bounds(_ node: AXUIElement) throws -> CGRect? {
            guard let position = try read(node, kAXPositionAttribute),
                  let size = try read(node, kAXSizeAttribute),
                  CFGetTypeID(position) == AXValueGetTypeID(),
                  CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var extent = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &extent),
                  origin.x.isFinite, origin.y.isFinite, extent.width.isFinite, extent.height.isFinite,
                  extent.width > 0, extent.height > 0 else { return nil }
            return CGRect(origin: origin, size: extent)
        }

        private func focusedWindow() throws -> AXUIElement {
            guard try read(app, kAXFrontmostAttribute) as? Bool == true else { throw Failure.unavailable }
            let window = try element(app, kAXFocusedWindowAttribute)
            guard try read(window, kAXMinimizedAttribute) as? Bool == false else { throw Failure.unavailable }
            return window
        }

        private func verify(_ window: AXUIElement, area: AXUIElement? = nil) throws {
            guard CFEqual(try focusedWindow(), window) else { throw Failure.unavailable }
            if let focusedItem {
                guard CFEqual(try element(app, kAXFocusedUIElementAttribute), focusedItem)
                else { throw Failure.unavailable }
            }
            if let area {
                guard let page = try url(area), isResults(page, query: query)
                else { throw Failure.unavailable }
            }
        }

        // Search window structure only. Web areas are leaves until their URL is verified.
        private func document(_ window: AXUIElement, frame: CGRect) throws -> AXUIElement? {
            var stack = [(window, 0)]
            var found: AXUIElement?
            var count = 0
            while let (node, depth) = stack.popLast() {
                count += 1
                guard count <= 192 else { throw Failure.unavailable }
                if count % 12 == 0 { try verify(window) }
                guard let role = try read(node, kAXRoleAttribute) as? String else { continue }
                if role == "AXWebArea" {
                    guard let page = try url(node), isResults(page, query: query),
                          let rect = try bounds(node), !frame.intersection(rect).isEmpty else { continue }
                    guard found == nil else { throw Failure.unavailable }
                    found = node
                } else if depth == 0 || ["AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea",
                                          "AXGenericContainer"].contains(role) {
                    guard depth < 16 else { continue }
                    for child in try children(node, structural: true).reversed() {
                        stack.append((child, depth + 1))
                    }
                }
            }
            return found
        }

        private func candidate(_ node: AXUIElement, viewport: CGRect) throws -> URL? {
            guard let rect = try bounds(node), !viewport.intersection(rect).isEmpty,
                  let link = try url(node) else { return nil }
            for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
                if let text = try read(node, key) as? String,
                   let result = match(title: text, link: link, query: query) { return result }
            }
            return nil
        }

        private func search(_ area: AXUIElement, window: AXUIElement, frame: CGRect) throws -> URL? {
            try verify(window, area: area)
            guard let rect = try bounds(area) else { throw Failure.loading }
            let viewport = frame.intersection(rect)
            guard !viewport.isEmpty else { throw Failure.loading }
            var stack = [(area, 0)]
            var remaining = 512
            while let (node, depth) = stack.popLast(), remaining > 0 {
                if remaining % 12 == 0 { try verify(window, area: area) }
                remaining -= 1
                guard try read(app, kAXFrontmostAttribute) as? Bool == true else { throw Failure.unavailable }
                guard let role = try read(node, kAXRoleAttribute) as? String else { continue }
                if role == "AXLink" {
                    try verify(window, area: area)
                    if let result = try candidate(node, viewport: viewport) {
                        guard try bounds(window) == frame,
                              let current = try document(window, frame: frame), CFEqual(current, area),
                              try bounds(area) == rect,
                              try candidate(node, viewport: viewport) == result else { throw Failure.unavailable }
                        try verify(window, area: area)
                        return result
                    }
                    continue
                }
                guard depth < 24, depth == 0 || ["AXGroup", "AXList", "AXRow", "AXSection",
                    "AXScrollArea", "AXTable", "AXCell", "AXGenericContainer"].contains(role)
                else { continue }
                for child in try children(node).reversed() { stack.append((child, depth + 1)) }
            }
            return nil
        }

        func run() async throws -> URL? {
            let window = try focusedWindow()
            var pinned: AXUIElement?
            for _ in 0..<27 {
                try verify(window, area: pinned)
                do {
                    guard let frame = try bounds(window),
                          let area = try document(window, frame: frame) else { throw Failure.loading }
                    if let pinned, !CFEqual(area, pinned) { return nil }
                    if pinned == nil {
                        // Focus can be in browser chrome. It need not be a document descendant.
                        if let item = try read(app, kAXFocusedUIElementAttribute) {
                            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
                            focusedItem = (item as! AXUIElement)
                        }
                        pinned = area
                    }
                    if let result = try search(area, window: window, frame: frame) { return result }
                } catch Failure.loading {
                    // The window may exist before its web area or results are populated.
                }
                guard ContinuousClock.now.advanced(by: .milliseconds(150)) < deadline else { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            return nil
        }
    }
}
