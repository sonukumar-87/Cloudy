#if SWIFT_PACKAGE
import AppKit
import QuartzCore
import Testing
@testable import AssistantControl
@testable import DesktopAssistant

/// Exercise the drawing layers without creating a window or touching preferences.
@MainActor struct PointerScaleTests {
    @Test func invalidAndOversizedPreferencesKeepThePanelBounded() {
        for value: CGFloat in [.nan, .infinity, -.infinity, -1, 0, 0.5] {
            let layout = CursorLayout(pointerScale:value)
            #expect(layout.pointerScale == 1)
            #expect(layout.frame(at:.zero) == CursorLayout.bounds)
        }
        #expect(CursorLayout(pointerScale:1.375).pointerScale == 1.375)
        #expect(CursorLayout(pointerScale:100).pointerScale == 4)
    }

    @Test func backingAndPointerChangesKeepTheRealHotspotAndContactAnimation() {
        let space = PictureSpace(displayID:3,bounds:CGRect(x:-1920,y:240,width:1920,height:1080),
                                 size:CGSize(width:960,height:540))
        let screen = CGRect(x:-1920,y:-240,width:1920,height:1080)
        let pixel = CGPoint(x:715.125,y:461.375)
        let anchor = AgentCursor.anchor(pixel,space:space,screen:screen)
        #expect(anchor == CGPoint(x:-489.75,y:-82.75))

        let root = CALayer(), body = CALayer(), mark = CAShapeLayer()
        body.bounds = CursorLayout.bounds
        mark.bounds = body.bounds
        root.addSublayer(body)
        body.addSublayer(mark)
        mark.path = CursorFlight.outline(contact:true)
        let press = CABasicAnimation(keyPath:"path")
        press.duration = CursorFlight.compression
        press.fromValue = CursorFlight.outline(contact:false)
        press.toValue = mark.path
        mark.add(press,forKey:"contact")
        let bounce = CABasicAnimation(keyPath:"transform.scale")
        bounce.fromValue = CursorFlight.rebound
        bounce.toValue = 1
        bounce.duration = CursorFlight.recovery
        mark.add(bounce,forKey:"rebound")

        for size in [CGFloat(1), 1.625, 4, 1] {
            let layout = CursorLayout(pointerScale:size)
            let frame = layout.frame(at:anchor)
            root.bounds = CGRect(origin:.zero,size:frame.size)
            for density in [CGFloat(1), 2, 1] {
                layout.apply(to:body,mark:mark,at:anchor,frame:frame,angle:90,backing:density)
                let local = mark.convert(CGPoint.zero,to:root)
                let actual = CGPoint(x:frame.minX+local.x,y:frame.minY+local.y)
                #expect(actual == anchor)
                #expect(CursorFlight.picture(actual,space:space,screen:screen) == pixel)
                #expect(body.contentsScale == density && mark.contentsScale == density)
                let unit = mark.convert(CGPoint(x:1,y:0),to:root)
                #expect(abs(unit.x-local.x) < 0.000001)
                #expect(abs(unit.y-local.y+size) < 0.000001)
                #expect(mark.animation(forKey:"contact") != nil)
                #expect(mark.animation(forKey:"rebound") != nil)
                #expect(mark.path?.boundingBoxOfPath == CursorFlight.outline(contact:true).boundingBoxOfPath)
            }
        }
    }

    @Test func enlargedRotatedReboundFitsThroughoutOutboundAndReturnFlights() {
        let left = CGPoint(x:-612.25,y:412.75), right = CGPoint(x:610.5,y:-137.25)
        let body = CALayer(), mark = CAShapeLayer()
        let arrow = CursorFlight.outline(contact:false).boundingBoxOfPath.insetBy(dx:-0.6,dy:-0.6)
        for step in 0...16 {
            let t = Double(step)/16
            let layout = CursorLayout(pointerScale:t < 0.5 ? 1.3 : 4)
            for p in [CursorFlight.departure(from:left,to:right,fraction:t),
                      CursorFlight.returning(from:right,to:left,fraction:t)] {
                let frame = layout.frame(at:p)
                let density: CGFloat = p.x < 0 ? 1 : 2
                layout.apply(to:body,mark:mark,at:p,frame:frame,angle:45,backing:density)
                let transform = body.affineTransform().scaledBy(x:CursorFlight.rebound,y:CursorFlight.rebound)
                let extent = arrow.applying(transform).offsetBy(dx:body.position.x,dy:body.position.y)
                #expect(CGRect(origin:.zero,size:frame.size).contains(extent))
                #expect(abs(frame.minX + body.position.x - p.x) < 0.0001)
                #expect(abs(frame.minY + body.position.y - p.y) < 0.0001)
                #expect(mark.contentsScale == density)
            }
        }
    }

    @Test func aDisplayHandoffRetargetsUntilDragOrReducedMotionTakesOver() {
        let p = CGPoint(x:-18,y:220), next = CGPoint(x:-45,y:228)
        for instant in [false,true] {
            #expect(CursorFlight.placement(to:p,destination:nil,crossing:true,
                                           instant:instant,held:false,animated:true) == .depart)
            #expect(CursorFlight.placement(to:p,destination:p,crossing:false,
                                           instant:instant,held:true,animated:true) == .continueFlight)
            #expect(CursorFlight.placement(to:next,destination:p,crossing:true,
                                           instant:instant,held:true,animated:true) == .direct)
            #expect(CursorFlight.placement(to:p,destination:p,crossing:true,
                                           instant:instant,held:false,animated:false) == .direct)
        }
        #expect(CursorFlight.placement(to:next,destination:p,crossing:false,
                                       instant:false,held:false,animated:true) == .continueFlight)
        #expect(CursorFlight.placement(to:next,destination:nil,crossing:false,
                                       instant:false,held:false,animated:true) == .direct)
    }
}
#endif
