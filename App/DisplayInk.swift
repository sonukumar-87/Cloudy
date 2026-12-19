import AppKit
import QuartzCore
import SwiftUI
import AssistantCore

/// Drawings follow captured display coordinates. Only the small, independent
/// answer window accepts mouse input.
@MainActor final class DisplayInk {
    private var panel:NSPanel?
    private let page = InkPage()
    private var answer: MovableAnswer?
    var dismiss: (() -> Void)?
    var turnPage: ((Int) -> Void)?
    var copyAnswer: (() -> Void)?
    /// Set these before write(_:on:). The session owns the zero-based index.
    var pageNumber = 0
    var pageCount = 1
    var visible: Bool { answer?.isVisible == true || panel?.isVisible == true }

    func show(_ scene:InkScene, on screen:NSScreen, animated:Bool) {
        clearAnswer()
        let window = prepare(screen)
        page.text = ""
        page.scene = scene
        page.started = Date()
        page.motion = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.orderFrontRegardless()
    }
    func write(_ text:String, on screen:NSScreen) {
        guard !text.isEmpty else { hide(); return }
        panel?.orderOut(nil)
        page.scene = nil
        if answer == nil {
            let window = MovableAnswer()
            window.onDismiss = { [weak self] in self?.dismissAnswer() }
            window.onPage = { [weak self] delta in self?.requestPage(delta) }
            window.onCopy = { [weak self] in self?.requestCopy() }
            answer = window
        }
        answer?.present(text, pages: AnswerPages(number: pageNumber, count: pageCount),
                        canCopy: copyAnswer != nil, on: screen)
    }
    func requestPage(_ delta: Int) {
        guard AnswerPages(number: pageNumber, count: pageCount).allows(delta) else { return }
        turnPage?(delta)
    }
    func requestCopy() { copyAnswer?() }
    func dismissAnswer() {
        clearAnswer()
        dismiss?()
    }
    private func clearAnswer() {
        answer?.discard()
        answer = nil
        pageNumber = 0
        pageCount = 1
    }
    func hide() {
        clearAnswer()
        panel?.orderOut(nil)
        page.scene = nil
        page.text = ""
    }
    private func prepare(_ screen:NSScreen)->NSPanel {
        if let panel {
            if panel.frame != screen.frame { panel.setFrame(screen.frame,display:false) }
            return panel
        }
        let window = NSPanel(contentRect:screen.frame,styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        window.level = NSWindow.Level(rawValue:NSWindow.Level.floating.rawValue - 1)
        window.collectionBehavior = [.moveToActiveSpace,.fullScreenAuxiliary,.ignoresCycle,.transient]
        window.title = "Cloudy · On screen"
        let view = NSHostingView(rootView:InkSurface(page:page))
        view.sizingOptions = []
        window.contentView = view
        panel = window
        return window
    }
}

@MainActor @Observable final class InkPage {
    var scene:InkScene?
    var text = ""
    var started = Date()
    var motion = true
}

struct InkSurface:View {
    let page:InkPage
    @State private var settled = false
    var body:some View {
        GeometryReader { area in
            if let scene = page.scene {
                let span = min(1.6,0.20 + 0.045 * Double(scene.marks.count))
                TimelineView(.animation(minimumInterval:1/60,paused:settled || !page.motion)) { tick in
                    let phase = page.motion ? min(1,max(0,tick.date.timeIntervalSince(page.started)/span)) : 1
                    Canvas { ctx,size in
                        draw(scene,phase:phase,ctx:&ctx,size:size)
                    }
                }
                .accessibilityElement(children:.ignore).accessibilityLabel(scene.summary)
                .task(id:page.started) {
                    settled = false
                    do { try await Task.sleep(for:.seconds(span+0.08)) } catch { return }
                    settled = true
                }
            } else if !page.text.isEmpty {
                // Static renderers can still compose a passive text sample.
                AnswerText(value: ReplyFormatting.render(page.text))
                    .frame(maxWidth:min(area.size.width*0.62,670),alignment:page.text.count < 62 ? .center : .leading)
                    .frame(maxWidth:.infinity,maxHeight:area.size.height*0.63,alignment:.top)
                    .padding(.top,max(140,area.size.height*0.29))
            }
        }.allowsHitTesting(false)
    }

