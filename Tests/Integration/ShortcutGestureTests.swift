#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import AssistantShortcutKit
@testable import DesktopAssistant

/// Drive the Carbon/XPC boundaries without system registrations, monitors or speech.
@MainActor struct ShortcutGestureTests {
    private func makeController() -> ShortcutController {
        ShortcutController(plan:ShortcutPlan(open:.controlSpace,revision:8))
    }

    @Test func tapOpensOnceAndLateQualificationCannotStartTheNextHold() {
        let controller=makeController()
        var taps=[UInt64]()
        controller.reveal={taps.append($0)}
        controller.onTalkStart={Issue.record("Unexpected capture");return nil}
        controller.onTalkEnd={_ in Issue.record("Unexpected submission")}
        controller.opener(.down,sent:10)
        controller.opener(.down,sent:11)
        controller.opener(.up,sent:12)
        controller.opener(.down,sent:20)
        controller.qualifyHold(10)
        controller.opener(.up,sent:12)
        #expect(taps == [10])
        controller.opener(.up,sent:21)
        controller.opener(.up,sent:22)
        #expect(taps == [10,20] && controller.received == 2)
    }

    @Test func holdSubmitsOnlyOnItsReleaseAndIgnoresRepeat() {
        let controller=makeController()
        var events=[String]()
        controller.reveal={_ in events.append("tap")}
        controller.onTalkStart={events.append("start");return UUID()}
        controller.onTalkEnd={_ in events.append("end")}
        controller.opener(.up,sent:1)
        controller.opener(.down,sent:2)
        controller.qualifyHold(2)
        controller.qualifyHold(2)
        for repeatID in 3...30 {controller.opener(.down,sent:UInt64(repeatID))}
        #expect(events == ["start"])
        controller.opener(.up,sent:9_000_000_000)
        controller.opener(.up,sent:9_000_000_001)
        #expect(events == ["start","end"] && controller.received == 1)
    }

    @Test func retainedLaunchAndUnwiredOpenerStillRevealImmediately() {
        let controller=makeController()
        var taps=[UInt64]()
        controller.reveal={taps.append($0)}
        controller.opener(.down,sent:2)
        #expect(taps == [2])
        controller.opener(.up,sent:3)
        controller.onTalkStart={Issue.record("A launch is not a hold");return nil}
        controller.onTalkEnd={_ in Issue.record("No submission expected")}
        controller.perform(.reveal,sent:4)
        controller.opener(.up,sent:5)
        #expect(taps == [2,4])
    }

    @Test func sustainedPressActuallyQualifiesAndWaitsForHardwareUp() async throws {
        let controller=makeController()
        var starts=0,ends=0
        controller.onTalkStart={starts+=1;return UUID()}
        controller.onTalkEnd={_ in ends+=1}
        controller.reveal={_ in Issue.record("Hold also revealed as a tap")}
        controller.opener(.down,sent:10)
        for _ in 0..<200 where starts==0 {try await Task.sleep(for:.milliseconds(10))}
        #expect(starts == 1 && ends == 0)
        controller.opener(.up,sent:500_000_010)
        #expect(starts == 1 && ends == 1)
    }

    @Test func stopShortcutCancelsSynchronouslyAndLeavesTheNextTapUsable() {
        let controller=makeController()
        var events=[String]()
        controller.onTalkStart={events.append("hold");return UUID()}
        controller.onTalkEnd={_ in events.append("end")}
        controller.onEmergencyStop={events.append("stop")}
        controller.reveal={_ in events.append("tap")}
        controller.opener(.down,sent:100)
        controller.perform(.stop)
        #expect(events == ["stop"])
        controller.opener(.up,sent:200)
        controller.opener(.down,sent:300)
        controller.opener(.up,sent:310)
        #expect(events == ["stop","tap"])
    }

    @Test func emergencyStopDuringHoldNeverSubmitsAndNextTapWorks() {
        let controller=makeController()
        var events=[String]()
        controller.reveal={_ in events.append("tap")}
        controller.onTalkStart={events.append("start");return UUID()}
        controller.onTalkEnd={_ in events.append("end")}
        controller.onEmergencyStop={events.append("stop")}
        controller.opener(.down,sent:100)
        controller.qualifyHold(100)
        controller.handleEscape(.init(escape:true,down:true,modified:true,time:10))
        controller.handleEscape(.init(escape:true,down:true,repeated:true,modified:true,time:10.1))
        #expect(events == ["start"])
        controller.handleEscape(.init(escape:true,down:false,modified:true,time:10.2))
        let handled=controller.handleEscape(.init(escape:true,down:true,modified:true,time:10.3))
        controller.opener(.up,sent:200)
        controller.opener(.down,sent:300)
        controller.opener(.up,sent:310)
        #expect(handled && events == ["start","stop","tap"])
    }

