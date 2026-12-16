import AppKit
import AssistantControl
import QuartzCore

/// Screen points use AppKit's bottom-left origin. Pointer input and screenshots
/// use top-left Quartz coordinates. No pixel-scale adjustment belongs here.
struct CursorFlight {
    static let idleSeconds = 60.0
    static let returnSeconds = 0.235
    static let diameter: CGFloat = 17
    static let contact: CGFloat = 9.5
    // Independent visual clock. Real mouse-up is never delayed by the morph.
    static let compression = 0.055
    static let minimumContact = 0.216
    static let recovery = 0.204
    static let rebound = 1.135

    /// Instant controls the event clock. The mark can still cross the
    /// display in a few frames without making the click wait behind it.
    static func departureSeconds(from a:CGPoint,to b:CGPoint,fast:Bool) -> Double {
        let d = hypot(b.x-a.x,b.y-a.y)
        guard d >= 12 else {return 0}
        return min(fast ? 0.036 : 0.063,0.020+d/11000)
    }
    static func departure(from a:CGPoint,to b:CGPoint,fraction t:Double) -> CGPoint {
        guard t>0 else {return a}
        guard t<1 else {return b}
        let u = t*t*(3-2*t)
        return CGPoint(x:a.x+(b.x-a.x)*u,y:a.y+(b.y-a.y)*u)
    }

    static func appKit(_ pixel: CGPoint, space: PictureSpace, screen: CGRect) -> CGPoint {
        let p = space.global(pixel)
        return CGPoint(x:screen.minX + p.x - space.bounds.minX, y:screen.maxY - (p.y - space.bounds.minY))
    }
    static func picture(_ global: CGPoint, space: PictureSpace, screen: CGRect) -> CGPoint {
        let p = CGPoint(x:space.bounds.minX + global.x - screen.minX,
                        y:space.bounds.minY + screen.maxY - global.y)
        let point = space.picture(p)
        return CGPoint(x:min(max(point.x,0),space.size.width.nextDown),
                       y:min(max(point.y,0),space.size.height.nextDown))
    }
    static func returning(from a: CGPoint, to b: CGPoint, fraction: Double) -> CGPoint {
        if fraction <= 0 { return a }
        if fraction >= 1 { return b }
        let t = fraction * fraction * (3 - 2 * fraction)
        let bow = min(48,hypot(b.x-a.x,b.y-a.y)*0.09) * 4 * t * (1-t)
        return CGPoint(x:a.x + (b.x-a.x)*t,y:a.y + (b.y-a.y)*t + bow)
    }

    /// Original single-contour shape. Both states have matching path elements
    /// so a fast tap can reverse partway through an animation without a jump.
    static func outline(contact: Bool) -> CGPath {
        let path = CGMutablePath()
        if contact {
            let r = Self.contact * 0.5 - 0.55
            let a = Double.pi / 4
            let k = 4.0 / 3 * tan(a/4) * r
            func point(_ angle:Double,_ tangent:Double = 0) -> CGPoint {
                CGPoint(x:r*cos(angle)-tangent*sin(angle), y:r*sin(angle)+tangent*cos(angle))
            }
            let start = Double.pi * 0.75
            path.move(to:point(start))
            for n in 0..<8 {
                let angle = start + Double(n)*a
                path.addCurve(to:point(angle+a),control1:point(angle,k),control2:point(angle+a,-k))
            }
        } else {
            path.move(to:CGPoint(x:-2.0,y:2.0))
            func curve(_ x:CGFloat,_ y:CGFloat,_ x1:CGFloat,_ y1:CGFloat,_ x2:CGFloat,_ y2:CGFloat) {
                path.addCurve(to:CGPoint(x:x,y:-y),control1:CGPoint(x:x1,y:-y1),control2:CGPoint(x:x2,y:-y2))
            }
            curve(-2.4,0.9, -2.6,-1.3, -2.85,-0.4)
            curve(0.75,11.3, -1.3,4.6, -0.23,8.25)
            curve(5.9,11.45, 1.6,14.2, 5.1,14.25)
            curve(6.94,8.62, 6.25,10.46, 6.51,9.45)
            curve(8.62,6.94, 7.31,7.8, 7.77,7.26)
            curve(11.45,5.9, 9.47,6.58, 10.55,6.19)
            curve(11.3,0.75, 14.32,4.97, 14.18,1.65)
            curve(-2.0,-2.0, 0.27,-2.65, -0.27,-3.5)
        }
        path.closeSubpath()
        return path
    }
}

