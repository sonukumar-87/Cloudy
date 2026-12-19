import AppKit
import Carbon
import AssistantCapture
import AssistantControl
import AssistantCore
import AssistantScreenText

enum AgentFailure:LocalizedError,Equatable {
    case interrupted, stale, blocked, noImage, privateInput, cancelled, limit, invalid, inactive, permissions, review, paused
    var errorDescription:String? {
        switch self {
        case .interrupted: "Input changed or monitoring stopped. Cloudy released the controls."
        case .stale: "The active window or display changed. Cloudy paused."
        case .blocked: "Cloudy stopped before a protected action. Complete it yourself."
        case .noImage: "I couldn’t capture the display. Nothing was sent."
        case .privateInput: "Private input is active. Complete this step yourself."
        case .cancelled: "Task cancelled."
        case .limit: "Paused at the task limit. Check the result before continuing."
        case .invalid: "I couldn’t get valid commands. No further actions were taken."
        case .inactive: "Bring the app you want to use to the front and try again."
        case .permissions: "Check Screen Recording, Accessibility, Input Monitoring and pointer access in Permissions."
        case .review: "The next action needs your approval."
        case .paused: "Task paused."
        }
    }
}

/// Some creative editors draw controls inside a canvas that macOS only
/// exposes as a group. Use process identity, never the document title.
enum CreativeWorkspace:Equatable {
    case blender,illustrator,premiere,photoshop
    init?(_ bundle:String?) {
        switch bundle {
        case "org.blenderfoundation.blender":self = .blender
        case "com.adobe.illustrator":self = .illustrator
        case "com.adobe.PremierePro","com.adobe.PremierePro.27":self = .premiere
        case "com.adobe.Photoshop":self = .photoshop
        default:return nil
        }
    }
    static func imageLimit(bundle:String?,goal:String)->Int {
        guard Self(bundle) != nil,NativeShortcut.request(goal)==nil,
              LiveMenu.shortcutTitle(goal)==nil else {return 1024}
        return 1280
    }
    var guidance:String {
        let context:String
        switch self {
        case .blender:
            context="Blender: verify the editor under the pointer, mode, active object and pivot. In the default keymap F3 searches operators. For patterns prefer an editable Array or numeric transforms. Shift+D duplicates, Shift+R repeats the last operation. Verify count and spacing in the viewport or Outliner."
        case .illustrator:
            context="Illustrator: check the active artboard, layer locks and selection. V selects objects, A selects points. Use View for zoom. For guidance mark the tool on screen without editing the artwork."
        case .premiere:
            context="Premiere: distinguish the timeline, Project bin and Program Monitor. Verify the active sequence, targeted tracks, locks and playhead. Default Shift+3 focuses the timeline. Add Edit and Add Edit to All Tracks have different scopes. Recheck the cut and selection before further edits."
        case .photoshop:
            context="Photoshop: distinguish canvas, tools and Layers. Check the current document, selected layer, mask and locks before editing. Verify the result in the document and Layers."
        }
        return context+" Prefer live bindings. Never send canvas keys into a field or dialog."
    }
}

