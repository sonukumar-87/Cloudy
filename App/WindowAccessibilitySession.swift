import AppKit
import ApplicationServices

/// Per-process accessibility support for web controls. Only undo a change
/// made by this session. This does not grant macOS permissions.
@MainActor final class WindowAccessibilitySession {
    enum Attachment {
        case unavailable, busy, alreadyEnabled, enabled(() -> Void)
    }
    private var current: pid_t?
    private var restore: (() -> Void)?
    private var attempt = 0
    private var retry:Task<Void,Never>?
    private let attach: (pid_t) -> Attachment
    private let isCurrent:(pid_t)->Bool

    /// Overlapping observations of the same browser share one registration.
    /// Each change restarts Chromium's debounce. A scope that ends early
    /// must never take the page tree away from a still-active reader.
    @MainActor final class Requests {
        private struct Entry {
            var count:Int
            let restore:()->Void
            let generation:UUID
        }
        private var entries=[pid_t:Entry]()
        func acquire(_ pid:pid_t,request:(pid_t)->Attachment)->Attachment {
            let generation:UUID
            if var entry=entries[pid] {
                entry.count+=1
                entries[pid]=entry
                generation=entry.generation
            } else {
                let result=request(pid)
                guard case .enabled(let release)=result else {return result}
                generation=UUID()
                entries[pid]=Entry(count:1,restore:release,generation:generation)
            }
            var active=true
            return .enabled { [self] in
                guard active,var entry=entries[pid],entry.generation==generation else {return}
                active=false
                entry.count-=1
                if entry.count>0 {entries[pid]=entry;return}
                entries.removeValue(forKey:pid)
                entry.restore()
            }
        }
    }
    private static let requests=Requests()
    init(request: ((pid_t) -> Attachment)? = nil, isCurrent: ((pid_t)->Bool)? = nil) {
        self.attach = request ?? {pid in Self.requests.acquire(pid,request:Self.request)}
        self.isCurrent = isCurrent ?? {NSWorkspace.shared.frontmostApplication?.processIdentifier == $0}
    }

    // Chrome uses a counted, delayed accessibility request. Read the
    // existing state first and always pair our own request with one release.
    // https://github.com/chromium/chromium/blob/main/chrome/browser/chrome_browser_application_mac.mm
    static func requestsBrowserPages(_ id:String?) -> Bool {
        guard let id,let host=NativeShortcut.Host(rawValue:id) else {return false}
        return [.chrome,.chromium,.edge,.brave].contains(host)
    }
    static func attached(_ status:AXError,browser:Bool)->Bool {
        // Chrome handles the notification then forwards it to NSApplication,
        // which can report notImplemented even though Chrome received it.
        status == .success || (browser && status == .notImplemented)
    }
    private static func request(_ pid:pid_t) -> Attachment {
        guard let app = NSRunningApplication(processIdentifier:pid),!app.isTerminated else {return .unavailable}
        let browser=requestsBrowserPages(app.bundleIdentifier)
        let key = (browser ? "AXEnhancedUserInterface":"AXManualAccessibility") as CFString
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root,0.08)
        var previous:CFTypeRef?
        let read = AXUIElementCopyAttributeValue(root,key,&previous)
        if read == .cannotComplete || read == .failure {return .busy}
        // During launch the front window can appear before Chrome exposes
        // the application attribute. A failed read has not changed anything.
        guard read == .success,let wasOn = previous as? Bool else {
            return browser ? .busy : .unavailable
        }
        if wasOn {return .alreadyEnabled}
        let write = AXUIElementSetAttributeValue(root,key,kCFBooleanTrue)
        // A timeout during the write is ambiguous. Never increment Chrome's
        // request counter twice by replaying a write that may have landed.
        guard attached(write,browser:browser) || (browser && write == .cannotComplete) else {
            return write == .cannotComplete ? .busy : .unavailable
        }
        return .enabled {
            guard !app.isTerminated else {return}
            AXUIElementSetAttributeValue(root,key,kCFBooleanFalse)
        }
    }

    @discardableResult func select(_ pid:pid_t) -> Bool {
        guard current != pid else {return false}
        finish()
        current = pid
        return tryAttach(pid)
    }

    private func tryAttach(_ pid:pid_t)->Bool {
        attempt += 1
        switch attach(pid) {
        case .enabled(let release):
            restore = release
            return true
        case .busy where attempt < 6:
            // A first read during launch can time out while the window
            // appears. Don't wait for it on the first screenshot.
            let delay = [120,240,360,600,850][attempt-1]
            retry = Task { [weak self] in
                do {try await Task.sleep(for:.milliseconds(delay))} catch {return}
                guard let self, !Task.isCancelled, current == pid, isCurrent(pid) else {return}
                retry = nil
                _ = tryAttach(pid)
            }
        default: break
        }
        return false
    }

    func finish() {
        retry?.cancel()
        retry = nil
        attempt = 0
        current = nil
        let release = restore
        restore = nil
        release?()
    }
    isolated deinit { finish() }
}
