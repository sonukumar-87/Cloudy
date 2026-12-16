import AppKit
import ApplicationServices
import Carbon
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// A background session is bound to one chosen window. There is no fallback
/// to a display, the active application, a point, or synthetic input.
@MainActor final class WindowWorkspace {
    struct Choice: Identifiable, Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        let name: String
        fileprivate let bundle: String?
        var appleChess:Bool {bundle=="com.apple.Chess"}
        var shortcutHost:NativeShortcut.Host? {bundle.flatMap(NativeShortcut.Host.init(rawValue:))}
        fileprivate let launched: Date?

        init(id: CGWindowID, pid: pid_t, name: String, bundle: String? = nil, launched: Date? = nil) {
            self.id = id
            self.pid = pid
            self.name = name
            self.bundle = bundle
            self.launched = launched
        }
    }

    struct Observation: Sendable {
        let image: Data
        let text: String
        let size: CGSize
        var squares: [Int: String] = [:]
        var chessTurn:ChessTurn?
    }

    enum Failure: LocalizedError, Equatable, Sendable {
        case permissions, foreground, blocked, stale, unsupported, capture, limit, closed, busy, uncertain

        var errorDescription: String? {
            switch self {
            case .permissions: "Cloudy needs Accessibility and Screen Recording access."
            case .foreground: "The target took focus. Switch to another app, then restart this task or refresh the MCP view."
            case .blocked: "Cloudy can’t use this protected window, control or text."
            case .stale: "The window or control changed, is ambiguous or has a dialog. Check the window again."
            case .unsupported: "That control doesn’t support this background operation."
            case .capture: "Cloudy couldn’t capture the selected window."
            case .limit: "Take a new snapshot before performing more actions."
            case .closed: "This window session is closed."
            case .busy: "Another window operation is in progress."
            case .uncertain: "The app didn’t confirm the action. Check the result before trying again."
            }
        }
    }

    private typealias Policy = WindowWorkspacePolicy
    private let choice: Choice
    private let gesture: WindowGesture?
    private var localMatch=false
    var compactPicture=false
    func startLocalMatch() {
        guard choice.appleChess,owner==nil,!busy,ax != nil else {return}
        localMatch=true
        gesture?.allowWatchingMatch=true
        ax=WindowWorkspaceAX(localMatch:true)
    }
    private var centers: [Int:CGPoint] = [:]
#if DEBUG
    // Read-only, only from the signed --board-self-test process. Compare
    // the click-through artwork to Chess's own hit test, never the mouse.
    func boardAlignment(_ squares:[Int:String]) -> (hits:Int,probes:Int) {
        guard choice.appleChess,squares.count==64,let observed else {return (0,0)}
        let app=AXUIElementCreateApplication(choice.pid)
        AXUIElementSetMessagingTimeout(app,0.04)
        var hits=0,probes=0
        for (index,label) in squares {
            guard let center=centers[index],observed.bounds.contains(center) else {continue}
            var item:AXUIElement?
            guard AXUIElementCopyElementAtPosition(app,Float(center.x),Float(center.y),&item) == .success,let item else {continue}
            var value:CFTypeRef?
            guard AXUIElementCopyAttributeValue(item,kAXTitleAttribute as CFString,&value) == .success,
                  let title=value as? String,squares.values.contains(title) else {continue}
            probes+=1
            if title==label {hits+=1}
        }
        return (hits,probes)
    }