struct AgentFrame:Sendable {
    let space:PictureSpace
    let time:Double
    let image:Data
    let ax:WindowText
    let app:String
    var pointer:CGPoint
    var menuItems:[LiveMenu.Item] = []
    var menuComplete=true
    var offeredMenus:[LiveMenu.Item] = []
    var workArea:CGRect?
    var windowScreens:WindowScreens?
    var bundleID:String?
    var recent:[ScreenMoment]=[]
    var motionEnabled=false
    var motionNote:String {
        guard !recent.isEmpty else {
            return motionEnabled ? "Current image only. If movement matters, try sleep 250 then inspect once. If still no history, say movement couldn't be verified." : ""
        }
        let times=recent.map { String(Int((($0.stamp-time)*1000).rounded()))+" ms" }.joined(separator:", ")
        return "Earlier views at "+times+". Last image is the current view at 0 ms. Act only on current coordinates. Never treat old controls as still present."
    }
    var layoutDescription:String {
        guard let window=ax.lease.bounds,let area=workArea,!area.isEmpty,!window.isEmpty else {return ""}
        func box(_ r:CGRect)->String {
            [r.minX,r.minY,r.width,r.height].map{String(format:"%.0f",$0)}.joined(separator:",")
        }
        let matches=WindowPlacement.layouts.filter { placement in
            guard let goal=WindowPlacement.target(placement,in:area,current:window) else {return false}
            return WindowPlacement.matches(window,target:goal)
        }.map(\.rawValue)
        return "Window \(box(window)) in work area \(box(area)) (global x,y,w,h in points, not image pixels). Placement \(matches.isEmpty ? "custom" : matches.joined(separator:","))."
    }
    var text:String {
        // Labels are quoted by render(). Roles and states are bare fields.
        // A malformed field must never manufacture an extra numbered row.
        guard ax.nodes.allSatisfy({!$0.role.contains(where:\.isNewline) && !$0.state.contains(where:\.isNewline)})
        else {return ""}
        return LogRedactor.clean(ax.render(bounds:space.bounds,pixels:space.size,limit:3200,compact:true))
    }
    static func activeDisplay(_ displays:[CGRect], window:CGRect?, mouse:CGPoint, keeping prior:Int? = nil) -> Int? {
        guard let window else {return displays.firstIndex(where:{$0.contains(mouse)})}
        let overlaps = displays.map{ d -> CGFloat in
            let visible = d.intersection(window)
            return visible.isEmpty ? 0 : visible.width*visible.height
        }
        guard let area = overlaps.max(),area > 0 else {return nil}
        // Moving the pointer alone must not switch screens while tied.
        if let prior,overlaps.indices.contains(prior),overlaps[prior]==area {return prior}
        if let index = displays.indices.first(where:{overlaps[$0] == area && displays[$0].contains(mouse)}) { return index }
        return overlaps.firstIndex(of:area)
    }
}

@MainActor final class AgentCapture {
    let settings:SettingsStore
    var menuGoal=""
    let windowAccessibility = WindowAccessibilitySession()
    private var lastDisplay:CGDirectDisplayID?
    private var pending:Task<AgentFrame,Error>?
    private var lastTick:ContinuousClock.Instant?
    init(_ settings:SettingsStore) { self.settings = settings }