    private func draw(_ scene:InkScene,phase:Double,ctx:inout GraphicsContext,size:CGSize) {
        let progress = phase * Double(scene.marks.count)
        let isSolid = scene.isotropic
        let width = isSolid ? min(size.width,size.height) : size.width
        let height = isSolid ? width : size.height
        func map(_ pt:CGPoint) -> CGPoint {
            CGPoint(x:(size.width-width)/2+width*pt.x/1000,y:(size.height-height)/2+height*pt.y/1000)
        }
        func color(_ hex:String)->Color {
            Color(rgb:Int(hex.dropFirst(),radix:16) ?? 0xffe750)
        }
        var pen:CGPoint?
        for (index,mark) in scene.marks.enumerated() {
            let fraction = min(1,progress-Double(index))
            guard fraction > 0 else { break }
            var layer = ctx
            if scene.marks.count <= 40 { layer.addFilter(.shadow(color:.black.opacity(0.55),radius:2,y:1)) }
            switch mark {
            case let .label(point,message,tint):
                let font = Font.system(size:19,weight:.medium,design:.rounded)
                let label = layer.resolve(Text(verbatim:message).font(font).foregroundStyle(color(tint)))
                let fitted = label.measure(in:CGSize(width:min(438,size.width-40),height:146))
                let anchor = map(point)
                let box = CGRect(x:min(max(8,anchor.x),size.width-fitted.width-38),
                                 y:min(max(8,anchor.y),size.height-fitted.height-26),
                                 width:fitted.width+28,height:fitted.height+16)
                layer.opacity = min(1,fraction*2)
                layer.fill(Path(roundedRect:box,cornerRadius:min(22,box.height/2)),with:.color(.black.opacity(0.95)))
                layer.draw(label,in:box.insetBy(dx:14,dy:8))
                pen = CGPoint(x:box.maxX,y:box.maxY)
            case let .fill(points,tint):
                var path = Path()
                path.addLines(points.map(map))
                path.closeSubpath()
                layer.opacity = fraction
                layer.fill(path,with:.color(color(tint)))
                pen = points.last.map(map)
            case let .line(points,tint,weight):
                var path = Path()
                path.addLines(points.map(map))
                let partial = path.trimmedPath(from:0,to:fraction)
                layer.stroke(partial,with:.color(color(tint)),style:StrokeStyle(lineWidth:weight,lineCap:.round,lineJoin:.round))
                pen = partial.currentPoint
            case let .ellipse(bounds,tint,weight):
                let box = CGRect(origin:map(bounds.origin),size:CGSize(width:bounds.width*width/1000,height:bounds.height*height/1000))
                let partial = Path(ellipseIn:box).trimmedPath(from:0,to:fraction)
                layer.stroke(partial,with:.color(color(tint)),style:StrokeStyle(lineWidth:weight,lineCap:.round))
                pen = partial.currentPoint
            }
        }
        if let pen, phase < 1 {
            ctx.addFilter(.shadow(color:.black.opacity(0.38),radius:2.1,y:1.3))
            let icon = Path(CursorFlight.outline(contact:false))
                .applying(.init(a:1,b:0,c:0,d:-1,tx:pen.x,ty:pen.y))
            ctx.fill(icon,with:.color(.black))
            ctx.stroke(icon,with:.color(.white),style:.init(lineWidth:1.2,lineCap:.round,lineJoin:.round))
        }
    }
}

// MARK: - Answer placement in AppKit screen points

struct AnswerPages: Equatable {
    let number: Int
    let count: Int

    init(number: Int, count: Int) {
        self.count = max(1, count)
        self.number = min(max(0, number), self.count - 1)
    }

    func allows(_ delta: Int) -> Bool {
        (delta == -1 && number > 0) || (delta == 1 && number < count - 1)
    }

    func controlsWidth(canCopy: Bool) -> CGFloat {
        // Grip and close, optional copy, two arrows and a fixed progress label.
        56 + (canCopy ? 24 : 0) + (count > 1 ? 110 : 0)
    }
}

struct AnswerPlacement {
    static let toolsHeight: CGFloat = 28
    static let inset: CGFloat = 8

    // Remember the top centre relative to the chosen display. A longer page
    // can grow downwards without moving the buttons under the user's pointer.
    private(set) var offset: CGPoint?
    private var grab: CGPoint?
    private var moving: CGPoint?
    private var desktop: CGRect?
    var isDragging: Bool { grab != nil }

    static func textWidth(screen: CGRect, visible: CGRect) -> CGFloat {
        max(1, floor(min(670, screen.width * 0.62, visible.width - 2 * inset)))
    }