#endif
    private var owner: NSRunningApplication?
    private var ax: WindowWorkspaceAX?
    private var observed: Policy.Window?
    private var observedMain: MainWindow?
    var hasMainMenu:Bool {observedMain != nil}
    private var actions = 0
    private var busy = false

    init(_ choice: Choice, gesture: WindowGesture? = nil) {
        self.choice = choice
        self.gesture = gesture
        ax = WindowWorkspaceAX()
    }

    func close() {
        ax?.close()
        ax = nil
        gesture?.close()
        centers.removeAll()
        observed = nil
        observedMain = nil
        owner = nil
    }

    private static func preflight() throws {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { throw Failure.permissions }
        guard !IsSecureEventInputEnabled() else { throw Failure.blocked }
    }

    private static func windows() throws -> [Policy.Window] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else {
            throw Failure.stale
        }
        return rows.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  row[kCGWindowIsOnscreen as String] as? Bool == true,
                  let number = row[kCGWindowNumber as String] as? CGWindowID,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let box = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: box), Policy.valid(bounds) else { return nil }
            return Policy.Window(id: number, pid: pid, bounds: bounds)
        }
    }

    // Simultaneous agents can share the same in-flight inventory request.
    // Never retain it for the next observation. Each agent still verifies
    // its own process, window and geometry and takes a separate screenshot.
    @MainActor private final class Inventory {
        let windows:[SCWindow]
        init(windows:[SCWindow]) {self.windows=windows}
    }
    private static var inventoryRead: Task<Inventory,Error>?
    private static func shareable() async throws -> [SCWindow] {
        try preflight()
        if inventoryRead == nil {
            inventoryRead=Task { @MainActor in
                defer {inventoryRead=nil}
                let content=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                return Inventory(windows:content.windows)
            }
        }
        guard let read=inventoryRead else {throw Failure.capture}
        let result=await read.result
        try preflight()
        guard case .success(let frame)=result else {throw Failure.capture}
        return frame.windows
    }

    private static func application(_ pid: pid_t) throws -> NSRunningApplication {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { throw Failure.blocked }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated, !app.isHidden
        else { throw Failure.stale }
        guard let bundle = app.bundleIdentifier, bundle != Bundle.main.bundleIdentifier,
              Policy.allowed(bundle: bundle, name: app.localizedName ?? "") else { throw Failure.blocked }
        return app
    }

    private static func verify(_ sc: SCWindow, window: Policy.Window, app: NSRunningApplication) throws {
        guard let source = sc.owningApplication else { throw Failure.stale }
        try window.verifySource(id: sc.windowID, pid: source.processID, bundle: source.bundleIdentifier,
                                expectedBundle: app.bundleIdentifier, layer: sc.windowLayer,
                                onScreen: sc.isOnScreen, frame: sc.frame)
        guard Policy.allowed(bundle: source.bundleIdentifier, name: source.applicationName),
              !Policy.privateText(sc.title ?? "") else { throw Failure.blocked }
    }

    static func choices() async throws -> [Choice] {
        let content = try await shareable()
        let inventory = try windows()
        let byID = Dictionary(grouping: content, by: \.windowID)
        var result: [Choice] = []
        for window in inventory {
            try Task.checkCancellation()
            guard let matches = byID[window.id], matches.count == 1, let sc = matches.first,
                  let app = try? application(window.pid),
                  (try? window.verify(among: inventory)) != nil,
                  (try? verify(sc, window: window, app: app)) != nil else { continue }
            let name = app.localizedName ?? app.bundleIdentifier ?? ""
            let title = (sc.title ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let label = title.isEmpty || title == name ? name : name + " · " + title.prefix(120)
            result.append(Choice(id: window.id, pid: window.pid, name: label,
                                 bundle: app.bundleIdentifier, launched: app.launchDate))
        }
        return result
    }

    private func begin() throws -> WindowWorkspaceAX {
        guard let ax else { throw Failure.closed }
        guard !busy else { throw Failure.busy }
        busy = true
        return ax
    }

    /// Run again after every suspension that precedes capture or dispatch.
    private func validate(_ expected: Policy.Window? = nil) throws -> Policy.Window {
        guard ax != nil else { throw Failure.closed }
        try Self.preflight()
        let app = try Self.application(choice.pid)
        guard (choice.bundle == nil || choice.bundle == app.bundleIdentifier),
              (choice.launched == nil || choice.launched == app.launchDate),
              owner.map({ !$0.isTerminated && $0.isEqual(app) }) ?? true else { throw Failure.stale }
        let inventory = try Self.windows()
        guard let window = inventory.first(where: { $0.id == choice.id }), window.pid == choice.pid,
              expected == nil || expected == window else { throw Failure.stale }
        try window.verify(among: inventory)
        let front = NSWorkspace.shared.frontmostApplication
        if localMatch {
            guard choice.appleChess, app.bundleIdentifier=="com.apple.Chess",
                  app.bundleURL?.standardizedFileURL.path=="/System/Applications/Chess.app" else {throw Failure.blocked}
        } else {
            try Policy.background(pid: choice.pid, bundle: app.bundleIdentifier ?? "", active: app.isActive,
                                  frontPID: front?.processIdentifier, frontBundle: front?.bundleIdentifier)
        }
        owner = app
        return window
    }

    func computerThinking() async throws -> Bool {
        guard choice.appleChess, let window=observed else {return false}
        let ax=try begin()
        defer {busy=false}
        _=try validate(window)
        let turn=try await ax.chessTurn(window)
        _=try validate(window)
        return turn?.waiting == true
    }

    func snapshot(nativeLookup:Bool=false) async throws -> Observation {
        let ax = try begin()
        defer {
            busy = false
            if observed == nil {gesture?.reset()}
        }
        observed = nil
        observedMain = nil
        centers.removeAll(keepingCapacity:true)
        // WindowServer and AX can momentarily disagree during a transition.
        // A retry restarts both scans and the image. It never repeats input.
        return try await Self.stableRead {
            // Reacquire geometry only for a fresh observation of the same
            // chosen ID and process. Actions still require observed bounds.
            let window = try self.validate()
            return try await self.readSnapshot(window,ax:ax,nativeLookup:nativeLookup)
        }
    }

    static func stableRead<T>(now:@MainActor ()->ContinuousClock.Instant = {.now},
                              wait:@MainActor (Duration) async throws ->Void = {try await Task.sleep(for:$0)},
                              _ read:@MainActor () async throws -> T) async throws -> T {
        let deadline=now().advanced(by:.milliseconds(650))
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {return try await read()}
            catch let error as Failure {
                let delay=Duration.milliseconds(attempt == 0 ? 42:98)
                guard (error == .stale || error == .capture),attempt<2,
                      now().advanced(by:delay) < deadline else {throw error}
                try await wait(delay)
                guard now()<deadline else {throw error}
            }
        }
        throw Failure.stale
    }

    private func readSnapshot(_ window:Policy.Window,ax:WindowWorkspaceAX,nativeLookup:Bool) async throws -> Observation {
        if localMatch {
            // Stockfish needs the square map, never pixels or OCR. Preserve
            // the two independent AX scans and revalidate the window between
            // them. These observations never reach a hosted planner.
            try await ax.prepare(window)
            _=try validate(window)
            let rows=try await ax.publish(window,chess:true)
            _=try validate(window)
            guard rows.squares.count==64,let owner else {throw Failure.stale}
            observed=window
            centers=rows.centers
            actions=0
            gesture?.observe(window,centers:centers,owner:owner)
            return Observation(image:Data(),text:rows.text,size:window.bounds.size,
                               squares:rows.squares,chessTurn:rows.turn)
        }
        async let traversal:Void = ax.prepare(window)
        let matches = try await Self.shareable().filter { $0.windowID == window.id }
        // Inspect the whole selected AX subtree for private panes both before
        // taking pixels and before returning them to the caller.
        try await traversal
        _ = try validate(window)
        guard matches.count == 1, let source = matches.first, let owner else { throw Failure.stale }
        try Self.verify(source, window: window, app: owner)
        // The two AX scans bracket this optional main-window identity. Both
        // require a unique AXWindows match and the same pinned AX object.
        let main = localMatch ? nil : try? mainWindow(window)
        let image:(data:Data,size:CGSize)
        if nativeLookup && compactPicture && !choice.appleChess {
            // A native lookup can use AX alone. A miss or post-action
            // verification always takes a fresh picture.
            image=(Data(),window.bounds.size)
        } else {
            image = try await Self.capture(source,compact:compactPicture || localMatch)
            _ = try validate(window)
        }
        let rows = try await ax.publish(window,chess:owner.bundleIdentifier=="com.apple.Chess")
        _ = try validate(window)
        var text = rows.text
        if !image.data.isEmpty && WindowScreenText.sparse(text) {
            text = try await WindowScreenText.enrich(text,image:image.data,size:image.size)
            _ = try validate(window)
        }
        observed = window
        observedMain = main
        centers = rows.centers
        gesture?.observe(window,centers:centers,owner:owner)
        actions = 0
        return Observation(image: image.data, text: text, size: image.size, squares: rows.squares,chessTurn:rows.turn)
    }

    private static func capture(_ source: SCWindow,compact:Bool) async throws -> (data: Data, size: CGSize) {
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let config = SCStreamConfiguration()
        let size = source.frame.size
        // Local models use AX rows. Avoid upsampling small windows.
        let scale = min(compact ? 1:2, (compact ? 1024:1536) / max(size.width, size.height))
        config.width = max(1, Int((size.width * scale).rounded()))
        config.height = max(1, Int((size.height * scale).rounded()))
        config.showsCursor = false
        config.includeChildWindows = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.preservesAspectRatio = true
        config.scalesToFit = true
        config.capturesAudio = false
        config.captureMicrophone = false
        let pixels: CGImage
        do {
            pixels = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            try preflight()
            throw Failure.capture
        }
        try preflight()
        return try await jpeg(pixels)
    }

    @concurrent nonisolated static func jpeg(_ pixels: CGImage) async throws -> (data: Data, size: CGSize) {
        try Task.checkCancellation()
        let buffer = NSMutableData()
        guard pixels.width > 0, pixels.height > 0, max(pixels.width, pixels.height) <= 1536,
              let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString,
                                                                1, nil) else { throw Failure.capture }
        CGImageDestinationAddImage(destination, pixels,
                                   [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
        guard CGImageDestinationFinalize(destination), buffer.length > 0, buffer.length <= 4_194_304
        else { throw Failure.capture }
        return (buffer as Data, CGSize(width: pixels.width, height: pixels.height))
    }

    func press(_ index: Int) async throws { try await perform(index, .press) }

    func set(_ index: Int, value: String) async throws { try await perform(index, .set(value)) }

    func scroll(_ index: Int, down: Bool) async throws { try await perform(index, .scroll(down: down)) }

    private func perform(_ index: Int, _ operation: Policy.Operation) async throws {
        let ax = try begin()
        defer { busy = false }
        guard let window = observed else { throw Failure.stale }
        do {
            guard actions < 8 else { throw Failure.limit }
            _ = try await Self.stableRead {try self.validate(window)}
            // Travel while the AX actor resolves the same numbered row.
            // On validation the tip must already be on the target. Pulse
            // only when the OS has accepted the operation.
            gesture?.approach(centers[index])
            try await ax.perform(index, operation, window: window) { [self] in
                _ = try validate(window)
                gesture?.land()
            }
            actions += 1
            if self.ax != nil, !Task.isCancelled {gesture?.acknowledge()}
        } catch {
            // A failed or timed-out dispatch never triggers a retry or fallback.
            gesture?.reset()
            observed = nil
            observedMain = nil
            throw error
        }
    }

    // App menus can act on a different document from the window that owns
    // a control. Keep this additional identity entirely on the main actor.
    private struct MainWindow: Equatable {
        let element: AXUIElement
        let bounds: CGRect

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.bounds == rhs.bounds && CFEqual(lhs.element, rhs.element)
        }
    }

    private func mainWindow(_ window: Policy.Window) throws -> MainWindow {
        guard ax != nil else { throw Failure.closed }
        func read(_ element: AXUIElement, _ keys: [String]) throws -> [Any] {
            var raw: CFArray?
            guard AXUIElementSetMessagingTimeout(element, 0.08) == .success,
                  AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
                  let result = raw as? [Any], result.count == keys.count else { throw Failure.unsupported }
            return result
        }
        let app = AXUIElementCreateApplication(window.pid)
        let info = try read(app, [kAXFrontmostAttribute,kAXMainWindowAttribute,kAXWindowsAttribute])
        guard info[0] as? Bool == false else { throw Failure.foreground }
        guard CFGetTypeID(info[1] as CFTypeRef) == AXUIElementGetTypeID(),
              let list = info[2] as? [Any], (1...64).contains(list.count) else { throw Failure.unsupported }
        let main = info[1] as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(main, &pid) == .success, pid == window.pid,
              list.filter({ CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() &&
                  CFEqual($0 as CFTypeRef, main) }).count == 1 else { throw Failure.unsupported }
        let fields = try read(main, [kAXRoleAttribute,kAXSubroleAttribute,kAXModalAttribute,
                                     kAXMinimizedAttribute,kAXPositionAttribute,kAXSizeAttribute])
        guard fields[0] as? String == kAXWindowRole, fields[1] as? String == kAXStandardWindowSubrole,
              fields[2] as? Bool == false, fields[3] as? Bool == false,
              CFGetTypeID(fields[4] as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(fields[5] as CFTypeRef) == AXValueGetTypeID() else { throw Failure.unsupported }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(fields[4] as! AXValue, .cgPoint, &point),
              AXValueGetValue(fields[5] as! AXValue, .cgSize, &size) else { throw Failure.unsupported }
        let bounds = CGRect(origin: point, size: size)
        guard Policy.matches(bounds, window.bounds) else { throw Failure.unsupported }
        // A document can become main while the window attributes are in
        // flight. Recheck both the recipient and foreground state together.
        let latest = try read(app, [kAXFrontmostAttribute,kAXMainWindowAttribute])
        guard latest[0] as? Bool == false, owner?.isActive == false else { throw Failure.foreground }
        guard CFGetTypeID(latest[1] as CFTypeRef) == AXUIElementGetTypeID(),
              CFEqual(latest[1] as CFTypeRef, main) else { throw Failure.stale }
        return MainWindow(element: main, bounds: bounds)
    }

    /// The caller supplies one vetted menu action. Never dispatch it through
    /// a keyboard shortcut or retry it after an uncertain result.
    func performMainWindowMenu(_ operation: () throws -> Void) async throws {
        let ax = try begin()
        defer { busy = false }
        guard let window = observed else { throw Failure.stale }
        do {
            guard actions < 8 else { throw Failure.limit }
            guard let expected = observedMain else { throw Failure.unsupported }
            _ = try validate(window)
            // Revalidate the pinned AX window and its complete subtree without
            // publishing a new observation or changing any numbered controls.
            try await ax.prepare(window)
            _ = try validate(window)
            guard try mainWindow(window) == expected else { throw Failure.stale }
            try Self.preflight()
            guard self.ax != nil else { throw Failure.closed }
            try operation()
            actions += 1
            guard self.ax != nil else { throw Failure.closed }
            do {
                _ = try validate(window)
                guard try mainWindow(window) == expected else { throw Failure.uncertain }
                // Background menus have no visible AX position in the window.
                gesture?.park()
            } catch {
                // The action has already been delivered. A changed recipient
                // at this point cannot be reported as safe to retry.
                throw Failure.uncertain
            }
        } catch {
            gesture?.reset()
            observed = nil
            observedMain = nil
            throw error
        }
    }
}