    static func displayID(_ screen:NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    static func captureDisplay(_ displays:[(id:CGDirectDisplayID,bounds:CGRect)],lease:FocusLease,
                               mouse:CGPoint,previous:CGDirectDisplayID?,locked:Bool) throws -> Int {
        // AX can still report a removed screen's window during rearrangement.
        // Only a genuinely windowless target may follow the pointer.
        guard lease.window == 0 || lease.bounds != nil else {throw AgentFailure.stale}
        let prior = previous.flatMap { id in displays.firstIndex{$0.id == id} }
        guard let index = AgentFrame.activeDisplay(displays.map{$0.bounds},window:lease.bounds,
                                                   mouse:mouse,keeping:prior) else {
            throw lease.bounds == nil ? AgentFailure.noImage : AgentFailure.stale
        }
        if locked,let previous,previous != displays[index].id {throw AgentFailure.stale}
        return index
    }
    static func screen(_ space:PictureSpace) throws -> NSScreen {
        guard let found = NSScreen.screens.first(where:{displayID($0) == space.displayID}),
              CGDisplayBounds(space.displayID) == space.bounds else { throw AgentFailure.stale }
        return found
    }
    // Keep other screens out of normal observations. For a transfer only,
    // retain display geometry, never the contents of another screen.
    static func placementScreens(for goal:String,locked:Bool) -> WindowScreens? {
        guard let words=NativeShortcut.words(goal),
              AgentEvidence.explicitPlacement(words)?.changesDisplay==true else {return nil}
        return WindowScreens.current(locked:locked)
    }

    private func validateScreens(_ frame:AgentFrame) throws {
        if let screens=frame.windowScreens,
           screens != WindowScreens.current(locked:settings.enabled("oneDisplay")) {throw AgentFailure.stale}
    }
    static func foreground() throws -> NSRunningApplication {
        guard !IsSecureEventInputEnabled() else { throw AgentFailure.privateInput }
        return try checkedTarget(DesktopFocus.target())
    }
    private static func checkedTarget(_ target:NSRunningApplication?) throws -> NSRunningApplication {
        guard !IsSecureEventInputEnabled() else {throw AgentFailure.privateInput}
        guard let app = target,!app.isTerminated,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw AgentFailure.inactive }
        guard InstantCommand.allowed(app.bundleIdentifier ?? ""),!["com.apple.loginwindow","com.apple.SecurityAgent","com.apple.Passwords",
                "com.apple.keychainaccess","com.agilebits.onepassword7","com.1password.1password"]
            .contains(app.bundleIdentifier ?? "") else { throw AgentFailure.privateInput }
        return app
    }
    @concurrent private nonisolated static func readLease(_ pid:pid_t) async throws -> FocusLease {
        try Task.checkCancellation()
        let lease = try WindowReader.lease(pid:pid)
        try Task.checkCancellation()
        return lease
    }
    /// The menu-only path never arms DesktopInput. Retain its permission
    /// requirements and use the same protected-focus and keyboard-owner checks.
    static func shortcutOwner() async throws -> (app:String,lease:FocusLease) {
        try Task.checkCancellation()
        func permitted() -> Bool {
            CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() &&
                CGPreflightListenEventAccess() && CGPreflightPostEventAccess()
        }
        guard permitted() else {throw AgentFailure.permissions}
        let app=try checkedTarget(await DesktopFocus.observationTarget())
        guard app.isActive else {throw AgentFailure.stale}
        let lease=try await readLease(app.processIdentifier)
        let current=try checkedTarget(await DesktopFocus.observationTarget())
        guard permitted() else {throw AgentFailure.permissions}
        guard app.isActive,!app.isTerminated,current.processIdentifier==lease.pid else {
            throw AgentFailure.stale
        }
        return (app.localizedName ?? "Active application",lease)
    }
    func validateObservation(_ frame:AgentFrame) async throws {
        let pid = frame.ax.lease.pid
        let current = try await Self.readLease(pid)
        let active = try Self.checkedTarget(await DesktopFocus.observationTarget())
        guard CGPreflightScreenCaptureAccess(),AXIsProcessTrusted() else {throw AgentFailure.permissions}
        guard active.processIdentifier == pid, current == frame.ax.lease,CGDisplayIsActive(frame.space.displayID) != 0,
              CGDisplayBounds(frame.space.displayID) == frame.space.bounds else {throw AgentFailure.stale}
        try validateScreens(frame)
    }