    static func panelSize(text: CGSize, toolsWidth: CGFloat, visible: CGRect) -> CGSize {
        // Even widths keep the toolbar centre on the same pixel as words arrive.
        CGSize(width: min(visible.width, max(toolsWidth, 2 * ceil(text.width / 2) + 2 * inset)),
               height: min(visible.height, ceil(text.height) + 2 * inset + toolsHeight))
    }

    func frame(size: CGSize, screen: CGRect, visible: CGRect) -> CGRect {
        let center = moving?.x ?? offset.map { visible.minX + $0.x } ?? visible.midX
        let top = moving?.y ?? offset.map { visible.maxY - $0.y } ??
            (screen.maxY - max(140, screen.height * 0.29) + Self.toolsHeight + Self.inset)
        // Let the panel cross a seam, while keeping the outer desktop edges
        // reachable. After release use only the destination's working area.
        let bounds = desktop ?? visible
        let x = min(max(bounds.minX, (center - size.width / 2).rounded()), bounds.maxX - size.width)
        let y = min(max(bounds.minY, (top - size.height).rounded()), bounds.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    mutating func begin(at point: CGPoint, frame: CGRect, desktop: CGRect? = nil) {
        self.desktop = desktop
        grab = CGPoint(x: point.x - frame.midX, y: point.y - frame.maxY)
        moving = CGPoint(x: frame.midX, y: frame.maxY)
    }

    mutating func drag(to point: CGPoint) {
        guard let grab else { return }
        moving = CGPoint(x: point.x - grab.x, y: point.y - grab.y)
    }

    mutating func finish(at point: CGPoint, visible: CGRect) {
        guard let grab else { return }
        offset = CGPoint(x: point.x - grab.x - visible.minX, y: visible.maxY - (point.y - grab.y))
        self.grab = nil
        moving = nil
        desktop = nil
    }

    /// Prefer the display under the release, even if most of the old window
    /// was on the other one. Handle gaps in staggered display arrangements.
    static func destination(at point: CGPoint, frames: [CGRect]) -> Int? {
        if let index = frames.firstIndex(where: { $0.contains(point) }) { return index }
        func distance(_ rect: CGRect) -> CGFloat {
            let dx = max(0, rect.minX - point.x, point.x - rect.maxX)
            let dy = max(0, rect.minY - point.y, point.y - rect.maxY)
            return dx * dx + dy * dy
        }
        return frames.indices.min { distance(frames[$0]) < distance(frames[$1]) }
    }
}

// MARK: - Desktop answer

/// The text is always present and shaped in full. Only the opacity of the
/// leading edge changes, so neither the baseline nor the line breaks move.
struct AnswerWritingFrame: Equatable {
    static let complete = Self(elapsed: 0, duration: 0)
    static let feather: TimeInterval = 0.105
    let elapsed: TimeInterval
    let duration: TimeInterval

    func opacity(at index: Int, count: Int) -> Double {
        guard duration > 0, elapsed < duration, index > 0, count > 1 else { return 1 }
        let delay = (duration - Self.feather) * Double(index) / Double(count - 1)
        let t = min(1, max(0, (elapsed - delay) / Self.feather))
        return t * t * (3 - 2 * t)
    }
}

@MainActor @Observable final class AnswerWriting {
    private(set) var frame = AnswerWritingFrame.complete
    @ObservationIgnored private var started: TimeInterval?
    var isWriting: Bool { started != nil }

    /// Only the first presentation gets a reveal. Streaming updates already
    /// arrive progressively. Never dim a prefix the reader has seen.
    func present(_ value: AttributedString, replacing previous: AttributedString?,
                 pages: AnswerPages, motion: Bool, now: TimeInterval) {
        guard motion, pages.count == 1 else { finish(); return }
        if let previous {
            if previous != value { finish() }
            return
        }
        let characters = value.characters
        let count = characters.count
        guard (2...120).contains(count), characters.first?.isWhitespace == false,
              characters.filter(\.isNewline).count < 3 else { finish(); return }
        started = now
        let sweep = min(0.92, Double(count - 1) * 0.022)
        frame = AnswerWritingFrame(elapsed: 0, duration: sweep + AnswerWritingFrame.feather)
    }

    func advance(to now: TimeInterval) {
        guard let started else { return }
        let elapsed = max(frame.elapsed, now - started)
        guard elapsed < frame.duration else { finish(); return }
        frame = AnswerWritingFrame(elapsed: elapsed, duration: frame.duration)
    }

    func finish() {
        started = nil
        if frame != .complete { frame = .complete }
    }
}

/// Use SwiftUI's shaped glyphs, including the original fonts and link tint.
/// Logical indices keep right-to-left runs in reading order and glyphs
/// belonging to the same source index share one opacity.
private struct AnswerWritingRenderer: TextRenderer {
    let frame: AnswerWritingFrame

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard frame != .complete else {
            for line in layout { context.draw(line) }
            return
        }
        let indices = Set(layout.flatMap { line in line.flatMap(\.characterIndices) }).sorted()
        let ranks = Dictionary(uniqueKeysWithValues: indices.enumerated().map { ($0.element, $0.offset) })
        for line in layout {
            for run in line {
                for slice in run {
                    guard let index = slice.characterIndices.first, let rank = ranks[index] else {
                        context.draw(slice)
                        continue
                    }
                    let opacity = frame.opacity(at: rank, count: indices.count)
                    guard opacity > 0 else { continue }
                    var ink = context
                    ink.opacity *= opacity
                    ink.draw(slice)
                }
            }
        }
    }
}

private struct AnswerText: View {
    let value: AttributedString
    var writing: AnswerWriting? = nil
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        // Keep a single full Text for accessibility throughout the animation.
        let frame = reduced || voiceOver ? AnswerWritingFrame.complete : (writing?.frame ?? .complete)
        Text(value)
            .font(.system(size: 21, weight: .semibold, design: .rounded))
            .lineSpacing(4).multilineTextAlignment(.leading)
            .foregroundStyle(.white).tint(.cyan)
            .textRenderer(AnswerWritingRenderer(frame: frame))
            .shadow(color: .black, radius: 1.1).shadow(color: .black, radius: 2)
            .shadow(color: .black.opacity(0.9), radius: 6, y: 2)
            .privacySensitive()
            .accessibilityIdentifier("cloudy.answer")
    }
}

/// Measure the same attributed, rounded text that appears on screen. Short
/// answers use their natural width, longer ones wrap to the display limit.
struct AnswerDocument: View {
    let value: AttributedString
    var width: CGFloat?
    var writing: AnswerWriting? = nil
    var body: some View {
        AnswerText(value: value, writing: writing)
            .fixedSize(horizontal: width == nil, vertical: true)
            .frame(width: width, alignment: .leading)
            // Keep the dark edge inside the hosting layer on bright desktops.
            .padding(AnswerPlacement.inset)
            .allowsHitTesting(false)
    }

