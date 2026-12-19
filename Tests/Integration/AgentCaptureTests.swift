#if SWIFT_PACKAGE
import AppKit
import Testing
import AssistantScreenText
import AssistantControl
@testable import DesktopAssistant

struct AgentCaptureTests {
    @MainActor @Test func preparationCountsTimeQueuedOnMainActorTowardsSettling() async throws {
        for (delay,queued,remaining) in [(35,0,35),(35,20,15),(17,17,0),(17,40,0),(0,0,0)] {
            let world = SimulatedDesktop()
            let requested = ContinuousClock.Instant.now
            var now = requested
            var waits = [Duration]()
            let pending = AgentCapture.schedule(after:.milliseconds(delay),now:{now},sleepUntil:{ deadline in
                waits.append(now.duration(to:deadline))
                now = deadline
            },sample:world.observe)
            // No suspension yet, so the queued main-actor task hasn't started.
            now = requested.advanced(by:.milliseconds(queued))
            _ = try await pending.value
            let expected:[Duration] = remaining == 0 ? [] : [.milliseconds(remaining)]
            #expect(waits == expected)
            #expect(world.frames == 1)
        }
    }

    @MainActor @Test func cancelledPreparationDoesNotSampleAfterDeadline() async throws {
        let world = SimulatedDesktop()
        var now = ContinuousClock.Instant.now
        let pending = AgentCapture.schedule(after:.milliseconds(17),now:{now},sleepUntil:{ _ in
            Issue.record("Cancelled preparation slept")
        },sample:world.observe)
        now = now.advanced(by:.milliseconds(40))
        pending.cancel()
        do { _ = try await pending.value; Issue.record("Cancelled preparation returned") } catch is CancellationError {}
        #expect(world.frames == 0)
    }

    @MainActor @Test func prefetchIsValidatedOnceAtConsumptionAndExpiredFramesAreReplaced() async throws {
        for (start,finish,stale,expected) in [(1.1,1.1,false,[1]),(1.1,1.3,false,[1,2]),
                                             (1.3,1.3,false,[2]),(0.9,0.9,false,[2]),(1.1,1.1,true,[1,2])] {
            let world = SimulatedDesktop()
            let early = try await world.observe()
            var now = start
            var validated = [Int]()
            let value = try await AgentCapture.consume(Task { early },now:{now},sample:world.observe) { frame in
                validated.append(Int(frame.time))
                now = finish
                if frame.time == 1 && stale {throw AgentFailure.stale}
            }
            #expect(validated == expected && world.frames == expected.last)
            #expect(Int(value.time) == expected.last)
        }
    }