    static func validateWindow(_ expected:FocusLease,current:FocusLease,focus:Bool) throws {
        guard current.sameWindow(as:expected), !focus || current.focus == expected.focus
        else { throw AgentFailure.stale }
    }
    func validate(_ frame:AgentFrame,focus:Bool = true) throws {
        try Task.checkCancellation()
        let active = try Self.foreground()
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw AgentFailure.permissions }
        guard active.processIdentifier == frame.ax.lease.pid,
              CGDisplayIsActive(frame.space.displayID) != 0, CGDisplayBounds(frame.space.displayID) == frame.space.bounds else { throw AgentFailure.stale }
        let current = try WindowReader.lease(pid:active.processIdentifier)
        try Self.validateWindow(frame.ax.lease,current:current,focus:focus)
        try validateScreens(frame)
    }
    func prepare(after delay:Duration = .zero) {
        cancelPreparation()
        pending = Self.schedule(after:delay) { [weak self] in
            guard let self else {throw CancellationError()}
            return try await sample()
        }
    }
    static func schedule(after delay:Duration,
                         now:@escaping @MainActor () -> ContinuousClock.Instant = { .now },
                         sleepUntil:@escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
                             try await Task.sleep(until:$0,clock:.continuous)
                         },
                         sample:@escaping @MainActor () async throws -> AgentFrame) -> Task<AgentFrame,Error> {
        // The display can settle while this task is queued on the main actor.
        let deadline = now().advanced(by:delay)
        return Task {
            try Task.checkCancellation()
            if now() < deadline { try await sleepUntil(deadline) }
            try Task.checkCancellation()
            return try await sample()
        }
    }
    func cancelPreparation() {
        pending?.cancel()
        pending = nil
    }

    /// A speculative sample is private until consumption. Do the final AX,
    /// keyboard owner, permissions and display check there, once, including
    /// when the caller was already waiting for the capture to finish.
    static func consume(_ pending:Task<AgentFrame,Error>?, now:()->Double,
                        sample:() async throws -> AgentFrame,
                        validate:(AgentFrame) async throws -> Void) async throws -> AgentFrame {
        if let pending {
            do {
                let early = try await withTaskCancellationHandler {
                    try await pending.value
                } onCancel: { pending.cancel() }
                try Task.checkCancellation()
                func fresh() -> Bool { (0..<0.22).contains(now()-early.time) }
                if fresh() {
                    try await validate(early)
                    try Task.checkCancellation()
                    if fresh() {return early}
                }
            } catch WindowReader.Failure.stale, AgentFailure.stale, AgentFailure.inactive {
                // Only a stale target may be sampled again. In particular a
                // protected focus, cancellation or lost permission stops here.
            }
        }
        try Task.checkCancellation()
        let value = try await sample()
        try await validate(value)
        try Task.checkCancellation()
        return value
    }
    func next() async throws -> AgentFrame {
        let prepared = pending
        // Once claimed, the observing task owns cancellation. A revision
        // may discard speculative work without cancelling the active read.
        pending = nil
        return try await Self.consume(prepared,now:{ProcessInfo.processInfo.systemUptime},
                                      sample:sample,validate:validateObservation)
    }

    private func sample() async throws -> AgentFrame {
        try Task.checkCancellation()
        let fps = settings.value("fpsMode") == "Fixed" ? Int(settings.value("fps")) ?? 10 : 60
        if let lastTick {
            let deadline = lastTick.advanced(by:.milliseconds(1000/max(1,min(60,fps))))
            if ContinuousClock.Instant.now < deadline { try await Task.sleep(until:deadline,clock:.continuous) }
            try Task.checkCancellation()
        }
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { throw AgentFailure.permissions }
        let application = try Self.checkedTarget(await DesktopFocus.observationTarget())
        let pid = application.processIdentifier
        try Task.checkCancellation()
        windowAccessibility.select(pid)
        let start = try await Self.readLease(pid)
        try Task.checkCancellation()
        let screens = NSScreen.screens.compactMap { screen -> (screen:NSScreen,id:CGDirectDisplayID,bounds:CGRect)? in
            guard let id = Self.displayID(screen),CGDisplayIsActive(id) != 0 else { return nil }
            return (screen,id,CGDisplayBounds(id))
        }
        let mouse = CGEvent(source:nil)?.location ?? .zero
        let index = try Self.captureDisplay(screens.map{($0.id,$0.bounds)},lease:start,mouse:mouse,
                                            previous:lastDisplay,locked:settings.enabled("oneDisplay"))
        let (screen,id,bounds) = screens[index]
        lastTick = .now
        async let text = WindowReader.snapshot(pid:pid)
        let query=menuGoal
        let windowScreens=Self.placementScreens(for:query,locked:settings.enabled("oneDisplay"))
        async let commands = LiveMenu.scan(pid:pid,goal:query)
        let limit=CreativeWorkspace.imageLimit(bundle:application.bundleIdentifier,goal:query)
        let shot = try await ScreenAttachment.frame(on:screen,longest:limit,
                         quality:0.64,cursor:false)
        let snapshot = try await text
        guard snapshot.lease == start,shot.id == id,shot.bounds == bounds else { throw AgentFailure.stale }
        let space = PictureSpace(displayID:shot.id,bounds:shot.bounds,size:shot.size)
        let position = space.picture(mouse)
        let pointer = space.contains(position) ? position : CGPoint(x:space.size.width/2,y:space.size.height/2)
        let area=WindowPlacement.visibleArea(display:space.bounds,screen:screen.frame,visible:screen.visibleFrame)
        let inventory = await commands
        try Task.checkCancellation()
        // The display lock needs only the ID. Don't retain a second copy
        // of a prior observation's AX text, menus or JPEG on the capture.
        lastDisplay = shot.id
        return AgentFrame(space:space,time:shot.time,image:shot.jpeg,ax:snapshot,
                       app:application.localizedName ?? "Active application",pointer:pointer,
                       menuItems:inventory.items,menuComplete:inventory.complete,workArea:area,
                       windowScreens:windowScreens,bundleID:application.bundleIdentifier)
    }
}
