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
        var readback=WindowReadback()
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
    var menuRecipient: WindowWorkspaceAX.Handle? { observedMain?.recipient }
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

    private static func windows(for choice: Choice? = nil) throws -> [Policy.Window] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else {
            throw Failure.stale
        }
        return rows.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  row[kCGWindowIsOnscreen as String] as? Bool == true,
                  let number = row[kCGWindowNumber as String] as? CGWindowID,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  // Validation needs every competing window from the same process
                  // and every occurrence of the selected ID, even under a different PID.
                  choice == nil || choice?.id == number || choice?.pid == pid,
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
        #if DEBUG
        var validation="owner"
        defer {
            if let side=WindowWorkspaceAX.fixtureSide,!validation.isEmpty {
                print("Workspace fixture validation stopped",side,validation)
            }
        }
        #endif
        let app = try Self.application(choice.pid)
        guard (choice.bundle == nil || choice.bundle == app.bundleIdentifier),
              (choice.launched == nil || choice.launched == app.launchDate),
              owner.map({ !$0.isTerminated && $0.isEqual(app) }) ?? true else { throw Failure.stale }
        let inventory = try Self.windows(for: choice)
        #if DEBUG
        validation=inventory.contains(where:{$0.id==choice.id}) ? "geometry" : "window off display"
        #endif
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
        #if DEBUG
        validation=""
        #endif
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

    enum ReadPurpose {
        case observation, windowOnly, buttonLookup, newTabLookup, pressVerification

        var needsMenuRecipient: Bool { self == .observation || self == .buttonLookup || self == .newTabLookup }
        func needsPicture(appleChess: Bool) -> Bool {
            switch self {
            case .observation, .windowOnly: true
            case .buttonLookup: appleChess
            case .newTabLookup, .pressVerification: false
            }
        }
    }

    func snapshot(_ purpose:ReadPurpose = .observation) async throws -> Observation {
        let ax = try begin()
        defer {
            busy = false
            if observed == nil {gesture?.reset()}
        }
        // A literal edit first rereads the field set, before entering perform.
        // Only that preflight read may report movement. Later reads verify input.
        let fieldWindow = Self.movePreflight?.takeFieldWindow(observed)
        observed = nil
        observedMain = nil
        centers.removeAll(keepingCapacity:true)
        // WindowServer and AX can momentarily disagree during a transition.
        // A retry restarts both scans and the image. It never repeats input.
        var firstScan = true
        var startedScan = false
        return try await Self.stableRead(axTimeout: {
            guard startedScan else {return false}
            return await ax.snapshotReadTimedOut
        }) {
            startedScan = false
            // Reacquire geometry only for a fresh observation of the same
            // chosen ID and process. Actions still require observed bounds.
            let window = try self.validate()
            if let fieldWindow, fieldWindow.bounds.origin != window.bounds.origin {
                try Self.checkActionFrame(fieldWindow, current: window)
            }
            startedScan = true
            defer { firstScan = false }
            return try await self.readSnapshot(window,ax:ax,purpose:purpose,firstScan:firstScan)
        }
    }

    static func stableRead<T>(now:@MainActor ()->ContinuousClock.Instant = {.now},
                              wait:@MainActor (Duration) async throws ->Void = {try await Task.sleep(for:$0)},
                              axTimeout:@MainActor () async -> Bool = {false},
                              _ read:@MainActor () async throws -> T) async throws -> T {
        let start = now()
        let deadline=start.advanced(by:.milliseconds(650))
        let recoveryLimit=start.advanced(by:.milliseconds(3200))
        var recovering = false
        for attempt in 0...3 {
            try Task.checkCancellation()
            do {return try await read()}
            catch let error as Failure {
                let delay=Duration.milliseconds(attempt == 0 ? 42:98)
#if DEBUG
                if let side = WindowWorkspaceAX.fixtureSide {
                    let remaining = Int(now().duration(to: deadline) / Duration.milliseconds(1))
                    print("Workspace fixture read failure", side, error,
                          "attempt", attempt + 1, "retry-window-ms", remaining)
                }
#endif
                guard !recovering, error == .stale || error == .capture else {throw error}
                if attempt < 2, now().advanced(by:delay) < deadline {
                    try await wait(delay)
                    guard now() < deadline else {throw error}
                    continue
                }
                // Cold applications can consume the entire transition budget
                // within one blocking AX call. Give just that failure one new
                // pair of scans. This path never performs an input operation.
                guard error == .stale, now() < recoveryLimit, await axTimeout(),
                      now() < recoveryLimit else {throw error}
                try Task.checkCancellation()
                recovering = true
                await Task.yield()
            }
        }
        throw Failure.stale
    }

    private func readSnapshot(_ window:Policy.Window,ax:WindowWorkspaceAX,purpose:ReadPurpose,firstScan:Bool) async throws -> Observation {
        if purpose == .newTabLookup {
            // A browser menu has no page controls. Check the pinned AX tree
            // for protected content and dialogs without publishing page rows.
            guard choice.shortcutHost?.browser == true,!localMatch else {throw Failure.unsupported}
            ShortcutTrace.mark(.lease)
            try await ax.prepare(window,firstScan:firstScan,requireMain:true)
            _ = try validate(window)
            guard let main=try await Self.discoverMenu(for:purpose,validate:{
                _ = try self.validate(window)
            },read:{try await Self.probeMainWindow(window)}) else {throw Failure.stale}
            observed=window
            observedMain=main
            actions=0
            return Observation(image:Data(),text:"",size:window.bounds.size,
                               readback:WindowReadback(complete:true,windowBounds:window.bounds))
        }
        if localMatch {
            // Stockfish needs the square map, never pixels or OCR. Preserve
            // the two independent AX scans and revalidate the window between
            // them. These observations never reach a hosted planner.
            try await ax.prepare(window,firstScan:firstScan)
            _=try validate(window)
            let rows=try await ax.publish(window,chess:true)
            _=try validate(window)
            guard rows.squares.count==64,let owner else {throw Failure.stale}
            observed=window
            centers=rows.centers
            actions=0
            gesture?.observe(window,centers:centers,owner:owner)
            return Observation(image:Data(),text:rows.text,size:window.bounds.size,
                               squares:rows.squares,chessTurn:rows.turn,readback:rows.readback)
        }
        #if DEBUG
        var readStage="AX preparation"
        defer {
            if let side=WindowWorkspaceAX.fixtureSide,!readStage.isEmpty {
                print("Workspace fixture observation stopped",side,readStage)
            }
        }
        #endif
        async let traversal:Void = ax.prepare(window,firstScan:firstScan)
        let matches = try await Self.shareable().filter { $0.windowID == window.id }
        // Inspect the whole selected AX subtree for private panes both before
        // taking pixels and before returning them to the caller.
        try await traversal
        #if DEBUG
        readStage=matches.count==1 ? "source mismatch" : "shareable window absent"
        #endif
        _ = try validate(window)
        guard matches.count == 1, let source = matches.first, let owner else { throw Failure.stale }
        try Self.verify(source, window: window, app: owner)
        #if DEBUG
        readStage="snapshot + AX confirmation"
        #endif
        // The two AX scans bracket this optional main-window identity. Both
        // require a unique AXWindows match and the same pinned AX object.
        // A window-only read still requires the complete picture and both
        // privacy scans, but cannot offer or subsequently dispatch a menu.
        let main = try await Self.discoverMenu(for: purpose, validate: {
            _ = try self.validate(window)
        }, read: {
            try await Self.probeMainWindow(window)
        })
        let encode: PictureEncoder?
        if !purpose.needsPicture(appleChess: choice.appleChess) {
            encode=nil
        } else {
            let pixels = try await Self.capture(source,compact:compactPicture || localMatch)
            encode = { try await Self.jpeg(pixels) }
        }
        let (image,rows) = try await Self.finishRead(size:window.bounds.size,encode:encode,publish:{
            try await ax.publish(window,chess:owner.bundleIdentifier=="com.apple.Chess")
        },validate:{ _ = try self.validate(window) })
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
        #if DEBUG
        readStage=""
        #endif
        return Observation(image: image.data, text: text, size: image.size, squares: rows.squares,chessTurn:rows.turn,readback:rows.readback)
    }

    typealias EncodedPicture = (data: Data, size: CGSize)
    typealias PictureEncoder = @Sendable () async throws -> EncodedPicture

    // Only encoding may overlap the second scan. Both AX scans still bracket
    // the pixels, and the window must remain valid after both jobs finish.
    static func finishRead<Rows:Sendable>(size:CGSize,encode:PictureEncoder?,
                                          publish:@MainActor () async throws -> Rows,
                                          validate:() throws -> Void) async throws -> (EncodedPicture,Rows) {
        let image:EncodedPicture, rows:Rows
        if let encode {
            try validate()
            async let encoded = encode()
            rows = try await publish()
            image = try await encoded
        } else {
            image = (Data(),size)
            rows = try await publish()
        }
        try Task.checkCancellation()
        try validate()
        return (image,rows)
    }

    private static func capture(_ source: SCWindow,compact:Bool) async throws -> CGImage {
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
        return pixels
    }

    @concurrent nonisolated static func jpeg(_ pixels: CGImage) async throws -> EncodedPicture {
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

    // Only the agent's first control can request this receipt. A generic
    // stale error can also come from AX dispatch or a later verification.
    @MainActor final class MovePreflight {
        fileprivate let observed: WindowWorkspacePolicy.Window
        fileprivate(set) var movedTo: CGRect?
        private var checkingField: Bool

        init(target: Choice, bounds: CGRect, checkingField: Bool) {
            observed = .init(id: target.id, pid: target.pid, bounds: bounds)
            self.checkingField = checkingField
        }

        func takeFieldWindow(_ previous: WindowWorkspacePolicy.Window?) -> WindowWorkspacePolicy.Window? {
            guard checkingField else { return nil }
            checkingField = false
            return previous == observed ? previous : nil
        }
    }
    @TaskLocal static var movePreflight: MovePreflight?

    static func checkActionFrame(_ observed: WindowWorkspacePolicy.Window,
                                 current: WindowWorkspacePolicy.Window) throws {
        guard observed != current else { return }
        guard let check = movePreflight, check.observed == observed,
              current.id == observed.id, current.pid == observed.pid,
              current.bounds.origin != observed.bounds.origin else { throw Failure.stale }
        check.movedTo = current.bounds
        // Exit both the read retry loop and AX verification before dispatch.
        // WindowBatch records expired as a refusal and spends the old view.
        throw WindowPlanError.expired
    }

    private func validateAction(_ window: Policy.Window) throws {
        guard Self.movePreflight != nil else { _ = try validate(window); return }
        // validate() checks owner, uniqueness and background status. Never
        // substitute its new window frame into the old AX operation.
        try Self.checkActionFrame(window, current: validate())
    }

    private func perform(_ index: Int, _ operation: Policy.Operation) async throws {
        let ax = try begin()
        defer { busy = false }
        guard let window = observed else { throw Failure.stale }
        do {
            guard actions < 8 else { throw Failure.limit }
            try await Self.stableRead { try self.validateAction(window) }
            // Travel while the AX actor resolves the same numbered row.
            // On validation the tip must already be on the target. Pulse
            // only when the OS has accepted the operation.
            gesture?.approach(centers[index])
            try await ax.perform(index, operation, window: window) { [self] in
                try validateAction(window)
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
    // a control. Only a fresh discovery result transfers to the main actor.
    private struct MainWindow: Equatable {
        let recipient: WindowWorkspaceAX.Handle
        let bounds: CGRect
    }

    private enum MenuRead { case strict, discovery, confirmation }

    // A menu is optional. A changed or closed target is not. Revalidate after
    // every suspension, including an unsuccessful read, before taking pixels.
    static func discoverMenu<Recipient>(for purpose: ReadPurpose,
                                        validate: @MainActor () throws -> Void,
                                        read: @MainActor () async throws -> Recipient) async throws -> Recipient? {
        try Task.checkCancellation()
        guard purpose.needsMenuRecipient else {return nil}
        for attempt in 0...1 {
            let candidate: Recipient?
            do { candidate = try await read() }
            catch is CancellationError {throw CancellationError()}
            catch is WindowWorkspaceAX.MenuReadTimeout where attempt == 0 {
                try Task.checkCancellation()
                try validate()
                continue
            }
            catch { candidate = nil }
            try Task.checkCancellation()
            try validate()
            return candidate
        }
        return nil
    }

    // No shared AX handles or app objects enter the concurrent read. The
    // returned handle has a single owner. Dispatch remains synchronous.
    @concurrent private nonisolated static func probeMainWindow(_ window: Policy.Window) async throws -> sending MainWindow {
        try Task.checkCancellation()
        return try readMainWindow(window, mode: .discovery)
    }

    // Keep each AX query and its output storage in one synchronous call.
    private nonisolated static func menuAttributes(_ element: AXUIElement, _ keys: [String],
                                                  mode: MenuRead) throws -> [Any] {
        var raw: CFArray?
        guard AXUIElementSetMessagingTimeout(element, 0.08) == .success else { throw Failure.unsupported }
        let status = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw)
        if mode != .strict, status == .cannotComplete { throw WindowWorkspaceAX.MenuReadTimeout() }
        guard status == .success, let values = raw as? [Any], values.count == keys.count else {
            throw Failure.unsupported
        }
        return values
    }

    private func mainWindow(_ window: Policy.Window, confirming expected: MainWindow? = nil) throws -> MainWindow {
        guard ax != nil else { throw Failure.closed }
        let result = try Self.readMainWindow(window, mode: expected == nil ? .strict : .confirmation, confirming: expected)
        guard owner?.isActive == false else { throw Failure.foreground }
        return result
    }

    private nonisolated static func readMainWindow(_ window: Policy.Window, mode: MenuRead,
                                                   confirming expected: MainWindow? = nil) throws -> MainWindow {
        let app = AXUIElementCreateApplication(window.pid)
        let info = try menuAttributes(app, [kAXFrontmostAttribute,kAXMainWindowAttribute,kAXWindowsAttribute], mode: mode)
        guard info[0] as? Bool == false else { throw Failure.foreground }
        guard CFGetTypeID(info[1] as CFTypeRef) == AXUIElementGetTypeID(),
              let list = info[2] as? [Any], (1...64).contains(list.count) else { throw Failure.unsupported }
        let main = info[1] as! AXUIElement
        let recipient = WindowWorkspaceAX.Handle(main)
        if let expected, recipient != expected.recipient { throw Failure.stale }
        var pid: pid_t = 0
        guard AXUIElementGetPid(main, &pid) == .success, pid == window.pid,
              list.filter({ CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() &&
                  CFEqual($0 as CFTypeRef, main) }).count == 1 else { throw Failure.unsupported }
        // After seeing a recipient, a discovery timeout must never restart
        // against a different document. Drop just the optional menu instead.
        let remaining: MenuRead = mode == .discovery ? .strict : mode
        let fields = try menuAttributes(main, [kAXRoleAttribute,kAXSubroleAttribute,kAXModalAttribute,
                                     kAXMinimizedAttribute,kAXPositionAttribute,kAXSizeAttribute], mode: remaining)
        guard fields[0] as? String == kAXWindowRole, fields[1] as? String == kAXStandardWindowSubrole,
              fields[2] as? Bool == false, fields[3] as? Bool == false,
              CFGetTypeID(fields[4] as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(fields[5] as CFTypeRef) == AXValueGetTypeID() else { throw Failure.unsupported }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(fields[4] as! AXValue, .cgPoint, &point),
              AXValueGetValue(fields[5] as! AXValue, .cgSize, &size) else { throw Failure.unsupported }
        let bounds = CGRect(origin: point, size: size)
        guard Policy.matches(bounds, window.bounds) else { throw Failure.unsupported }
        // Reject an observed change even if the last query would time out.
        if let expected, bounds != expected.bounds { throw Failure.uncertain }
        // A document can become main while the window attributes are in
        // flight. Recheck both the recipient and foreground state together.
        let latest = try menuAttributes(app, [kAXFrontmostAttribute,kAXMainWindowAttribute], mode: remaining)
        guard latest[0] as? Bool == false else { throw Failure.foreground }
        guard CFGetTypeID(latest[1] as CFTypeRef) == AXUIElementGetTypeID(),
              CFEqual(latest[1] as CFTypeRef, main) else { throw Failure.stale }
        return MainWindow(recipient: recipient, bounds: bounds)
    }

    // The press has already returned. On an explicit AX timeout only,
    // discard partial results and repeat the full read once. Never carry
    // a partial recipient check across the suspension.
    static func confirmMenuRecipient<Identity: Equatable>(
        _ expected: Identity, validate: @MainActor () throws -> Void,
        wait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        read: @MainActor () throws -> Identity
    ) async throws {
        try validate()
        let current: Identity
        do { current = try read() }
        catch is WindowWorkspaceAX.MenuReadTimeout {
            try validate()
#if DEBUG
            if let side = WindowWorkspaceAX.fixtureSide { print("Workspace fixture AX menu verification retry", side) }
#endif
            try await wait(.milliseconds(42))
            try Task.checkCancellation()
            try validate()
            current = try read()
            try validate()
        }
        guard current == expected else { throw Failure.uncertain }
    }

    /// The caller supplies one vetted menu action. Never dispatch it through
    /// a keyboard shortcut or retry it after an uncertain result.
    @discardableResult
    func performMainWindowMenu(shortcut:NativeShortcut?=nil,
                               _ operation: (WindowWorkspaceAX.Handle) throws -> Void) async throws -> Bool {
        let ax = try begin()
        defer { busy = false }
        guard let window = observed else { throw Failure.stale }
        do {
            guard actions < 8 else { throw Failure.limit }
            guard let expected = observedMain else { throw Failure.unsupported }
            _ = try validate(window)
            // Revalidate the pinned AX window and its complete subtree without
            // publishing a new observation or changing any numbered controls.
            try await ax.prepare(window, requireMain: true)
            func checkRecipient() throws {
                _ = try validate(window)
                guard try mainWindow(window) == expected else {throw Failure.stale}
            }
            let tabs:BrowserTabState?
            if shortcut == .newTab {
                ShortcutTrace.mark(.tabBaseline)
                tabs=try await BrowserTabState.newTabBaseline(pid:window.pid,read:{
                    try await ax.browserTabs(pid:window.pid,for:.newTab)
                },check:checkRecipient)
            } else if let shortcut,BrowserTabState.relevant(shortcut) {
                _ = try validate(window)
                tabs=try await ax.browserTabs(pid:window.pid,for:shortcut)
                try checkRecipient()
            } else {
                tabs=nil
                try checkRecipient()
            }
            try Self.preflight()
            guard self.ax != nil else { throw Failure.closed }
            if shortcut == .newTab {ShortcutTrace.mark(.delivery)}
            try operation(expected.recipient)
            actions += 1
            guard self.ax != nil else { throw Failure.closed }
            do {
                if shortcut == .newTab {ShortcutTrace.mark(.readback)}
                try await Self.confirmMenuRecipient(expected, validate: { _ = try self.validate(window) }) {
                    try self.mainWindow(window, confirming: expected)
                }
                // A repaint cannot override a readable tab strip. Only retry
                // reads, with the same recipient before and after the wait.
                var verified=false
                if let shortcut,let tabs,tabs.canCheck(shortcut) {
                    guard try await tabs.verify(shortcut,background:true,read:{
                        try await ax.browserTabs(pid:$0,for:shortcut)
                    },check:{
                        _ = try self.validate(window)
                        guard try self.mainWindow(window)==expected else {throw Failure.uncertain}
                    }) else {
                        if shortcut == .newTab {ShortcutTrace.mark(.noTabChange)}
                        throw Failure.uncertain
                    }
                    if shortcut == .newTab {ShortcutTrace.mark(.tabChanged)}
                    verified=true
                }
                // Background menus have no visible AX position in the window.
                gesture?.park()
                return verified
            } catch {
#if DEBUG
                if let side = WindowWorkspaceAX.fixtureSide {
                    let reason = error is WindowWorkspaceAX.MenuReadTimeout ? "timeout" :
                        (error as? Failure).map { String(describing:$0) } ?? "interrupted"
                    print("Workspace fixture AX menu verification failed", side, reason)
                }
#endif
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
