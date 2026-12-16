#if SWIFT_PACKAGE
import Testing
@testable import DesktopAssistant

@MainActor struct SpeechContinuityTests {
    private typealias Frame = SpeechContinuity.Frame
    private typealias Evidence = SpeechContinuity.Evidence

    // Abstract measurements only. Each step advances the same 40 ms clock
    // as the analyzer, including unvoiced frames and gaps between captions.
    private let usual = Frame(db: -23, hz: 130, brightness: -3, periodicity: 0.87)
    private let distant = Frame(db: -40, hz: 220, brightness: -8, periodicity: 0.88)
    private let extreme = Frame(db: -23, hz: 234, brightness: -11, periodicity: 0.90)

    private func advance(_ state: inout Evidence, _ frame: Frame?, _ count: Int, signal: Bool = true) {
        for _ in 0..<count { state.advance(frame, signal: signal) }
    }

    private func trained() -> Evidence {
        var state = Evidence()
        for frame in [usual, Frame(db: -22, hz: 128, brightness: -2.5, periodicity: 0.85),
                      Frame(db: -24, hz: 132, brightness: -3.5, periodicity: 0.89)] {
            advance(&state, frame, 10)
            state.finish(accepted: true)
        }
        return state
    }

    @Test func onlyConsistentAcceptedTurnsBuildConfidence() {
        var state = Evidence()
        for _ in 0..<4 {
            advance(&state, usual, 20)
            state.finish(accepted: false)
            advance(&state, usual, 3)
            state.finish(accepted: true)
        }
        for _ in 0..<2 {
            advance(&state, usual, 10)
            state.finish(accepted: true)
            advance(&state, distant, 15)
            #expect(!state.likelyBackground)
            state.finish(accepted: false)
        }
        advance(&state, usual, 10)
        state.finish(accepted: true)
        advance(&state, distant, 7)
        #expect(!state.likelyBackground)
        advance(&state, distant, 1)
        #expect(state.likelyBackground)
        state.finish(accepted: false)
        #expect(!state.likelyBackground)
        advance(&state, distant, 8)
        #expect(state.likelyBackground)
    }

    @Test func ambiguousChangesAndWeakMeasurementsPass() {
        for frame in [
            Frame(db: -48, hz: 130, brightness: -3, periodicity: 0.90), // gain alone
            Frame(db: -40, hz: 220, brightness: -3, periodicity: 0.90), // pitch alone
            Frame(db: -40, hz: 130, brightness: -9, periodicity: 0.90), // color alone
            Frame(db: -23, hz: 260, brightness: -12, periodicity: 0.90), // octave
            Frame(db: -40, hz: 220, brightness: -8, periodicity: 0.52),
            Frame(db: -23, hz: 234, brightness: -11, periodicity: 0.76),
            Frame(db: -40, hz: 220, brightness: .nan, periodicity: 0.90)
        ] {
            var state = trained()
            advance(&state, frame, 30)
            #expect(!state.likelyBackground)
        }
    }

    @Test func normalLevelRequiresLongerAndMoreDistinctEvidence() {
        var state = trained()
        advance(&state, extreme, 13)
        #expect(!state.likelyBackground)
        advance(&state, extreme, 1)
        #expect(state.likelyBackground)
        advance(&state, usual, 1)
        #expect(!state.likelyBackground)
    }

    @Test func delayedFinalSurvivesPauseButNewTriggerStartsFresh() {
        var state = trained()
        advance(&state, distant, 12)
        advance(&state, nil, 10, signal: false)
        for _ in 0..<4 { #expect(state.likelyBackground) }
        state.beginSignal()
        #expect(!state.likelyBackground)
        for _ in 0..<5 {
            advance(&state, distant, 3)
            advance(&state, nil, 7, signal: false)
            #expect(!state.likelyBackground)
        }
        advance(&state, usual, 12)
        #expect(!state.likelyBackground)
        state.finish(accepted: true)
        advance(&state, distant, 12)
        #expect(state.likelyBackground)
    }

    @Test func freshForegroundOverridesOlderVotesEvenWithoutAPause() {
        var state = trained()
        advance(&state, distant, 30)
        #expect(state.likelyBackground)
        advance(&state, Frame(db: -22, hz: 220, brightness: -8, periodicity: 0.88), 1)
        #expect(!state.likelyBackground)
        advance(&state, usual, 12)
        advance(&state, distant, 10)
        #expect(!state.likelyBackground)
        advance(&state, distant, 15)
        #expect(state.likelyBackground)
    }

    @Test func sparseTriggersCannotPoolIntoACommandOrReference() {
        var state = trained()
        for _ in 0..<4 {
            advance(&state, distant, 2)
            advance(&state, nil, 4, signal: false)
        }
        #expect(!state.likelyBackground)
        state.finish(accepted: true)
        advance(&state, distant, 10)
        #expect(state.likelyBackground)
    }

    @Test func staleTurnAndIdleReferenceExpireIndependently() {
        var state = trained()
        advance(&state, distant, 10)
        advance(&state, nil, 25, signal: false)
        #expect(!state.likelyBackground)
        advance(&state, distant, 10)
        #expect(state.likelyBackground)
        advance(&state, nil, 1_500, signal: false)
        advance(&state, distant, 15)
        #expect(!state.likelyBackground)
    }

    @Test func repeatedRejectionOrAcceptedChangeAllowsRecovery() {
        var state = trained()
        for _ in 0..<2 {
            advance(&state, distant, 12)
            #expect(state.likelyBackground)
            state.finish(accepted: false)
        }
        advance(&state, distant, 12)
        #expect(!state.likelyBackground)

        state = trained()
        advance(&state, distant, 12)
        state.finish(accepted: true)
        advance(&state, distant, 12)
        #expect(!state.likelyBackground)
    }
}
#endif
