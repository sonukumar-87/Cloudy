#if SWIFT_PACKAGE
import AppKit
import Testing
@testable import AssistantControl
@testable import DesktopAssistant

/// Real AppKit/Quartz event construction with an in-memory destination.
/// The two signed native targets cover the separate cross-process path.
@MainActor struct IndependentPointerTests {
    private let front = PointerWindow(pid:42,number:980,bounds:CGRect(x:-500,y:110,width:460,height:290))
    private let menu = PointerWindow(pid:42,number:982,bounds:CGRect(x:-480,y:117,width:180,height:115))

    private func row(_ value:PointerWindow,layer:Int=0,alpha:Double=1) -> [String:Any] {
        [kCGWindowOwnerPID as String:NSNumber(value:value.pid),
         kCGWindowNumber as String:NSNumber(value:value.number),
         kCGWindowLayer as String:NSNumber(value:layer),
         kCGWindowAlpha as String:NSNumber(value:alpha),
         kCGWindowBounds as String:value.bounds.dictionaryRepresentation]
    }
    @Test func topWindowInObservedProcessWinsAndCoordinatesSurviveNegativeOrigins() {
        let point = CGPoint(x:-450,y:177)
        let other = PointerWindow(pid:43,number:7,bounds:menu.bounds)
        let windows = [row(other),row(menu,alpha:0),row(menu,layer:-1),row(menu,layer:1),row(front)]
        #expect(PointerWindow.front(at:point,pid:42,windows:windows) == menu)
        #expect(PointerWindow.front(at:point,pid:89,windows:windows) == nil)
        #expect(PointerWindow.front(at:.zero,pid:42,windows:windows) == nil)
        #expect(front.localEventLocation(point,primaryHeight:1000) == CGPoint(x:50,y:933))
        #expect(menu.localEventLocation(point,primaryHeight:1000) == CGPoint(x:30,y:940))
    }
    @Test func pressDragReleaseKeepsTheOriginalDestinationAndDoesNotWarp() throws {
        var output:[(CGEvent,pid_t)] = []
        var windows = [front,front,menu]
        let device = PointerDelivery(windowAt:{_,_ in windows.isEmpty ? nil : windows.removeFirst()},
                                     deliver:{ output.append(($0,$1)) })
        let p = CGPoint(x:-450,y:177)
        func send(_ type: CGEventType, _ action:DesktopEvent, at location:CGPoint) throws {
            let e = try #require(CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:.zero,mouseButton:.left))
            e.flags = [.maskAlternate]
            e.setIntegerValueField(.eventSourceUserData,value:6553)
            try device.send(e,action:action,to:42,at:location)
        }
        let up = DesktopEvent.button(.left,down:false,count:1)
        try send(.mouseMoved,.move(nil),at:p)
        try send(.leftMouseDown,.button(.left,down:true,count:1),at:p)
        try send(.leftMouseDragged,.move(.left),at:.init(x:-443,y:185))
        try send(.leftMouseUp,up,at:.init(x:-443,y:185))
        try send(.mouseMoved,.move(nil),at:p)
        #expect(throws: DesktopInputFailure.held) {try send(.leftMouseUp,up,at:p)}
        #expect(output.map{$0.0.getIntegerValueField(.mouseEventWindowUnderMousePointer)} == [980,980,980,980,982])
        #expect(output.allSatisfy { $0.1 == 42 && $0.0.getIntegerValueField(.eventSourceUserData) == 6553 })
        #expect(output.allSatisfy{$0.0.flags.contains(.maskAlternate)})
        #expect(output[0].0.location == p)
        #expect(output[2].0.getIntegerValueField(.mouseEventDeltaX) == 7)
        #expect(output[2].0.getIntegerValueField(.mouseEventDeltaY) == 8)
        #expect(windows.isEmpty)
    }
    @Test func missedHoverThenResolvedClickBindsBothHalvesToOneWindow() throws {
        var windows: [PointerWindow?] = [nil, nil, menu, front]
        var delivered: [Int64] = []
        let device = PointerDelivery(windowAt: { _, _ in windows.removeFirst() },
                                     deliver: { event, pid in
            #expect(pid == 42)
            delivered.append(event.getIntegerValueField(.mouseEventWindowUnderMousePointer))
        })
        let p = CGPoint(x: -450, y: 177)
        func event(_ type: CGEventType) throws -> CGEvent {
            try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left))
        }
        try device.send(event(.mouseMoved), action: .move(nil), to: 42, at: p)
        #expect(throws: DesktopInputFailure.pointerWindow) { _ = try device.buttonTarget(at: p, pid: 42) }
        #expect(delivered.isEmpty)
        let target = try device.buttonTarget(at: p, pid: 42)
        try device.send(event(.leftMouseDown), action: .button(.left, down: true, count: 1), to: 42, at: p, downTarget: target)
        try device.send(event(.leftMouseUp), action: .button(.left, down: false, count: 1), to: 42, at: p)
        #expect(delivered == [982, 982] && windows == [front])
        #expect(throws: DesktopInputFailure.pointerWindow) { _ = try device.buttonTarget(at: p, pid: 43) }
        #expect(delivered.count == 2)
    }
    @Test func absentWindowNeverRedirectsToGlobalMouse() throws {
        var sent = false
        let device = PointerDelivery(windowAt:{_,_ in nil},deliver:{_,_ in sent=true})
        let e = try #require(CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:.zero,mouseButton:.left))
        #expect(throws:DesktopInputFailure.pointerWindow) {
            try device.send(e,action:.button(.left,down:true,count:1),to:42,at:.zero)
        }
        #expect(throws:DesktopInputFailure.held) { try device.send(e,action:.move(.left),to:42,at:.zero) }
        #expect(!sent)
    }
    @Test func appKitAndPictureAreInverseOnScaledAdjacentMonitors() {
        for bounds in [CGRect(x:-1680,y:320,width:1680,height:1050),CGRect(x:115,y:-2160,width:3840,height:2160)] {
            let space = PictureSpace(displayID:7,bounds:bounds,size:.init(width:1024,height:633))
            let screen = CGRect(x:bounds.minX,y:1080-bounds.maxY,width:bounds.width,height:bounds.height)
            for point in [CGPoint.zero,CGPoint(x:1023,y:632),CGPoint(x:124.25,y:68.9)] {
                let projected = CursorFlight.appKit(point,space:space,screen:screen)
                let back = CursorFlight.picture(projected,space:space,screen:screen)
                #expect(abs(point.x-back.x)<0.00001 && abs(point.y-back.y)<0.00001)
            }
        }
    }
    @Test func gestureTurnsAwayFromTheOuterBadgeRimWithoutMovingTheHotspot() throws {
        let bounds=CGRect(x:-400,y:80,width:300,height:220)
        let tip=CGPoint(x:-250.25,y:190.75)
        // The old 30-point square missed this sliver of the 22 + 10 point badge.
        let rim=CGRect(x:tip.x+31,y:tip.y+21,width:1,height:2)
        let mark=try #require(WindowGesture.placement(at:tip,destination:tip,in:bounds,avoiding:[rim],displays:[bounds]))
        #expect(mark.anchor == tip)
        #expect(mark.direction == CGPoint(x:-1,y:1))
        #expect(WindowGesture.appKit(mark.anchor,display:bounds,screen:bounds) == CGPoint(x:-250.25,y:189.25))
    }

    @Test func gestureDocksWhenAllFourBadgesAreBlockedAndReturnsToTheSamePoint() throws {
        let box=CGRect(x:0,y:0,width:200,height:200)
        let tip=CGPoint(x:100,y:100)
        let covers=[CGRect(x:68,y:77,width:1,height:46),CGRect(x:131,y:77,width:1,height:46)]
        let docked=try #require(WindowGesture.placement(at:tip,destination:tip,in:box,avoiding:covers,displays:[box]))
        #expect(docked.direction == nil && !docked.allowsPulse)
        let badge=CGRect(x:docked.anchor.x-10,y:docked.anchor.y-10,width:20,height:20)
        #expect(box.contains(badge) && !covers.contains(where:{$0.intersects(badge)}))
        let restored=try #require(WindowGesture.placement(at:tip,destination:tip,in:box,avoiding:[],displays:[box]))
        #expect(restored.anchor == tip && restored.direction != nil && restored.allowsPulse)
    }

    @Test func gestureHidesInSliversAndNeverStraddlesDisplays() throws {
        let box=CGRect(x:0,y:0,width:160,height:160)
        let tip=CGPoint(x:15,y:80)
        let strip=CGRect(x:0,y:0,width:31,height:160)
        let cover=CGRect(x:31,y:0,width:129,height:160)
        #expect(WindowGesture.placement(at:tip,destination:tip,in:strip,avoiding:[],displays:[box]) == nil)
        #expect(WindowGesture.placement(at:tip,destination:tip,in:box,avoiding:[cover],displays:[box]) == nil)
        #expect(WindowGesture.placement(at:tip,destination:tip,in:box,avoiding:[],displays:[strip]) == nil)
        let split=[strip,strip.offsetBy(dx:31,dy:0)]
        #expect(WindowGesture.placement(at:tip,destination:tip,in:box,avoiding:[],displays:split) == nil)
        let small=CGRect(x:0,y:0,width:48,height:48)
        let center=CGPoint(x:24,y:24)
        let compact=try #require(WindowGesture.placement(at:center,destination:center,in:small,avoiding:[],displays:[box]))
        #expect(compact.direction == nil && !compact.allowsPulse)
    }

    @Test func gestureSuppressesObscuredPulseAndSkipsTravelForReducedMotion() throws {
        let box=CGRect(x:0,y:0,width:200,height:180)
        let start=CGPoint(x:45,y:50),tip=CGPoint(x:120,y:90)
        let cover=CGRect(x:98,y:88,width:2,height:4)
        let mark=try #require(WindowGesture.placement(at:tip,destination:tip,in:box,avoiding:[cover],displays:[box]))
        #expect(mark.anchor == tip && mark.direction != nil && !mark.allowsPulse)
        let hiddenTarget=try #require(WindowGesture.placement(at:start,destination:tip,in:box,
            avoiding:[CGRect(x:119,y:89,width:2,height:2)],displays:[box]))
        #expect(hiddenTarget.direction == nil && !hiddenTarget.allowsPulse)
        #expect(WindowGesture.travelSeconds(from:start,to:tip,reduced:true) == 0)
        #expect(WindowGesture.travelSeconds(from:start,to:tip,reduced:false) > 0)
    }
    @Test func sameCurveTopologyAndOpticalSizeAtBothEnds() {
        let arrow = CursorFlight.outline(contact:false), dot = CursorFlight.outline(contact:true)
        func elements(_ p:CGPath)->[CGPathElementType] {
            var e:[CGPathElementType]=[]
            p.applyWithBlock { e.append($0.pointee.type) }
            return e
        }
        #expect(elements(arrow) == elements(dot))
        #expect(abs(arrow.boundingBoxOfPath.width+1.2-CursorFlight.diameter)<1)
        #expect(abs(arrow.boundingBoxOfPath.height+1.2-CursorFlight.diameter)<1)
        #expect(abs(dot.boundingBoxOfPath.width+1.2-CursorFlight.contact)<0.2)
        #expect(dot.boundingBoxOfPath.midX.magnitude<0.000001)
        #expect(dot.boundingBoxOfPath.midY.magnitude<0.000001)
        #expect(CursorFlight.idleSeconds == 60)
        #expect(CursorFlight.minimumContact + CursorFlight.recovery < 0.5)
    }
    @Test func onlyChromiumBrowsersUseTheirWebContentsActivation() {
        #expect(WindowAccessibilitySession.requestsBrowserPages("com.google.Chrome"))
        #expect(WindowAccessibilitySession.requestsBrowserPages("org.chromium.Chromium"))
        for id in [nil,"com.apple.Safari","com.github.Electron","com.google.Chrome.helper","local.desktopassistant.app"] {
            #expect(!WindowAccessibilitySession.requestsBrowserPages(id))
        }
        #expect(WindowAccessibilitySession.attached(.success,browser:false))
        #expect(WindowAccessibilitySession.attached(.notImplemented,browser:true))
        #expect(!WindowAccessibilitySession.attached(.notImplemented,browser:false))
        #expect(!WindowAccessibilitySession.attached(.cannotComplete,browser:true))
    }
    @Test func aNestedBrowserObservationCannotDisableAnotherSessionsPageTree() {
        let requests=WindowAccessibilitySession.Requests()
        var writes=[pid_t](),releases=[pid_t]()
        let attach:(pid_t)->WindowAccessibilitySession.Attachment = { pid in
            requests.acquire(pid) { process in
                writes.append(process)
                return .enabled {releases.append(process)}
            }
        }
        let task=WindowAccessibilitySession(request:attach)
        let observation=WindowAccessibilitySession(request:attach)
        #expect(task.select(84))
        #expect(observation.select(84))
        observation.finish()
        #expect(writes==[84] && releases.isEmpty)
        #expect(observation.select(84))
        #expect(task.select(85))
        #expect(writes==[84,85] && releases.isEmpty)
        task.finish()
        observation.finish()
        #expect(releases==[85,84])
    }
    @Test func restoresOnlyTheAccessibilitySupportThisSessionRequested() {
        var seen=[Int32](),restored=[Int32]()
        let scope=WindowAccessibilitySession(request:{ pid in
            seen.append(pid)
            if pid==31 {return .alreadyEnabled}
            return .enabled {restored.append(pid)}
        })
        #expect(!scope.select(31))
        #expect(!scope.select(31))
        #expect(scope.select(32))
        #expect(!scope.select(32))
        #expect(scope.select(33))
        #expect(restored == [32])
        scope.finish()
        scope.finish()
        #expect(seen == [31,32,33] && restored == [32,33])
    }
    @Test func busyWindowRetriesAndPendingRetryCannotReenableAPreviousTarget() async throws {
        var requested=[pid_t](),released=[pid_t]()
        let scope=WindowAccessibilitySession(request:{pid in
            requested.append(pid)
            if requested.filter({$0 == pid}).count == 1 {return .busy}
            return .enabled {released.append(pid)}
        },isCurrent:{_ in true})
        #expect(!scope.select(41))
        #expect(!scope.select(42))
        #expect(requested == [41,42])
        for _ in 0..<50 where requested.count < 3 {try await Task.sleep(for:.milliseconds(20))}
        scope.finish()
        #expect(requested == [41,42,42] && released == [42])
    }
    @Test func delayedBrowserReadinessAttachesOnceAndReleasesOnce() async throws {
        var attempts=0,finished=0
        let scope=WindowAccessibilitySession(request:{_ in
            attempts+=1
            if attempts<4 {return .busy}
            return .enabled {finished+=1}
        },isCurrent:{_ in true})
        #expect(!scope.select(922))
        for _ in 0..<110 where attempts<4 {try await Task.sleep(for:.milliseconds(20))}
        #expect(attempts==4 && finished==0)
        #expect(!scope.select(922))
        scope.finish()
        scope.finish()
        #expect(finished==1)
    }
    @Test func sliderDragRequiresTheSameTrackAndTheCurrentKnob() throws {
        let bounds=CGRect(x:-100,y:60,width:220,height:20)
        let left=CGPoint(x:-90,y:70),right=CGPoint(x:110,y:70)
        let start=RangeAdjustment(bounds:bounds,minimum:50,maximum:80,current:50)
        let reverse=RangeAdjustment(bounds:bounds,minimum:50,maximum:80,current:80)
        #expect(start.proposed(from:left,to:right)==80)
        #expect(reverse.proposed(from:left,to:right)==50)
        #expect(start.proposed(from:left,to:.init(x:10,y:70))==65)
        #expect(start.proposed(from:.init(x:10,y:70),to:left)==nil)
        #expect(start.proposed(from:left,to:.init(x:0,y:120))==nil)
        #expect(RangeAdjustment(bounds:bounds,minimum:1,maximum:1,current:1).proposed(from:left,to:right)==nil)
    }
    @Test func instantDepartureHasASeparateShortVisualClock() {
        let from=CGPoint(x:500,y:680), to=CGPoint(x:120,y:188)
        let normal=CursorFlight.departureSeconds(from:from,to:to,fast:false)
        let fast=CursorFlight.departureSeconds(from:from,to:to,fast:true)
        #expect(normal > 0.05 && normal < 0.07 && fast < normal)
        #expect(CursorFlight.departureSeconds(from:from,to:from,fast:false)==0)
        let path=(0...7).map {CursorFlight.departure(from:from,to:to,fraction:Double($0)/7)}
        #expect(path.first==from && path.last==to)
        #expect(zip(path,path.dropFirst()).allSatisfy {$0.x > $1.x && $0.y > $1.y})
        #expect(from.x-path[1].x < path[3].x-path[4].x)
    }
    @Test func keyboardHoldsIgnoreTheParkedPointerLocation() throws {
        for (line,isPointer) in [("hold command",false),("hold key left",false),("hold left",true),
                                 ("hold right",true),("hold middle",true),("hold shift",false)] {
            var stream = CommandStream()
            try stream.append(line+"\nrelease")
            let batch=try stream.finish(size:CGSize(width:500,height:300),pointer:.zero)
            #expect(AgentPolicy.targetsPointer(batch[0]) == isPointer)
        }
    }
    @Test func returnStartsAndEndsAtExactCoordinatesWithoutALateralJump() {
        let start = CGPoint(x:-340,y:125), end = CGPoint(x:418,y:601)
        let path = (0...120).map { CursorFlight.returning(from:start,to:end,fraction:Double($0)/120) }
        #expect(path.first == start && path.last == end)
        #expect(zip(path,path.dropFirst()).allSatisfy { $1.x >= $0.x && $1.x-$0.x<10 })
        #expect(path[60].y>(start.y+end.y)/2)
    }
}
#endif
