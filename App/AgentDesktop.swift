import AppKit
import AssistantControl
import AssistantCore
import AssistantScreenText

enum AgentPolicy {
    enum Decision:Equatable {case ordinary, review, blocked}
    static func targetsPointer(_ command:DesktopCommand)->Bool {
        switch command.kind {
        case .click,.confirm,.move,.drag:return true
        case .hold:return command.options["key"] == nil && ["left","right","middle"].contains(command.name)
        default:return false
        }
    }
    static let sensitive:Set<String> = ["send","pay","buy","purchase","delete","submit","order"]
    static func target(_ command:DesktopCommand,frame:AgentFrame,pointer:CGPoint) -> WindowText.Node? {
        if let raw = command.options["element"],let n = Int(raw),frame.ax.nodes.indices.contains(n-1) {
            return command.options["operation"] == "press" ? frame.ax.nodes[n-1] : nil
        }
        if command.kind == .press && ["return","enter"].contains(command.name) {
            let focused = frame.ax.nodes.first { $0.state.contains("focused") && ($0.role == "AXButton" || $0.state.contains("AXPress")) }
            return focused ?? frame.ax.nodes.first { $0.state.contains("defaultAction") }
        }
        guard command.kind == .click || command.kind == .confirm || command.kind == .hold && command.name == "left" && command.options["key"] == nil else {return nil}
        let p = frame.space.global(command.points.first ?? pointer)
        let candidates = frame.ax.nodes.filter { node in
            node.bounds?.contains(p) == true && !node.state.contains("disabled") &&
            (["AXButton","AXLink","AXMenuItem","AXStaticText","AXRadioButton"].contains(node.role) || node.state.contains("AXPress"))
        }
        return candidates.min { left,right in
            guard let a = left.bounds,let b = right.bounds else {return false}
            let aPress = left.state.contains("AXPress") || left.role == "AXButton"
            let bPress = right.state.contains("AXPress") || right.role == "AXButton"
            if aPress != bPress {return aPress}
            return a.width*a.height < b.width*b.height
        }
    }
    static func risk(_ command:DesktopCommand,frame:AgentFrame,pointer:CGPoint) -> String? {
        guard let target = target(command,frame:frame,pointer:pointer) else {return nil}
        return target.label.lowercased().split(whereSeparator:{ !$0.isLetter }).map(String.init).first {sensitive.contains($0)}
    }
    static func decision(_ commands:[DesktopCommand],frame:AgentFrame,pointer:CGPoint? = nil) -> Decision {
        if ["terminal","iterm","iterm2","script editor","passwords","keychain access","securityagent"].contains(frame.app.lowercased()) {return .blocked}
        var point = pointer ?? frame.pointer
        var outcome:Decision = .ordinary
        for c in commands {
            if c.kind == .move || c.kind == .drag {point = c.points.first ?? point}
            if c.kind == .text && (LogRedactor.clean(c.text) != c.text || c.text.contains(where:\.isNewline)) {return .blocked}
            if c.kind == .hold && ["return","enter"].contains(c.name) {return .blocked}
            if risk(c,frame:frame,pointer:point) != nil {outcome = .review}
        }
        return outcome
    }
}