@MainActor final class AgentCursor {
    private let mark = CAShapeLayer()
    private let body = CALayer()
    private var panel: NSPanel?
    private var departing:Task<Void,Never>?
    private(set) var destination:CGPoint?
    private var retract: Task<Void,Never>?
    private var lift: Task<Void,Never>?
    private var pressed = false
    private var contactTime: CFTimeInterval = 0
    private var lastActivity: CFTimeInterval = 0
    private var lastAngle = 0.0
    private var animates = true
    private var returning = false
    private(set) var position: CGPoint?
    private(set) var dock: CGPoint?
    var isVisible: Bool { panel?.isVisible == true }
    var ignoresInput: Bool { panel?.ignoresMouseEvents ?? true }

    private var animate: Bool { animates && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static func anchor(_ pixel: CGPoint, space: PictureSpace, screen: CGRect) -> CGPoint {
        CursorFlight.appKit(pixel,space:space,screen:screen)
    }
    func origin(space: PictureSpace, screen: NSScreen, animated: Bool) -> CGPoint {
        animates = animated
        let display = screen.frame
        if let home = ShortcutPanel.cursorHome,display.contains(home) { dock = home }
        else if dock.map({display.contains($0)}) != true {
            dock = CGPoint(x:display.midX, y:screen.visibleFrame.maxY - 37)
        }
        let start = (destination ?? position).flatMap { display.contains($0) ? $0 : nil } ?? dock ?? CGPoint(x:display.midX,y:display.midY)
        return CursorFlight.picture(start,space:space,screen:display)
    }
    private func surface(screen:NSScreen) -> NSPanel {
        if let panel {return panel}
        let frame = NSRect(x:0,y:0,width:64,height:64)
        let w = NSPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        w.ignoresMouseEvents = true
        w.isReleasedWhenClosed = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.isOpaque = false
        w.hidesOnDeactivate = false
        w.animationBehavior = .none
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.transient,.ignoresCycle]
        let view = NSView(frame:frame)
        view.wantsLayer = true
        view.layer?.masksToBounds = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.bounds = CGRect(x:-32,y:-32,width:64,height:64)
        body.position = CGPoint(x:32,y:32)
        mark.bounds = body.bounds
        mark.position = .zero
        mark.lineJoin = .round
        mark.lineCap = .round
        mark.strokeColor = NSColor.white.cgColor
        mark.fillColor = NSColor.black.cgColor
        mark.lineWidth = 1.2
        mark.shadowColor = NSColor.black.cgColor
        mark.shadowOpacity = 0.38
        mark.shadowRadius = 2.1
        mark.shadowOffset = .init(width:0,height:-1.3)
        mark.contentsScale = screen.backingScaleFactor
        mark.path = CursorFlight.outline(contact:false)
        body.addSublayer(mark)
        view.layer?.addSublayer(body)
        CATransaction.commit()
        w.contentView = view
        panel = w
        return w
    }
    private func move(_ p:CGPoint,in panel:NSPanel) {
        position = p
        panel.setFrameOrigin(CGPoint(x:p.x-32,y:p.y-32))
    }
    private func place(_ target:CGPoint,in window:NSPanel,screen:NSScreen,instant:Bool,fast:Bool,down:Bool) {
        // A down/up arriving during a visual flight is already at its
        // logical destination. Keep the flight and morph in place. The
        // next different position of a real drag takes over immediately.
        if target == destination,departing != nil {return}
        departing?.cancel()
        departing = nil
        destination = nil
        guard instant,animate,!down,!pressed,let start=position ?? dock,
              screen.frame.contains(start) else {move(target,in:window);return}
        let duration=CursorFlight.departureSeconds(from:start,to:target,fast:fast)
        guard duration>0 else {move(target,in:window);return}
        let dt = 1.0/Double(min(120,max(60,screen.maximumFramesPerSecond)))
        let began = CACurrentMediaTime()
        move(start,in:window)
        destination=target
        departing=Task { [weak self,weak window] in
            while !Task.isCancelled {
                let elapsed = CACurrentMediaTime()-began
                if elapsed<duration {
                    do { try await Task.sleep(for:.seconds(min(dt,duration-elapsed)),tolerance:.zero) }
                    catch {return}
                }
                guard !Task.isCancelled,let self,let window,destination == target else {return}
                let t = min(1,(CACurrentMediaTime()-began)/duration)
                move(CursorFlight.departure(from:start,to:target,fraction:t),in:window)
                if t>=1 {destination=nil;departing=nil;return}
            }
        }
    }
    func show(_ pixel:CGPoint, angle:Double, pressed down:Bool, screen:NSScreen, space:PictureSpace,
              instant:Bool = false,fast:Bool = false) {
        lastActivity = CACurrentMediaTime()
        if returning || down {
            retract?.cancel()
            retract = nil
        }
        let point = Self.anchor(pixel,space:space,screen:screen.frame)
        let w = surface(screen:screen)
        let launch = !w.isVisible || returning
        returning = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.contentsScale = screen.backingScaleFactor
        if launch || angle != lastAngle {
            body.setAffineTransform(.init(rotationAngle: -angle * .pi / 180))
            lastAngle = angle
        }
        CATransaction.commit()
        place(point,in:w,screen:screen,instant:instant,fast:fast,down:down)
        if launch {
            w.alphaValue = 1
            w.orderFrontRegardless()
            if animate {
                let bloom = CABasicAnimation(keyPath:"transform.scale")
                bloom.fromValue = 0.4
                bloom.toValue = 1
                bloom.duration = 0.082
                bloom.timingFunction = CAMediaTimingFunction(name:.easeOut)
                mark.add(bloom,forKey:"depart")
            }
        }
        if down != pressed {
            if down { press() } else { release() }
        }
        if !down && retract == nil { rest() }
    }
    private func shape(_ contact:Bool, duration:Double) {
        let path = CursorFlight.outline(contact:contact)
        let from = mark.presentation()?.path ?? mark.path
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.path = path
        CATransaction.commit()
        if animate {
            let morph = CABasicAnimation(keyPath:"path")
            morph.fromValue = from
            morph.toValue = path
            morph.duration = duration
            morph.timingFunction = CAMediaTimingFunction(controlPoints:0.18,0.73,0.24,1)
            mark.add(morph,forKey:"contact")
            if !contact {
                let stretch = CAKeyframeAnimation(keyPath:"transform.scale")
                stretch.values = [1,1,CursorFlight.rebound,0.986,1]
                stretch.keyTimes = [0,0.22,0.53,0.84,1]
                stretch.duration = 0.46
                stretch.calculationMode = .cubic
                mark.add(stretch,forKey:"rebound")
            }
        } else { mark.removeAnimation(forKey:"contact"); mark.removeAnimation(forKey:"rebound") }
    }
    private func press() {
        lift?.cancel()
        pressed = true
        contactTime = CACurrentMediaTime()
        lastActivity = contactTime
        mark.removeAnimation(forKey:"rebound")
        shape(true,duration:CursorFlight.compression)
    }
    private func release() {
        pressed = false
        lift?.cancel()
        if !animate { shape(false,duration:0);return }
        // Let even a very fast AX action show a contact frame. This clock
        // never delays the actual release, the model or the next command.
        let delay = max(0,CursorFlight.minimumContact-(CACurrentMediaTime()-contactTime))
        lift = Task { [weak self] in
            do {try await Task.sleep(for:.seconds(delay))} catch {return}
            guard let self,!pressed else {return}
            shape(false,duration:CursorFlight.recovery)
            lift = nil
        }
    }
    func acknowledgePress() {
        guard isVisible,!pressed else {return}
        press()
        release()
    }
    func rest(after seconds:Double = CursorFlight.idleSeconds) {
        guard isVisible,!returning,!pressed else {return}
        if seconds == CursorFlight.idleSeconds, retract != nil {return}
        retract?.cancel()
        retract = Task { [weak self] in
            // One sleeper per flight, regardless of refresh rate. Without
            // another pointer action even a long keyboard task goes idle.
            while let time = self?.lastActivity {
                let remaining = seconds - (CACurrentMediaTime()-time)
                if remaining <= 0 {break}
                do {try await Task.sleep(for:.seconds(remaining))} catch {return}
            }
            guard !Task.isCancelled,let self,!pressed,let w = panel,let start = position else {return}
            departing?.cancel()
            departing = nil
            destination = nil
            guard animate,let target = ShortcutPanel.cursorHome ?? dock else { hide();return }
            returning = true
            let startTime = CACurrentMediaTime()
            let baseline = w.alphaValue
            let dt = 1.0/Double(min(120,max(60,w.screen?.maximumFramesPerSecond ?? 60)))
            while !Task.isCancelled {
                let t = min(1,(CACurrentMediaTime()-startTime)/CursorFlight.returnSeconds)
                move(CursorFlight.returning(from:start,to:target,fraction:t),in:w)
                w.alphaValue = baseline * min(1,(1-t)*4)
                if t >= 1 {hide();return}
                do {try await Task.sleep(for:.seconds(dt),tolerance:.zero)} catch {return}
            }
        }
    }
    func hide() {
        departing?.cancel()
        departing = nil
        destination = nil
        lift?.cancel()
        lift = nil
        retract?.cancel()
        retract = nil
        panel?.orderOut(nil)
        mark.removeAllAnimations()
        position = nil
        returning = false
        pressed = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.path = CursorFlight.outline(contact:false)
        CATransaction.commit()
    }
    isolated deinit { hide() }
}
