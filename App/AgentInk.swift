import AppKit
import AssistantControl

/// The agent's overlay is independent of the composer's DisplayInk surface.
@MainActor final class AgentInk {
    private var scene = AgentInkScene()
    private var panels: [UInt32: AgentInkPanel] = [:]
    private var tracking: Task<Void, Never>?
    private var ownersCurrent = true
    private var flight: UUID?
    var visible: Bool { panels.values.contains { $0.isVisible } }
    var renderSummary: String {
        panels.values.filter { $0.isVisible && $0.isOnActiveSpace }.map(\.renderSummary).joined(separator:" · ")
    }
    var speedMultiplier: CGFloat = 4
    var smoothing: CGFloat = 1
    var enabledTools = AgentInkScene.defaultTools

    init() {}

    func geometry(in space: PictureSpace) -> AgentInkGeometry? {
        guard flight == nil, let panel = panels[space.displayID],
              panel.isVisible, panel.isOnActiveSpace, panel.occlusionState.contains(.visible),
              let screen = panel.screen, AgentCapture.displayID(screen) == space.displayID
        else { return nil }
        return scene.geometry(in: space, ownersCurrent: ownersCurrent)
    }

    func clear() {
        flight = nil
        tracking?.cancel()
        tracking = nil
        ownersCurrent = true
        scene.clear()
        for panel in panels.values { panel.close() }
        panels.removeAll()
    }

    func apply(_ command: DesktopCommand, space: PictureSpace, screen: NSScreen, animated: Bool) async throws -> String {
        try Task.checkCancellation()
        if command.kind == .clearAnnotations {
            clear()
            return "Drawings cleared. Start with absolute coordinates."
        }
        let id = space.displayID
        guard command.drawing else { throw AgentInkError.unsupported }
        guard flight == nil else { throw AgentInkError.phase }
        guard (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        else { throw AgentInkError.geometry }
        scene.smoothing = smoothing
        scene.enabledTools = enabledTools
        let previous = scene.displays[id]
        let desktop = previous?.active == nil || previous?.active == "desktop"
        let windows = desktop && command.kind != .canvasList && command.kind != .canvas ? windowSnapshot() : nil
        var next = scene
        let reply = try next.apply(command, space: space, windows: windows ?? [])
        guard command.kind != .canvasList, let display = next.displays[id] else { return reply }

        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let motion = AgentInkMotion(command, previous: previous, display: display, multiplier: speedMultiplier) {
            let token = UUID()
            flight = token
            let clock = ContinuousClock()
            let start = clock.now
            var lastCheck = start
            do {
                while true {
                    try Task.checkCancellation()
                    guard flight == token else { throw CancellationError() }
                    let elapsed = start.duration(to: clock.now).components
                    let fraction = (Double(elapsed.seconds) + Double(elapsed.attoseconds)*1e-18) / motion.duration
                    if desktop, fraction >= 1 || lastCheck.duration(to: clock.now) >= .milliseconds(120) {
                        lastCheck = clock.now
                        if let snapshot = windowSnapshot(), next.follow(snapshot, only: id).contains(id) {
                            _ = scene.follow(snapshot, only: id)
                            throw CancellationError()
                        }
                    }
                    if fraction >= 1 { break }
                    let board = try motion.preview(fraction, scene: scene, space: space)
                    present(display, on: screen, preview: board)
                    try await Task.sleep(for: .milliseconds(16))
                }
                flight = nil
            } catch {
                // clear() may already have retired this flight and started a new one.
                if flight == token {
                    flight = nil
                    scene.interrupt(id)
                    if let current = scene.displays[id] { present(current, on: screen) }
                    else { panels.removeValue(forKey: id)?.close() }
                }
                throw error
            }
        }
        scene = next
        present(display, on: screen)
        watchWindows()
        return reply
    }

    private func present(_ display: AgentInkScene.Display, on screen: NSScreen, preview: AgentInkBoard? = nil) {
        let id = display.space.displayID
        let canvas = display.active != "desktop"
        let board = preview ?? display.current
        guard canvas || board.isVisible else {
            panels.removeValue(forKey: id)?.close()
            return
        }
        let panel: AgentInkPanel
        if let current = panels[id], current.canvas == canvas {
            panel = current
        } else {
            panels.removeValue(forKey: id)?.close()
            panel = AgentInkPanel(canvas: canvas, screen: screen)
            panels[id] = panel
        }
        panel.present(board, on: screen)
    }

    private func watchWindows() {
        guard tracking == nil, scene.isTracking else { return }
        tracking = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard self.flight == nil, let windows = self.windowSnapshot() else { continue }
                self.ownersCurrent = true
                for id in self.scene.follow(windows) {
                    guard let display = self.scene.displays[id], display.active == "desktop",
                          let screen = self.panels[id]?.screen ?? NSScreen.screens.first(where: {
                              ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
                          }) else { continue }
                    self.present(display, on: screen)
                }
                if !self.scene.isTracking {
                    self.tracking = nil
                    return
                }
            }
        }
    }

    private func windowSnapshot() -> [AgentInkWindow]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            ownersCurrent = false
            return nil
        }
        return rows.compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0,
                  let pid = row[kCGWindowOwnerPID as String] as? Int32, pid != ProcessInfo.processInfo.processIdentifier,
                  let id = row[kCGWindowNumber as String] as? UInt32,
                  let data = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: data), !rect.isEmpty else { return nil }
            return AgentInkWindow(id: id, pid: pid, frame: rect, visible: row[kCGWindowIsOnscreen as String] as? Bool == true)
        }
    }
}