    static func fit(_ value: AttributedString, widthLimit: CGFloat, in host: NSHostingView<Self>) -> CGSize {
        let padding = 2 * AnswerPlacement.inset
        host.rootView = Self(value: value)
        if host.intrinsicContentSize.width > widthLimit + padding {
            host.rootView = Self(value: value, width: widthLimit)
        }
        let measured = host.intrinsicContentSize
        return CGSize(width: max(1, measured.width - padding), height: max(1, measured.height - padding))
    }
}

@MainActor private final class MovableAnswer: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var onDismiss: (() -> Void)?
    var onPage: ((Int) -> Void)?
    var onCopy: (() -> Void)?

    private let surface = AnswerTrackingView()
    private let scroll = NSScrollView()
    private let document = AnswerDragView()
    // Width probing may install both an unwrapped and a wrapped root. Never
    // expose either intermediate layout on the live surface.
    private let measure = NSHostingView(rootView: AnswerDocument(value: AttributedString()))
    private let label = NSHostingView(rootView: AnswerDocument(value: AttributedString()))
    private let writing = AnswerWriting()
    // A new panel is created for each fresh answer. Reuse this preference
    // across its streamed updates, but check system accessibility live.
    private let motionEnabled = SettingsStore().enabled("motionFX")
    private var writingLink: CADisplayLink?
    private let tools = AnswerToolState()
    private lazy var controls = AnswerToolHost(rootView: AnswerToolbar(state: tools))
    private var placement = AnswerPlacement()
    private var answerScreen: NSScreen?

    init() {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Cloudy · Answer"
        identifier = NSUserInterfaceItemIdentifier("cloudy.answerPanel")
        isRestorable = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = true
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        animationBehavior = .none
        hasShadow = false
        isOpaque = false
        backgroundColor = .clear
        sharingType = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]

