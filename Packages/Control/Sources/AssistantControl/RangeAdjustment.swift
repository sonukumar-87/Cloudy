import AppKit
import ApplicationServices

/// A slider track can accept a click at the destination of a thumb drag.
/// This gives hosts that consult hardware button state one real control
/// action. We never post both a speculative drag and a corrective click.
/// Arbitrary web surfaces never take this route.
struct RangeAdjustment {
    let bounds:CGRect
    let minimum:Double, maximum:Double, current:Double
    func proposed(from origin:CGPoint,to target:CGPoint) -> Double? {
        guard bounds.width >= 3*bounds.height,bounds.height>=4,
              bounds.contains(origin),bounds.contains(target),
              minimum.isFinite,maximum.isFinite,current.isFinite,
              maximum>minimum,(maximum-minimum).isFinite,(minimum...maximum).contains(current)
        else {return nil}
        // Identify a knob drag, not a gesture across a track or a scroll bar.
        let inset = min(bounds.height/2,10)
        let length = bounds.width-2*inset
        func fraction(_ x:CGFloat)->CGFloat {min(1,max(0,(x-bounds.minX-inset)/length))}
        let thumb = (current-minimum)/(maximum-minimum)
        let p = fraction(origin.x), q = fraction(target.x)
        let normal = abs(thumb-p), reversed = abs((1-thumb)-p)
        guard min(normal,reversed)*length <= max(7,inset+2) else {return nil}
        let next = reversed+0.03 < normal ? 1-q : q
        return minimum+next*(maximum-minimum)
    }

    @MainActor static func prepare(pid:pid_t,from start:CGPoint,to end:CGPoint) -> SliderRecheck? {
        guard abs(end.x-start.x)>=2 else {return nil}
        let app=AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.08)
        func attribute(_ item:AXUIElement,_ key:String)->CFTypeRef? {
            var value:CFTypeRef?
            guard AXUIElementCopyAttributeValue(item,key as CFString,&value) == .success else {return nil}
            return value
        }
        func numeric(_ item:AXUIElement,_ key:String)->Double? {
            (attribute(item,key) as? NSNumber)?.doubleValue
        }
        func box(_ item:AXUIElement)->CGRect? {
            guard let av=attribute(item,kAXPositionAttribute),CFGetTypeID(av)==AXValueGetTypeID(),
                  let sv=attribute(item,kAXSizeAttribute),CFGetTypeID(sv)==AXValueGetTypeID() else {return nil}
            var position=CGPoint.zero,size=CGSize.zero
            guard AXValueGetValue(av as! AXValue,.cgPoint,&position),AXValueGetValue(sv as! AXValue,.cgSize,&size)
            else {return nil}
            return CGRect(origin:position,size:size)
        }
        func hit(_ point:CGPoint)->AXUIElement? {
            var element:AXUIElement?
            guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&element) == .success,
                  var item=element else {return nil}
            for _ in 0..<3 {
                guard let role=attribute(item,kAXRoleAttribute) as? String else {return nil}
                if role==kAXSliderRole {return item}
                guard role=="AXValueIndicator" || role=="AXHandle" || role=="AXIncrementor",
                      let parent=attribute(item,kAXParentAttribute),CFGetTypeID(parent)==AXUIElementGetTypeID() else {return nil}
                item=parent as! AXUIElement
            }
            return nil
        }
        var writable:DarwinBoolean=false
        guard let item=hit(start),let destination=hit(end),CFEqual(item,destination),
              let bounds=box(item),attribute(item,kAXEnabledAttribute) as? Bool != false,
              AXUIElementIsAttributeSettable(item,kAXValueAttribute as CFString,&writable) == .success,writable.boolValue,
              let minValue=numeric(item,kAXMinValueAttribute),let maxValue=numeric(item,kAXMaxValueAttribute),
              let current=numeric(item,kAXValueAttribute),
              Self(bounds:bounds,minimum:minValue,maximum:maxValue,current:current).proposed(from:start,to:end) != nil
        else {return nil}
        return {
            try Task.checkCancellation()
            guard DesktopFocus.target()?.processIdentifier==pid,
                  let fresh=hit(end),CFEqual(fresh,item),box(fresh)==bounds,
                  numeric(fresh,kAXValueAttribute)==current,
                  numeric(fresh,kAXMinValueAttribute)==minValue,numeric(fresh,kAXMaxValueAttribute)==maxValue
            else {throw DesktopInputFailure.focus}
        }
    }
}