/// Interpolate by desktop distance, preserving every corner of a supplied polyline.
/// Only a temporary board changes while the command is in flight.
@MainActor struct AgentInkMotion {
    let command: DesktopCommand
    let points: [CGPoint]
    let lengths: [CGFloat]
    let duration: Double

    init?(_ command: DesktopCommand, previous: AgentInkScene.Display?,
          display: AgentInkScene.Display, multiplier: CGFloat) {
        var points = command.points
        if command.kind == .ink {
            guard command.name != "text1" else { return nil }
            if let pending = previous?.current.pending, let start = pending.points.last {
                points.insert(start, at: 0)
            }
        } else if command.kind != .polyline && command.kind != .line { return nil }
        guard points.count > 1 else { return nil }
        let space = display.space
        var lengths: [CGFloat] = [0]
        for i in 1..<points.count {
            let a = space.global(points[i-1]), b = space.global(points[i])
            lengths.append(lengths[i-1] + hypot(b.x-a.x, b.y-a.y))
        }
        let scale = display.active == "desktop" ? 1 : AgentInkScene.canvasScale
        let speed = command.numbers.first ?? (600 * min(4, max(0.25, multiplier)))
        duration = lengths[points.count-1] * scale / speed
        guard duration.isFinite, duration > 0.016 else { return nil }
        self.command = command
        self.points = points
        self.lengths = lengths
    }

    func preview(_ fraction: Double, scene: AgentInkScene, space: PictureSpace) throws -> AgentInkBoard {
        let distance = min(1, max(0.0001, fraction)) * lengths[points.count-1]
        let i = lengths.firstIndex(where: { $0 >= distance }) ?? points.count-1
        let t = (distance-lengths[i-1])/max(0.000001, lengths[i]-lengths[i-1])
        let a = points[i-1], b = points[i]
        let end = CGPoint(x: a.x + t*(b.x-a.x), y: a.y + t*(b.y-a.y))
        var partial = command
        partial.points = Array(points[..<i]) + [end]
        if command.kind == .ink {
            if scene.displays[space.displayID]?.current.pending != nil {
                partial.points = [end]
                partial.options["gesture"] = "move"
            } else if command.name == "selection" {
                partial.options["gesture"] = "hold"
            }
        }
        var preview = scene
        try preview.apply(partial, space: space)
        guard var board = preview.displays[space.displayID]?.current else { throw AgentInkError.geometry }
        board.tip = end
        return board
    }
}

