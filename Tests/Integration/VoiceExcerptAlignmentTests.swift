#if SWIFT_PACKAGE
import Testing
@testable import DesktopAssistant

struct VoiceExcerptAlignmentTests {
    // Constant levels for mean-square arithmetic. Each pair is (10 ms ticks, level).
    private func levels(_ runs: [(Int, Int16)]) -> [Int16] {
        runs.flatMap { ticks, level in Array(repeating: level, count: ticks * 160) }
    }

    @Test func onlyAClosedFinalCanRecoverTheMissingBlock() throws {
        // 25 supported ticks, 11 qualifying blocks at zero and 12 at +10 ms.
        let input = levels([(4, 100), (3, 40), (6, 0), (18, 40)])
        let original = input.map { Float($0) / 32768 }
        #expect(VoiceExcerpt(original) == nil)
        var window = CaptionAudio()
        window.append(input)
        window.speech.begin(0)
        let span = 0..<input.count
        var unclosed = window
        #expect(unclosed.excerpt(samples: span, final: true) == nil)
        window.speech.close(signalEnd: input.count, through: input.count)
        #expect(window.excerpt(samples: span, final: false) == nil)
        let final = window.excerpt(samples: span, final: true)
        let recovered = try #require(final)
        #expect(recovered.samples == original)
        #expect(recovered.voicedSeconds == 0.24)
        #expect(window.excerpt(samples: span, final: true) == nil)
    }

    @Test func splittingTwoEdgesCannotTurn220MillisecondsInto240() {
        let input = levels([(2, 0), (22, 100), (6, 0)]).map { Float($0) / 32768 }
        #expect(VoiceExcerpt.committedSpeech(input) == nil)
    }

    @Test func aLongSparseCutCannotUseShortTurnRecovery() {
        let input = levels([(10, 100), (3, 40), (6, 0), (12, 40), (49, 0)])
        #expect(VoiceExcerpt.committedSpeech(input.map { Float($0) / 32768 }) == nil)
    }

    @Test func existingMeasurementsTakePriority() throws {
        let input = levels([(2, 0), (24, 100), (4, 0)]).map { Float($0) / 32768 }
        let ordinary = try #require(VoiceExcerpt(input))
        let committed = try #require(VoiceExcerpt.committedSpeech(input))
        #expect(committed.samples == ordinary.samples)
        #expect(committed.voicedSeconds == ordinary.voicedSeconds)
    }
}
#endif