        contentView = surface
        surface.onHover = { [weak self] over in self?.tools.hovered = over }
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        surface.addSubview(scroll)
        scroll.documentView = document
        // Keep even the spaces between letters draggable on a clear window.
        document.wantsLayer = true
        document.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.005).cgColor
        measure.sizingOptions = [.intrinsicContentSize]
        label.sizingOptions = []
        document.addSubview(label)
        tools.owner = self
        controls.sizingOptions = []
        surface.addSubview(controls)
        NotificationCenter.default.addObserver(self, selector: #selector(displaysChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func present(_ text: String, pages: AnswerPages, canCopy: Bool, on source: NSScreen) {
        let previousScreen = answerScreen
        if placement.offset == nil, !placement.isDragging { answerScreen = currentScreen(for: source) }
        let value = ReplyFormatting.render(text)
        let previous = isVisible ? label.rootView.value : nil
        writing.present(value, replacing: previous, pages: pages,
                        motion: motionEnabled && !requiresStaticText, now: CACurrentMediaTime())
        if !writing.isWriting { finishWriting() }
        if previous == value, pages == tools.pages, canCopy == tools.canCopy,
           previousScreen === answerScreen { return }
        let resetScroll = !isVisible || tools.pages.number != pages.number
        tools.pages = pages
        tools.canCopy = canCopy
        fit(value, resetScroll: resetScroll)
        if !isVisible { orderFrontRegardless() }
        if writing.isWriting, writingLink == nil {
            let link = label.displayLink(target: self, selector: #selector(writeFrame(_:)))
            writingLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    private var requiresStaticText: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.isVoiceOverEnabled
    }

    @objc private func writeFrame(_ link: CADisplayLink) {
        guard link === writingLink else { return }
        guard isVisible, !requiresStaticText else { finishWriting(); return }
        writing.advance(to: CACurrentMediaTime())
        if !writing.isWriting { finishWriting() }
    }

    private func finishWriting() {
        writingLink?.invalidate()
        writingLink = nil
        writing.finish()
    }

    private func fit(_ value: AttributedString, resetScroll: Bool) {
        guard let display = answerScreen else { return }
        let visible = display.visibleFrame
        let limit = AnswerPlacement.textWidth(screen: display.frame, visible: visible)
        let scrollY = resetScroll ? 0 : scroll.contentView.bounds.minY
        let measured = AnswerDocument.fit(value, widthLimit: limit, in: measure)
        let size = AnswerPlacement.panelSize(text: measured, toolsWidth: tools.pages.controlsWidth(canCopy: tools.canCopy),
                                             visible: visible)
        let next = placement.frame(size: size, screen: display.frame, visible: visible)
        if frame != next { setFrame(next, display: false) }
        let bodyHeight = max(1, size.height - AnswerPlacement.toolsHeight)
        controls.frame = CGRect(x: 0, y: bodyHeight, width: size.width, height: AnswerPlacement.toolsHeight)
        scroll.frame = CGRect(x: 0, y: 0, width: size.width, height: bodyHeight)
        let height = ceil(measured.height) + 2 * AnswerPlacement.inset
        // A page prepared for a large display can be taller than its destination.
        if height > bodyHeight { finishWriting() }
        scroll.hasVerticalScroller = height > bodyHeight
        document.setFrameSize(CGSize(width: size.width, height: max(height, bodyHeight)))
        let width = ceil(measured.width) + 2 * AnswerPlacement.inset
        label.frame = CGRect(x: floor((size.width - width) / 2), y: 0, width: width, height: height)
        label.rootView = AnswerDocument(value: value, width: measure.rootView.width, writing: writing)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: min(scrollY, max(0, height - bodyHeight))))
        scroll.reflectScrolledClipView(scroll.contentView)
        tools.hovered = next.contains(NSEvent.mouseLocation)
    }

    func beginDrag(at point: CGPoint) {
        finishWriting()
        let desktop = NSScreen.screens.reduce(CGRect.null) { $0.union($1.visibleFrame) }
        placement.begin(at: point, frame: frame, desktop: desktop.isEmpty ? nil : desktop)
        tools.dragging = true
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if placement.isDragging { return frameRect }
        return super.constrainFrameRect(frameRect, to: screen)
    }

    func drag(to point: CGPoint) {
        guard let display = answerScreen, placement.isDragging else { return }
        placement.drag(to: point)
        let next = placement.frame(size: frame.size, screen: display.frame, visible: display.visibleFrame)
        setFrameOrigin(next.origin)
    }

    func endDrag(at point: CGPoint) {
        guard placement.isDragging else { return }
        let screens = NSScreen.screens
        if let index = AnswerPlacement.destination(at: point, frames: screens.map(\.frame)) {
            answerScreen = screens[index]
        }
        tools.dragging = false
        guard let display = answerScreen else { return }
        placement.finish(at: point, visible: display.visibleFrame)
        fit(label.rootView.value, resetScroll: false)
    }

    private func currentScreen(for display: NSScreen) -> NSScreen? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let id = display.deviceDescription[key] as? NSNumber
        return NSScreen.screens.first { ($0.deviceDescription[key] as? NSNumber) == id }
            ?? screen ?? NSScreen.main
    }

    @objc private func displaysChanged(_ note: Notification) {
        guard let display = answerScreen, isVisible else { return }
        finishWriting()
        answerScreen = currentScreen(for: display)
        if !placement.isDragging { fit(label.rootView.value, resetScroll: false) }
    }

    func discard() {
        finishWriting()
        orderOut(nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        tools.owner = nil
        label.rootView = AnswerDocument(value: AttributedString())
        measure.rootView = AnswerDocument(value: AttributedString())
        contentView = nil
        answerScreen = nil
        close()
    }
}