@MainActor private final class AgentInkPanel: NSPanel {
    let canvas: Bool
    private let surface = AgentInkView()
    var renderSummary:String { surface.renderSummary }
    private let backing = AgentInkBacking()
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(canvas: Bool, screen: NSScreen) {
        self.canvas = canvas
        super.init(contentRect: Self.frame(on: screen, canvas: canvas), styleMask: [.borderless,.nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = canvas
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        // AssistantCapture also excludes the owning process in its SCContentFilter.
        sharingType = .none
        animationBehavior = .none
        level = canvas ? .normal : .floating
        collectionBehavior = [canvas ? .moveToActiveSpace : .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        title = canvas ? "Cloudy · Canvas" : "Cloudy · Annotations"
        contentView = backing
        backing.wantsLayer = true
        backing.setAccessibilityElement(false)
        if canvas {
            backing.layer?.cornerRadius = 18
            backing.layer?.masksToBounds = true
            backing.layer?.borderWidth = 1
            backing.layer?.borderColor = NSColor.separatorColor.cgColor
        }
        surface.wantsLayer = true
        surface.setAccessibilityElement(false)
        backing.addSubview(surface)
    }

    private static func frame(on screen: NSScreen, canvas: Bool) -> CGRect {
        let frame = screen.frame
        let margin = (1-AgentInkScene.canvasScale)/2
        return canvas ? frame.insetBy(dx: frame.width*margin, dy: frame.height*margin) : frame
    }

    func present(_ board: AgentInkBoard, on screen: NSScreen) {
        let target = Self.frame(on: screen, canvas: canvas)
        if frame != target { setFrame(target, display: false) }
        if canvas { backing.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let glass = !opaque && !board.marks.contains { mark in
            switch mark.content {
            case .cut, .erase: true
            default: false
            }
        }
        backing.updateGlass(board, enabled: glass, above: surface)
        surface.frame = backing.bounds
        surface.update(board, opaque: opaque, glass: glass)
        if !isVisible { orderFrontRegardless() }
    }
}

@MainActor private final class AgentInkBacking: NSView {
    override var isFlipped: Bool { true }
    private var plates: [NSGlassEffectView] = []

    func updateGlass(_ board: AgentInkBoard, enabled: Bool, above surface: NSView) {
        var count = 0
        let sx = bounds.width/board.size.width, sy = bounds.height/board.size.height
        if enabled {
            for mark in board.marks where !mark.hidden {
                guard case let .platter(radius, tint) = mark.content else { continue }
                if count == plates.count {
                    let plate = NSGlassEffectView()
                    plate.setAccessibilityElement(false)
                    addSubview(plate, positioned: .below, relativeTo: surface)
                    plates.append(plate)
                }
                let plate = plates[count]
                plate.frame = mark.frame.applying(.init(scaleX: sx, y: sy))
                plate.cornerRadius = radius*min(sx,sy)
                plate.tintColor = tint
                count += 1
            }
        }
        while plates.count > count { plates.removeLast().removeFromSuperview() }
    }
}

@MainActor private final class AgentInkView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private var board: AgentInkBoard?
    private(set) var renderSummary = ""
    private var reduceTransparency = false
    private var glass = false

    func update(_ next: AgentInkBoard, opaque: Bool, glass: Bool) {
        defer {
            board = next
            self.reduceTransparency = opaque
            self.glass = glass
        }
        guard let old = board, next.size == old.size, opaque == self.reduceTransparency, glass == self.glass,
              old.selection == nil, next.selection == nil, old.marks.count <= next.marks.count,
              zip(old.marks,next.marks).allSatisfy({ $0.revision == $1.revision && $0.frame == $1.frame && $0.hidden == $1.hidden })
        else {
            needsDisplay = true
            return
        }
        var dirty = old.pending?.mark.bounds ?? .null
        if let stroke = next.pending { dirty = dirty.union(stroke.mark.bounds) }
        for tip in [old.tip, next.tip].compactMap({ $0 }) {
            dirty = dirty.union(CGRect(x: tip.x-7, y: tip.y-7, width: 14, height: 14))
        }
        for mark in next.marks.dropFirst(old.marks.count) { dirty = dirty.union(mark.frame) }
        guard !dirty.isNull else { return }
        // Align dirty regions to picture tiles while AppKit retains the undamaged backing.
        let area = dirty.insetBy(dx: -10, dy: -10)
        let tiles = area.applying(.init(scaleX: 1/256, y: 1/256)).integral
        setNeedsDisplay(tiles.applying(.init(scaleX: 256*bounds.width/next.size.width, y: 256*bounds.height/next.size.height)))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let board, let c = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        c.saveGState()
        defer { c.restoreGState() }
        c.clear(dirtyRect)
        c.scaleBy(x: bounds.width/board.size.width, y: bounds.height/board.size.height)
        AgentInkRenderer.draw(board, in: c, dirty: c.boundingBoxOfClipPath, opaque: reduceTransparency, nativeGlass: glass)
        // Describe only paths painted by Cloudy, never the screen underneath.
        renderSummary = board.marks.suffix(5).compactMap { mark -> String? in
            guard !mark.hidden, case let .path(path,_,_,_) = mark.content else { return nil }
            var vertices:[String] = []
            path.applyWithBlock { element in
                guard vertices.count < 16, [.moveToPoint,.addLineToPoint].contains(element.pointee.type) else { return }
                let p = element.pointee.points[0]
                vertices.append("\(Int(p.x.rounded())),\(Int(p.y.rounded()))")
            }
            return vertices.isEmpty ? nil : "Rendered path " + vertices.joined(separator:" ")
        }.joined(separator:" · ")
    }
}
