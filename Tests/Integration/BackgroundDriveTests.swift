#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant
@testable import AssistantCore

@MainActor struct BackgroundDriveTests {
    final class Surface:WindowSurface {
        var actions=[String]()
        var watched=0
        var count=0
        var value=""
        var ignore=false
        var closed=false
        var onPress:(()->Void)?
        var onFrame:(()->Void)?
        func readWindow() async throws -> WindowSample {
            try Task.checkCancellation()
            watched+=1
            onFrame?()
            return .init(image:Data([0xff,0xd8,UInt8(count%256),0xff,0xd9]),
                         text:"[#1] AXButton \"Increment\" (press)\n[#2] AXStaticText \"Score \(count)\" (read)\n[#3] AXTextField \"Name\" value=\"\(value)\" (set)",
                         size:.init(width:400,height:200))
        }
        func press(_ index:Int) async throws {
            guard index==1 else {throw WindowPlanError.unsupported}
            actions.append("press")
            if !ignore {count+=1}
            onPress?()
        }
        func set(_ index:Int,value:String) async throws {
            guard index==3 else {throw WindowPlanError.unsupported}
            actions.append("set")
            self.value=value
        }
        func scroll(_ index:Int,down:Bool) async throws {actions.append("scroll")}
        func close(){closed=true}
    }
    let target=WindowWorkspace.Choice(id:458,pid:451,name:"Scratch")
    private func job(_ surface:Surface,vision:Bool=true,deadline:Duration = .seconds(10)) -> WindowAgent {
        WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false,vision:vision,deadline:deadline)
    }
    private let increase=#"{"actions":[{"type":"press","index":1}]}"#
    private let finish=#"{"finish":"done","message":"Score advanced."}"#

    @Test func redirectCutsOffTheRestOfAnAlreadyStartedBatch() async {
        let surface=Surface(), agent=job(surface)
        surface.onPress={agent.redirect("Read the score now")}
        agent.run("Increment and then write a name") { text,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"press","index":1},{"type":"set","index":3,"value":"obsolete"}]}"#
            }
            #expect(text.contains("Read the score now") && text.contains("Score 1"))
            return #"{"finish":"answer","message":"One"}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && agent.status=="One")
        #expect(surface.actions==["press"] && surface.value.isEmpty)
    }

    @Test func pauseInvalidatesOldRowsAndResumeObservesBeforePlanning() async {
        let surface=Surface(),agent=job(surface)
        surface.onPress={agent.setPaused(true)}
        agent.run("Increment the score and update a name") { text,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"press","index":1},{"type":"set","index":3,"value":"old"}]}"#
            }
            #expect(text.contains("Score 9"))
            return finish
        }
        for _ in 0..<50 where !agent.paused {try? await Task.sleep(for:.milliseconds(5))}
        #expect(agent.paused && surface.actions==["press"])
        surface.count=9
        agent.setPaused(false)
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && surface.value.isEmpty)
    }

    @Test func partialGuidanceHoldsTheNextOperationWithoutDiscardingThePlan() async {
        let surface=Surface(),agent=job(surface)
        surface.onPress={agent.setSpeechHold(true)}
        agent.run("Increment, then label the result") { _,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"press","index":1},{"type":"set","index":3,"value":"new"}]}"#
            }
            return finish
        }
        for _ in 0..<100 where surface.actions.isEmpty {try? await Task.sleep(for:.milliseconds(5))}
        #expect(surface.actions==["press"] && agent.active && agent.calls==1)
        agent.setSpeechHold(false)
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && surface.actions==["press","set"])
    }

    @Test func waitIgnoresMetadataAndCanBeInterrupted() async throws {
        let surface=Surface(),batch=WindowBatch(surface:surface)
        let view=try await batch.observe()
        for word in ["press","AXTextField","[#1]","value","(read)"] {
            #expect(!view.sample.matches(word))
        }
        #expect(view.sample.matches("score 0"))
        await #expect(throws:WindowPlanError.revised) {
            try await batch.apply([.wait("missing")],snapshot:view.id,valid:{surface.watched<2})
        }
        #expect(surface.watched==2)
    }

    @Test func aLateWindowChangeCanBeVerifiedWithoutReplayingAnAction() async throws {
        let surface=Surface(),batch=WindowBatch(surface:surface)
        surface.ignore=true
        let initial=try await batch.observe()
        _=try await batch.apply([.press(1)],snapshot:initial.id)
        #expect(batch.needsEvidence)
        surface.count=1
        let final=try await batch.observe()
        #expect(!batch.needsEvidence && final.sample.matches("Score 1"))
        #expect(surface.actions==["press"])
    }

    @Test func oneIntentReadsOnceAndVerifiesACompoundPlanLocally() async throws {
        let surface=Surface()
        let batch=WindowBatch(surface:surface)
        let first=try await batch.observe()
        let result=try await batch.apply([.set(3,"visitor"),.press(1),.wait("Score 1")],snapshot:first.id)
        #expect(surface.actions==["set","press"] && surface.watched==2)
        #expect(batch.receipt.contains("AX text found"))
        #expect(result.id != first.id)
        await #expect(throws:WindowPlanError.expired) {try await batch.apply([.press(1)],snapshot:first.id)}
        #expect(surface.count==1)
        batch.close()
        await #expect(throws:WindowPlanError.unknown) {try await batch.observe()}
    }

    @Test func anUnsupportedWindowOperationDoesNotSwitchToGlobalInput() async throws {
        let surface=Surface()
        let batch=WindowBatch(surface:surface)
        let first=try await batch.observe()
        await #expect(throws:WindowPlanError.unsupported) {
            try await batch.apply([.press(2),.press(1)],snapshot:first.id)
        }
        #expect(batch.current==nil && surface.actions.isEmpty)
        await #expect(throws:WindowPlanError.expired) {try await batch.apply([.press(1)],snapshot:first.id)}
    }

    @Test func malformedOrMixedAndUnboundedActionsCannotTouchTheWindow() throws {
        for line in [
            #"{"actions":[]}"#, #"{"actions":[{"type":"press","index":0}]}"#,
            #"{"actions":[{"type":"press","index":1.2}]}"#,
            #"{"actions":[{"type":"press","index":2,"pid":1}]}"#,
            #"{"actions":[{"type":"set","index":1,"value":"a\nb"}]}"#,
            #"{"actions":[{"type":"wait","text":"ready"},{"type":"press","index":1}]}"#,
            #"{"actions":[{"type":"hotkey","key":"cmd+w"}]}"#,
            #"{"actions":[{"type":"press","index":1}],"finish":"done","message":"ok"}"#,
            #"{"finish":"pass","message":"ok"}"#] {
            #expect(throws:WindowPlanError.invalid){try WindowPlan.parse(line)}
        }
        #expect(throws:WindowPlanError.invalid){try WindowPlan.check(Array(repeating:.press(1),count:9))}
    }

    @Test func staleCompletionsDontReplaceTheUsersNewGoal() async {
        let surface=Surface(),agent=job(surface)
        var prompts=[String]()
        agent.run("Increment") { text,_,_ in
            prompts.append(text)
            if prompts.count==1 {agent.redirect("Read the current score");return increase}
            return #"{"finish":"answer","message":"Zero."}"#
        }
        await agent.waitUntilDone()
        #expect(surface.actions.isEmpty && surface.closed)
        #expect(agent.complete && agent.calls==2 && prompts.last?.contains("Read the current score")==true)
        #expect(agent.request.isEmpty && agent.status=="Zero.")
    }

    @Test func localWaitDoesNotCostAnotherPlanningCall() async {
        let surface=Surface(),agent=job(surface)
        var calls=0
        agent.run("Increase the score by one") { text,_,image in
            calls+=1
            #expect(text.contains("Increase the score by one"))
            #expect(!image.isEmpty)
            if calls==1 {return #"{"actions":[{"type":"press","index":1},{"type":"wait","text":"Score 1"}]}"#}
            #expect(text.contains("Score 1") && text.contains("AX text found"))
            return finish
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && agent.steps==2 && surface.count==1)
    }

    @Test func textOnlyWindowNeverReceivesAPicture() async {
        let surface=Surface(),agent=job(surface,vision:false)
        agent.run("Read the score") {text,_,image in
            #expect(text.contains("No picture") && text.contains("Score 0"))
            #expect(image.isEmpty)
            return #"{"finish":"answer","message":"Zero."}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && surface.actions.isEmpty)
    }

    @Test func plannerTimeoutAndStopCloseOnlyTheirOwnWindows() async {
        let one=Surface(),two=Surface()
        let slow=job(one,deadline:.milliseconds(80)),other=job(two)
        slow.run("Increment") {_,_,_ in try await Task.sleep(for:.seconds(4));return increase}
        other.run("Increment") {_,_,_ in other.stop();return increase}
        await other.waitUntilDone()
        #expect(!other.active && two.closed && two.actions.isEmpty)
        await slow.waitUntilDone()
        #expect(!slow.active && one.closed && one.actions.isEmpty)
        #expect(slow.status.contains("time limit"))
    }

    @Test func malformedReplyRetriedOnceBeforeDispatch() async {
        let surface=Surface(),agent=job(surface)
        agent.run("Increment") {_,_,_ in "not JSON"}
        await agent.waitUntilDone()
        #expect(agent.calls==2 && agent.steps==0 && !agent.complete && surface.actions.isEmpty)
    }

    @Test func unchangedResultsCannotBeReplayedOrClaimedSuccessful() async {
        for second in [increase,finish] {
            let surface=Surface(),agent=job(surface)
            surface.ignore=true
            var calls=0
            agent.run("Increment") {_,_,_ in calls+=1;return calls==1 ? increase:second}
            await agent.waitUntilDone()
            #expect(!agent.complete && surface.actions.count==1)
            #expect(agent.calls<=3 && agent.status.contains("changed"))
        }
    }
}
#endif