    @Test func onlyConsecutiveDistinctEscapePressesCount() {
        let controller=makeController()
        var stops=0
        controller.onEmergencyStop={stops+=1}
        func press(_ t:TimeInterval,modified:Bool=false) {
            controller.handleEscape(.init(escape:true,down:true,modified:modified,time:t))
            controller.handleEscape(.init(escape:true,down:false,modified:modified,time:t+0.01))
        }
        press(1)
        press(2.5)
        controller.handleEscape(.init(escape:false,down:true,time:2.6))
        press(2.7)
        press(2.8,modified:true)
        press(3)
        controller.removeEmergencyStop()
        press(3.2)
        #expect(stops == 0)
        press(3.4)
        press(3.6)
        #expect(stops == 1)
    }

    @Test func pendingTapIsRevokedOnDisconnect() {
        let controller=makeController()
        controller.onTalkStart={Issue.record("Ended hold started");return nil}
        controller.onTalkEnd={_ in Issue.record("Ended hold submitted")}
        controller.reveal={_ in Issue.record("Ended tap reopened")}
        controller.opener(.down,sent:5)
        controller.disconnect()
        controller.qualifyHold(5)
        controller.opener(.up,sent:6)
        #expect(controller.received == 0)
    }

    @Test(arguments:[false,true])
    func missingCarbonUpDiscardsOnlyTheCaptureAndKeepsTheNextTap(helper:Bool) {
        let keys=CarbonKeys(), controller=makeController(), id=UUID()
        keys.bank=ShortcutBank(add:{_,_ in true},remove:{_ in})
        #expect(keys.bank.install(controller.plan) == .applied)
        defer {keys.end();controller.disconnect()}
        var sent:UInt64=1
        var events=[String]()
        controller.onTalkStart={events.append("start");return id}
        controller.onTalkEnd={_ in Issue.record("Submitted abandoned speech")}
        controller.onTalkCancel={token in #expect(token==id);events.append("discard")}
        controller.onEmergencyStop={Issue.record("Stopped unrelated work")}
        controller.reveal={_ in events.append("tap")}
        func forward(_ edge:OpenerEdge) {
            if helper {controller.helperOpener(edge,sent:sent)}
            else {controller.opener(edge,sent:sent)}
        }
        keys.onPress={_ in forward(.down)}
        keys.onRelease={_ in forward(.up)}
        if !helper {keys.onOpenerLost={controller.cancelOpener()}}
        keys.deliver(1,down:true)
        controller.qualifyHold(sent)
        keys.releaseWatch.sample(down:true)
        if helper {controller.helperRelease.sample(down:true)}
        // Synchronous samples only. Never register or read an actual key.
        for _ in 0..<3 {
            keys.releaseWatch.sample(down:false)
            if helper {controller.helperRelease.sample(down:false)}
        }
        #expect(events == ["start","discard"])
        sent=5_000_000_000
        keys.deliver(1,down:true)
        sent+=50_000_000
        keys.deliver(1,down:false)
        #expect(events == ["start","discard","tap"])
    }

    @Test func unavailableKeyStateDoesNotCancelRegisteredHold() {
        let keys=CarbonKeys()
        keys.bank=ShortcutBank(add:{_,_ in true},remove:{_ in})
        #expect(keys.bank.install(.init(open:.controlSpace,revision:1)) == .applied)
        defer {keys.end()}
        var released=0
        keys.onOpenerLost={Issue.record("No positive key state was observed")}
        keys.onRelease={_ in released+=1}
        for _ in 0..<2 {
            keys.deliver(1,down:true)
            for _ in 0..<18 {keys.releaseWatch.sample(down:false)}
            keys.releaseWatch.sample(down:true)
            keys.deliver(1,down:false)
        }
        #expect(released==2)
    }

    @Test func repeatedCarbonDownAndDelayedReleaseKeepOneGenuineHold() {
        let keys=CarbonKeys()
        keys.bank=ShortcutBank(add:{_,_ in true},remove:{_ in})
        #expect(keys.bank.install(.init(open:.controlSpace,revision:1)) == .applied)
        defer {keys.end()}
        var events=[String]()
        keys.onPress={_ in events.append("down")}
        keys.onRelease={_ in events.append("up")}
        keys.onOpenerLost={Issue.record("Dropped a genuine hold")}
        for _ in 0..<120 {
            keys.deliver(1,down:true)
            keys.releaseWatch.sample(down:true)
        }
        for down in [false,false,true,false,false] {keys.releaseWatch.sample(down:down)}
        keys.deliver(1,down:false)
        keys.releaseWatch.sample(down:false)
        #expect(events == ["down","up"])
    }

    @Test func helperLostOnlyTheForwardedRelease() {
        let controller=makeController(), id=UUID()
        var events=[String]()
        controller.onTalkStart={id}
        controller.onTalkCancel={token in #expect(token==id);events.append("discard")}
        controller.onTalkEnd={_ in Issue.record("Stale release")}
        controller.onEmergencyStop={Issue.record("Unexpected stop")}
        controller.reveal={_ in events.append("tap")}
        controller.helperOpener(.down,sent:1)
        controller.qualifyHold(1)
        controller.helperOpener(.down,sent:1)
        #expect(events.isEmpty)
        controller.helperOpener(.down,sent:5_000_000_000)
        controller.helperOpener(.up,sent:700_000_000)
        controller.helperOpener(.up,sent:5_050_000_000)
        #expect(events == ["discard","tap"])
    }

    @Test(arguments:[false,true])
    func registrationLossOnlyCancelsAnAcceptedCapture(accepted:Bool) {
        let controller=makeController(), id=UUID()
        var cancelled=[UUID]()
        controller.onTalkStart={accepted ? id:nil}
        controller.onTalkEnd={_ in Issue.record("Ended a cancelled or declined hold")}
        controller.onTalkCancel={cancelled.append($0)}
        controller.onEmergencyStop={Issue.record("Unexpected stop all")}
        controller.reveal={_ in Issue.record("Unexpected tap")}
        controller.opener(.down,sent:1)
        controller.qualifyHold(1)
        controller.disconnect()
        controller.disconnect()
        controller.opener(.up,sent:2)
        #expect(cancelled == (accepted ? [id]:[]))
        #expect(controller.received == (accepted ? 1:0))
        if !accepted {
            controller.opener(.down,sent:3)
            controller.qualifyHold(3)
            controller.opener(.up,sent:4)
        }
    }

    @Test func conflictPreservesHeldAlternateAndRoleSwapDiscardsRelease() {
        let bank=ShortcutBank(add:{chord,_ in !chord.matches(.controlSpace)},remove:{_ in})
        let original=ShortcutPlan(open:.alternateSpace,revision:1)
        #expect(bank.install(original) == .applied)
        #expect(bank.press(1,down:true) == .reveal)
        #expect(bank.install(.init(open:.controlSpace,revision:2)) == .conflict)
        #expect(bank.release(1) == .reveal)
        #expect(bank.release(1) == nil)
        #expect(bank.press(1,down:true) == .reveal)
        #expect(bank.install(.init(open:.defaultStop,stop:.alternateSpace,revision:3)) == .applied)
        #expect(bank.press(1,down:true) == nil)
        #expect(bank.release(1) == nil)
        #expect(bank.press(1,down:true) == .stop)
        #expect(bank.release(1) == .stop)
    }

    @Test func heldRetainedOpenerCannotRelaunchUntilReleased() {
        let bank=ShortcutBank(add:{_,_ in true},remove:{_ in})
        #expect(bank.install(.init(open:.controlSpace,retain:true,revision:1)) == .applied)
        #expect(bank.press(1,down:true) == .reveal)
        bank.disconnect()
        #expect(bank.press(1,down:true) == nil && bank.press(2,down:true) == nil)
        #expect(bank.release(1) == .reveal)
        #expect(bank.press(1,down:true) == .reveal)
        bank.releaseAll()
        #expect(bank.release(1) == nil)
    }

    @Test func inboxOrdersBothEdgesAndKeepsLegacyReopenSeparate() async throws {
        var events=[String]()
        let inbox=ShortcutInbox(callback:{ intent,_,_ in
            if intent == .reveal {events.append("tap")}
        },opener:{ edge,revision,sent in
            #expect(revision == 4)
            events.append(edge == .down ? "down \(sent)" : "up \(sent)")
        })
        inbox.receive(OpenerEdge.down.rawValue,revision:4,sent:10)
        inbox.receive(OpenerEdge.up.rawValue,revision:4,sent:12)
        inbox.receive(-1,revision:4,sent:13)
        inbox.receive(ShortcutIntent.reveal.rawValue,revision:4,sent:15)
        for _ in 0..<50 where events.count < 3 {try await Task.sleep(for:.milliseconds(2))}
        #expect(events == ["down 10","up 12","tap"])
    }
}
#endif