    @MainActor @Test func sensitiveOrCancelledPreparationCannotSilentlyRecapture() async throws {
        let world = SimulatedDesktop()
        let early = try await world.observe()
        for failure in [AgentFailure.privateInput,.permissions,.interrupted] {
            do {
                _ = try await AgentCapture.consume(Task {early},now:{1},sample:world.observe) {_ in throw failure}
                Issue.record("A protected observation was accepted")
            } catch { #expect(error as? AgentFailure == failure) }
        }
        do {
            _ = try await AgentCapture.consume(Task {throw WindowReader.Failure.sensitive},now:{1},sample:world.observe) {_ in}
            Issue.record("Protected focus reached the caller")
        } catch WindowReader.Failure.sensitive {}
        let pending = Task<AgentFrame,Error> {
            try await Task.sleep(for:.seconds(3))
            return early
        }
        let observer = Task {
            try await AgentCapture.consume(pending,now:{1},sample:world.observe) {_ in}
        }
        await Task.yield()
        observer.cancel()
        do { _ = try await observer.value; Issue.record("Cancelled sample returned") } catch is CancellationError {}
        #expect(pending.isCancelled)
        pending.cancel()
        #expect(world.frames == 1)
    }

    @Test func mixedDisplayMapping() {
        for rect in [CGRect(x:0,y:0,width:1440,height:900),CGRect(x:-2048,y:220,width:2048,height:1152),
                     CGRect(x:260,y:-1080,width:1920,height:1080)] {
            for scale in [0.75,1,2] {
                let space = PictureSpace(displayID:3,bounds:rect,size:CGSize(width:rect.width*scale,height:rect.height*scale))
                for point in [rect.origin,CGPoint(x:rect.midX,y:rect.midY),CGPoint(x:rect.maxX-1,y:rect.maxY-1)] {
                    let pixel = space.picture(point)
                    #expect(space.contains(pixel))
                    let round = space.global(pixel)
                    #expect(abs(round.x-point.x) < 0.001 && abs(round.y-point.y) < 0.001)
                }
                #expect(!space.contains(.init(x:space.size.width,y:0)))
            }
        }
    }
    @Test func activeWindowWinsOverPointer() {
        let rects = [CGRect(x:-1280,y:0,width:1280,height:900),CGRect(x:0,y:0,width:1440,height:900)]
        #expect(AgentFrame.activeDisplay(rects,window:CGRect(x:-900,y:10,width:980,height:800),mouse:.zero) == 0)
        #expect(AgentFrame.activeDisplay(rects,window:nil,mouse:.zero) == 1)
    }
    @MainActor @Test func offscreenWindowCannotSelectThePointersDisplay() throws {
        let main = CGRect(x:0,y:0,width:1440,height:900)
        let left = CGRect(x:-1280,y:200,width:1280,height:800)
        let mouse = CGPoint(x:90,y:80)
        func select(_ bounds:CGRect?,window:Int = 7,at point:CGPoint) throws -> Int {
            let lease = FocusLease(pid:42,window:window,bounds:bounds,focus:3)
            return try AgentCapture.captureDisplay([(11,left),(22,main)],lease:lease,mouse:point,
                                                   previous:22,locked:false)
        }
        let outside:[CGRect?] = [
            CGRect(x:1600,y:100,width:800,height:500), // removed right display
            CGRect(x:-900,y:0,width:800,height:200),  // touches the edge above left
            CGRect(x:-120,y:-120,width:120,height:120), // corner only
            .zero, nil
        ]
        for bounds in outside {
            #expect(throws:AgentFailure.stale) { _ = try select(bounds,at:mouse) }
        }
        #expect(try select(nil,window:0,at:mouse) == 1)
        #expect(throws:AgentFailure.noImage) { _ = try select(nil,window:0,at:CGPoint(x:-100,y:10)) }
        #expect(try select(CGRect(x:-900,y:1,width:800,height:200),at:mouse) == 0)
    }
    @MainActor @Test func movedWindowFollowsVisibleAreaAndKeepsTheDisplayLockByID() throws {
        let top = CGRect(x:0,y:-800,width:1000,height:800)
        let main = CGRect(x:0,y:0,width:1440,height:900)
        let split = CGRect(x:50,y:-150,width:600,height:300)
        func select(_ bounds:CGRect,locked:Bool) throws -> Int {
            let lease = FocusLease(pid:42,window:7,bounds:bounds,focus:3)
            return try AgentCapture.captureDisplay([(81,top),(12,main)],lease:lease,
                mouse:CGPoint(x:70,y:-40),previous:12,locked:locked)
        }
        #expect(try select(split,locked:true) == 1)
        let moved = split.offsetBy(dx:0,dy:-1)
        #expect(try select(moved,locked:false) == 0)
        #expect(throws:AgentFailure.stale) { _ = try select(moved,locked:true) }
        #expect(try select(main,locked:true) == 1)
    }
    @Test func equalDisplaySplitRetainsTheChosenScreenOnlyWhileTied() {
        let left=CGRect(x:-1000,y:0,width:1000,height:850), right=CGRect(x:0,y:0,width:1000,height:850)
        let split=CGRect(x:-100,y:60,width:200,height:280), mouse=CGPoint(x:40,y:180)
        let screens=[left,right]
        #expect(AgentFrame.activeDisplay(screens,window:split,mouse:mouse) == 1)
        #expect(AgentFrame.activeDisplay(screens,window:split,mouse:mouse,keeping:0) == 0)
        #expect(AgentFrame.activeDisplay(screens,window:split.offsetBy(dx:3,dy:0),mouse:mouse,keeping:0) == 1)
        #expect(AgentFrame.activeDisplay(screens,window:split,mouse:mouse,keeping:2) == 1)
        #expect(AgentFrame.activeDisplay(screens,window:nil,mouse:mouse,keeping:0) == 1)
    }
    @Test func briefScreenTextKeepsOriginalNumbersForSelectedAndFocusedRows() {
        let box = CGRect(x:0,y:0,width:1024,height:640)
        let lease = FocusLease(pid:3,window:7,bounds:box,focus:8)
        var rows = (0..<180).map { n in
            WindowText.Node(path:String(n),role:"AXLink",label:"Long menu row number "+String(n),state:"AXPress",bounds:box)
        }
        rows.append(.init(path:"a",role:"AXButton",label:"Chosen",state:"selected",bounds:box))
        rows.append(.init(path:"b",role:"AXTextField",label:"Edited",state:"focused",bounds:box))
        let ax = WindowText(lease:lease,nodes:rows,partial:false)
        let text = ax.render(bounds:box,pixels:box.size,limit:3200,compact:true)
        #expect(text.utf8.count <= 3200)
        #expect(text.contains("#181 AXButton") && text.contains("#182 AXTextField"))
        #expect(!text.contains(" path "))
    }
    @Test func snapshotsClipDeduplicateAndTrackChanges() {
        let lease = FocusLease(pid:51,window:9,bounds:nil,focus:8)
        let box = CGRect(x:-900,y:200,width:100,height:50)
        let old = WindowText(lease:lease,nodes:[.init(path:"1",role:"AXButton",label:"A",state:"focused",bounds:box)],partial:false)
        let new = WindowText(lease:lease,nodes:[.init(path:"1",role:"AXButton",label:"B\nfinish",state:"focused",bounds:box),
            .init(path:"1.1",role:"AXGroup",label:"offscreen",state:"",bounds:CGRect(x:100,y:50,width:200,height:50))],partial:false)
        let text = new.render(bounds:CGRect(x:-1000,y:0,width:1000,height:800),pixels:CGSize(width:2000,height:1600))
        #expect(text.contains("[200,400,400,500]"))
        #expect(!text.contains("offscreen") && !text.contains("\nfinish"))
        #expect(new.changes(since:old) == "~1 +1.1")
        #expect(old.changes(since:new) == "~1 -1.1")
        #expect(new.render(bounds:box,pixels:box.size,limit:8).isEmpty)
    }
}
#endif