/// Track the whole answer (including the gap above the text) while the
/// user's document stays active. No desktop-wide event monitor is needed.
private final class AnswerTrackingView: NSView {
    var onHover: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways, .enabledDuringMouseDrag],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

/// Use the same drag behaviour on the words and the grip. Global mouse
/// coordinates avoid accumulating deltas from the moving window itself.
private final class AnswerDragView: NSView {
    private var start: CGPoint?
    private var dragging = false
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        start = window?.convertPoint(toScreen: event.locationInWindow)
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel = window as? MovableAnswer, let start else { return }
        let point = NSEvent.mouseLocation
        if !dragging {
            guard hypot(point.x - start.x, point.y - start.y) >= 2 else { return }
            panel.beginDrag(at: start)
            dragging = true
        }
        NSCursor.closedHand.set()
        panel.drag(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        start = nil
        guard dragging else { return }
        dragging = false
        (window as? MovableAnswer)?.endDrag(at: NSEvent.mouseLocation)
        window?.invalidateCursorRects(for: self)
    }
}

private struct AnswerGrip: NSViewRepresentable {
    func makeNSView(context: Context) -> AnswerDragView { AnswerDragView() }
    func updateNSView(_ nsView: AnswerDragView, context: Context) {}
}

@MainActor @Observable private final class AnswerToolState {
    @ObservationIgnored weak var owner: MovableAnswer?
    var hovered = false
    var dragging = false
    var canCopy = false
    var pages = AnswerPages(number: 0, count: 1)
}

private final class AnswerToolHost: NSHostingView<AnswerToolbar> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct AnswerToolbar: View {
    let state: AnswerToolState
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        let shown = state.hovered || state.dragging || voiceOver
        let pages = state.pages
        HStack(spacing: 0) {
            Image(systemName: "circle.grid.3x2.fill")
                .foregroundStyle(.white.opacity(0.68))
                .frame(width: 24, height: 24)
                .overlay { AnswerGrip().frame(width: 24, height: 24).accessibilityHidden(true) }
                .accessibilityLabel("Move answer")
                .help("Drag here or anywhere on the text")
            if pages.count > 1 {
                button("Previous page", icon: "chevron.left", id: "previous") { state.owner?.onPage?(-1) }
                    .disabled(!pages.allows(-1))
                Text("\(pages.number + 1) / \(pages.count)")
                    .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.65).frame(width: 62)
                    .accessibilityLabel("Page \(pages.number + 1) of \(pages.count)")
                button("Next page", icon: "chevron.right", id: "next") { state.owner?.onPage?(1) }
                    .disabled(!pages.allows(1))
            }
            if state.canCopy {
                button("Copy full answer", icon: copied ? "checkmark" : "doc.on.doc", id: "copy") {
                    state.owner?.onCopy?()
                    copied = true
                }
                .accessibilityValue(copied ? "Copied" : "")
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    copied = false
                }
            }
            button("Dismiss answer", icon: "xmark", id: "dismiss") { state.owner?.onDismiss?() }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .background(.black.opacity(0.84), in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 0.6).allowsHitTesting(false) }
        .environment(\.colorScheme, .dark)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .animation(reduced ? nil : .easeOut(duration: 0.11), value: shown)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Bridge the clear sliver between the words and the revealed buttons.
        .background(Color.black.opacity(shown ? 0.005 : 0))
    }

    private func button(_ name: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .accessibilityLabel(name)
        .accessibilityIdentifier("cloudy.answer." + id)
        .help(name)
    }
}