@MainActor final class AgentDesktop:ShortcutMenuWorld {
    private let capture:AgentCapture
    private var motionContext:DesktopMotion?
    func includeMotion() {motionContext=DesktopMotion()}
    func discardMotion() {motionContext?.reset()}
    func inkGeometry(in space: PictureSpace) -> AgentInkGeometry? { ink.geometry(in: space) }
    private let settings:SettingsStore
    private let ink:AgentInk
    private let marker:AgentCursor
    private var pace:TaskPace = .normal
    private let onTakeover:() -> Void
    var countdown:((String) async throws -> Void)?
    private var input:DesktopInput?
    private var watchdog:Task<Void,Never>?
    private var takenOver = false
    private var lastPoint:(PictureSpace,CGPoint)?
    var interrupted:Bool { takenOver || input?.interrupted == true }
    init(settings:SettingsStore, ink:AgentInk, marker:AgentCursor = AgentCursor(), onTakeover:@escaping () -> Void) {
        self.settings = settings; self.ink = ink; self.marker = marker
        capture = AgentCapture(settings)
        self.onTakeover = onTakeover
    }
    func startObservation(_ request:String) {
        capture.menuGoal=request
        // A shortcut question may finish from the menu alone. A miss still
        // obtains a full, fresh observation through capture.next().
        if LiveMenu.shortcutTitle(request)==nil {capture.prepare()}
    }
    func shortcutOwner() async throws -> (app:String,lease:FocusLease) {
        try await AgentCapture.shortcutOwner()
    }
    func shortcutCatalog(pid:pid_t,goal:String) async -> LiveMenu.Catalog {
        await LiveMenu.scan(pid:pid,goal:goal)
    }
    func browserTabs(in frame:AgentFrame) async -> BrowserTabState? {
        await BrowserTabState.read(pid:frame.ax.lease.pid,for:.newTab)
    }
    func rankMenus(for query:String) {capture.menuGoal=query}
    func cancelPreparation() { capture.cancelPreparation() }
    func prepareNext() {
        guard !interrupted else { return }
        capture.prepare(after:.milliseconds(pace == .faster ? 17 : 35))
    }
    func observe() async throws -> AgentFrame {
        try Task.checkCancellation()
        guard !interrupted else {throw AgentFailure.interrupted}
        var frame = try await capture.next()
        try Task.checkCancellation()
        guard !interrupted else {throw AgentFailure.interrupted}
        if let motionContext {
            await motionContext.attach(to:&frame)
            try Task.checkCancellation()
            try validate(frame)
        }
        let screen = try AgentCapture.screen(frame.space)
        let start = marker.origin(space:frame.space,screen:screen,animated:settings.enabled("motionFX"))
        let prior = marker.isVisible ? lastPoint.flatMap { $0.0 == frame.space ? $0.1 : nil } : nil
        frame.pointer=prior ?? start
        // Keep the old input monitor armed across every suspension above.
        if input != nil {release()}
        guard !takenOver else {throw AgentFailure.interrupted}
        try arm(frame,screen:screen)
        return frame
    }
    private func arm(_ frame:AgentFrame,screen:NSScreen) throws {
        let lease = frame.ax.lease, space = frame.space
        let motion = settings.value("motion")
        let input = DesktopInput(space:space,pointer:frame.pointer,motion:motion,
                        keyDelay:settings.enabled("instant") ? 0 : (Double(settings.value("delay")) ?? 0.25),
                        pressMS:Double(settings.value("press")) ?? 30,symbolic:settings.enabled("symbolic"),
                        guardTarget:{ [weak self] in
                            guard let self, !self.takenOver else { throw AgentFailure.interrupted }
                            let front = try AgentCapture.foreground()
                            guard front.processIdentifier == lease.pid else { throw AgentFailure.stale }
                        },guardButtonDown:{
                            // Hover may change the focused child. A sibling window
                            // or a move to another display invalidates the point.
                            let current = try WindowReader.lease(pid:lease.pid)
                            try AgentCapture.validateWindow(lease,current:current,focus:false)
                        },cursor:{ [weak self] point,angle,press in
                            guard let self else { return }
                            self.lastPoint = (space,point)
                            self.marker.show(point,angle:angle,pressed:press,screen:screen,space:space,
                                             instant:motion == "Instant" && self.pace != .slower,fast:self.pace == .faster)
                        })
        input.pace = pace
        input.useIndependentPointer(refreshHz:screen.maximumFramesPerSecond)
        self.input = input
        try input.start()
        watchdog = Task { [weak self,weak input] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(16)) } catch { return }
                guard let self,let input,self.input === input else { return }
                if input.interrupted {
                    self.takenOver = true
                    self.release()
                    self.onTakeover()
                    return
                }
            }
        }
    }
    func validate(_ frame:AgentFrame) throws {
        guard !interrupted else { throw AgentFailure.interrupted }
        try capture.validate(frame)
    }
    func setPace(_ value:TaskPace) {
        pace = value
        input?.pace = value
    }
    func settle() throws {
        try input?.releaseHeldInput()
    }
    func endInteraction(completed:Bool) {
        discardMotion()
        capture.windowAccessibility.finish()
        if completed { marker.rest() } else { marker.hide() }
    }
    func release() {
        cancelPreparation()
        watchdog?.cancel()
        watchdog = nil
        if input?.interrupted == true { takenOver = true }
        input?.stop()
        input = nil
        if takenOver { marker.hide() }
    }
    func executeMenu(_ command:DesktopCommand,on frame:AgentFrame,selection:WindowText.Editor? = nil) async throws -> String {
        guard let input,!interrupted else {throw AgentFailure.interrupted}
        guard command.kind == .hotkey,let raw=command.options["menu"] else {throw AgentFailure.invalid}
        let item=try LiveMenu.select(raw,in:frame.offeredMenus,pid:frame.ax.lease.pid)
        return try await LiveMenu.perform(item,in:frame.menuItems,lease:frame.ax.lease,input:input,
                                          selection:selection,validate:{try self.validate(frame)})
    }
    func execute(_ command:DesktopCommand,on frame:AgentFrame) async throws -> String {
        guard let input,!interrupted else { throw AgentFailure.interrupted }
        if command.drawing {
            if command.kind == .ink && !settings.enabled("draw") { throw AgentFailure.blocked }
            return try await ink.apply(command,space:frame.space,screen:AgentCapture.screen(frame.space),
                                       animated:settings.enabled("motionFX"))
        }
        if ![.release,.sleep,.wait,.cancelConfirmation].contains(command.kind) { try validate(frame) }
        if let raw=command.options["window"] {
            guard command.kind == .hotkey,let placement=WindowPlacement(rawValue:raw) else {throw AgentFailure.invalid}
            let result=try await placement.apply(to:frame,validate:{try self.validate(frame)},checkActivity:{
                guard self.input === input,!self.interrupted else {throw AgentFailure.interrupted}
                if placement.changesDisplay && self.settings.enabled("oneDisplay") {throw AgentFailure.stale}
            })
            MicTrace.shared.event("window_placement")
            return result
        }
        if command.options["menu"] != nil {
            return try await executeMenu(command,on:frame)
        }
        if let name = command.options["openApp"] {
            guard command.kind == .hotkey else {throw AgentFailure.invalid}
            _ = try await InstantCommand.open(name).run()
            return "App launch requested. Verify the foreground in the next picture."
        }
        if let raw = command.options["element"] {
            guard let n = Int(raw), frame.ax.nodes.indices.contains(n-1), let operation = command.options["operation"] else {throw AgentFailure.stale}
            let node = frame.ax.nodes[n-1]
            guard let box = node.bounds,frame.space.bounds.contains(CGPoint(x:box.midX,y:box.midY)),!node.state.contains("disabled") else {throw AgentFailure.stale}
            var move = DesktopCommand(.move,line:command.line)
            move.points = [frame.space.picture(CGPoint(x:box.midX,y:box.midY))]
            try await input.execute(move)
            try validate(frame)
            if let fresh = try WindowReader.act(on:node,in:frame.ax.lease,press:operation == "press",typing:operation == "type") {
                move.points = [frame.space.picture(fresh)]
                try await input.execute(move)
                try validate(frame)
                guard let current = try WindowReader.act(on:node,in:frame.ax.lease,press:operation == "press",typing:operation == "type",locationOnly:true),current == fresh else {throw AgentFailure.stale}
                try await input.execute(DesktopCommand(.click,line:command.line))
            } else if operation == "press" {
                marker.acknowledgePress()
            }
            if operation == "type" {
                guard try WindowReader.matchesFocus(node,lease:frame.ax.lease) else {throw AgentFailure.stale}
                var text = DesktopCommand(.text,line:command.line)
                text.text = command.text
                try await input.execute(text)
            }
            lastPoint = (frame.space,input.pointer)
            return "\(operation) #\(n) delivered, verify in next image"
        }
        if AgentPolicy.targetsPointer(command) {
            let p = frame.space.global(command.points.first ?? input.pointer)
            let screen = try AgentCapture.screen(frame.space)
            let visible = screen.visibleFrame
            let top = frame.space.bounds.minY + screen.frame.maxY-visible.maxY
            let bottom = frame.space.bounds.maxY-(visible.minY-screen.frame.minY)
            if settings.enabled("avoidMenu"), p.y < top { throw AgentFailure.blocked }
            if settings.enabled("avoidDock"), p.y >= bottom || p.x < visible.minX || p.x >= visible.maxX { throw AgentFailure.blocked }
        }
        try await input.execute(command)
        lastPoint = (frame.space,input.pointer)
        return "delivered; verify effect"
    }
    func review(_ batch:[DesktopCommand],on frame:AgentFrame) async throws {
        guard let command = batch.first,let countdown,let pointer = input?.pointer,
              let target = AgentPolicy.target(command,frame:frame,pointer:pointer),
              let risk = AgentPolicy.risk(command,frame:frame,pointer:pointer) else {throw AgentFailure.stale}
        try await countdown(risk.capitalized)
        try Task.checkCancellation()
        try validate(frame)
        let fresh = try await WindowReader.snapshot(pid:frame.ax.lease.pid)
        let newFrame = AgentFrame(space:frame.space,time:frame.time,image:frame.image,ax:fresh,app:frame.app,pointer:pointer,
                                  menuItems:frame.menuItems,workArea:frame.workArea,bundleID:frame.bundleID)
        guard let again = AgentPolicy.target(command,frame:newFrame,pointer:pointer),
              again.role == target.role,again.path == target.path,again.label == target.label,
              again.bounds == target.bounds else {throw AgentFailure.stale}
        try validate(frame)
    }
}
