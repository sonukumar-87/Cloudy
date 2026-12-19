#if SWIFT_PACKAGE
import Testing
import AssistantScreenText
@testable import DesktopAssistant

@MainActor
struct ScrollFeedbackTests {
    private func state(_ value:Double, pid:Int32 = 7, window:Int = 9, bar:Int = 11) -> ScrollFeedback? {
        .init(pid:pid,window:window,bar:bar,position:value)
    }

    @Test func onlyWholeVerticalScrollRequestsNeedThisReceipt() {
        for input in ["Scroll up", "Page up", "In Safari, scroll half a page up"] {
            #expect(InstantCommand.parse(input)?.scrollDirection == .up)
        }
        for input in ["Scroll down","Page down","Scroll down by half a page"] {
            #expect(InstantCommand.parse(input)?.scrollDirection == .down)
        }
        #expect(InstantCommand.newTab.scrollDirection == nil)
        #expect(InstantCommand.parse("Scroll down and play a video")?.scrollDirection == nil)
    }

    @Test func sameBarAndDirectionAreRequired() throws {
        let first = try #require(state(0.5))
        #expect(first.outcome(after:first,direction:.down) == .unchanged)
        #expect(first.outcome(after:try #require(state(0.501)),direction:.down) == .moved)
        #expect(first.outcome(after:try #require(state(0.3)),direction:.up) == .moved)
        for wrong in [state(0.4),state(0.6,pid:8),state(0.6,window:10),state(0.6,bar:12)] {
            let candidate = try #require(wrong)
            #expect(first.outcome(after:candidate,direction:.down) == .changedTarget)
        }
        #expect(state(.infinity) == nil)
        #expect(state(.nan) == nil)
        #expect(state(1,window:0) == nil)
        #expect(state(1,bar:0) == nil)
    }

    @Test func settlementOnlyReadsAgainAndStopsAtChangedTarget() async throws {
        var queue = [state(0.4),nil,state(0.7)]
        let result = try await ScrollFeedback.verify(state(0.4),direction:.down,
            delays:[.zero,.zero,.zero],check:{},read:{queue.removeFirst()})
        #expect(result == .moved)
        #expect(queue.isEmpty)
        queue = [state(0.7,window:20),state(0.7)]
        let lost = try await ScrollFeedback.verify(state(0.4),direction:.down,
            delays:[.zero,.zero],check:{},read:{queue.removeFirst()})
        #expect(lost == .changedTarget)
        #expect(queue.count == 1)
    }

    @Test func movementIsOnlyCreditedAfterFinalRecipientCheck() async throws {
        var changed = false
        do {
            _ = try await ScrollFeedback.verify(state(0),direction:.down,delays:[.zero],
                check:{if changed {throw AgentFailure.stale}},read:{changed = true;return state(0.5)})
            Issue.record("Changed recipient was accepted")
        } catch let error as AgentFailure {
            #expect(error == .stale)
        }
    }

    @Test func noBarOrPageAtEndDoesNotReportCompletionOrAllowReplay() async throws {
        let target = FocusLease(pid:7,window:9,bounds:nil,focus:4)
        let missing = try await ScrollFeedback.verify(nil,direction:.up,check:{},read:{
            Issue.record("No baseline to verify")
            return nil
        })
        let end = try await ScrollFeedback.verify(state(1),direction:.down,
            delays:[.zero,.zero],check:{},read:{state(1)})
        #expect(missing == .unavailable)
        #expect(end == .unchanged)
        for value in [missing,end,.changedTarget] {
            let receipt = ScrollFeedback.result(value,lease:target)
            #expect(receipt.problem)
            #expect(receipt.deliveredTo == nil)
        }
        let moved = ScrollFeedback.result(.moved,lease:target)
        #expect(!moved.problem)
        #expect(moved.deliveredTo == target)
    }
}
#endif
