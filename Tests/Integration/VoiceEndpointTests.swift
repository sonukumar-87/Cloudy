#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// Scalar RMS readings only. Advance on the same sample clock as the live detector.
struct VoiceEndpointTests {
    private struct Input {
        var gate = LiveSpeechGate()
        var levels = SpeechLevels()
        var cursor = 0
        var edges = [LiveSpeechGate.Edge]()
        var cuts = [Int]()
        var quietAtCut = [Bool]()

        // 50 scalar readings per half second. Match the reported decile
        // positions while varying ordering and allowing isolated peaks.
        mutating func halfSecond(_ low: Double, _ median: Double, _ high: Double,
                                 peak: Double, phase: Int = 0) {
            for i in 0..<50 {
                let rank = (i * 17 + phase) % 50
                let db: Double
                switch rank {
                case 0...4: db = low
                case 5...24: db = low + (median - low) * Double(rank - 4) / 20
                case 25...44: db = median + (high - median) * Double(rank - 24) / 20
                case 45...47: db = high
                default: db = peak
                }
                feed(pow(10.0, db / 20), ms: 10)
            }
        }

        // Vary both the 10 ms readings and their local distribution.
        // No waveform, decoder or microphone is involved.
        mutating func room(blocks: Int, blanks: Bool = false) {
            let readings = [0.0072, 0.0119, 0.0094, 0.0142, 0.0101,
                            0.0081, 0.0128, 0.0091, 0.0158, 0.0112]
            let drift = [0.90, 1.02, 0.96, 1.10, 1.00, 0.94, 1.06]
            for i in 0..<blocks {
                for j in readings.indices {
                    feed(readings[(i + j) % readings.count] * drift[i % drift.count], ms: 10)
                }
                if blanks && (i + 1).isMultiple(of: 4) {
                    gate.emptyPreview(endingAt: cursor)
                }
            }
        }

        mutating func feed(_ rms: Double, ms: Int) {
            let stop = cursor + ms * VoiceExcerpt.rate / 1000
            while cursor < stop {
                let next = min(stop, cursor + gate.windowSamples)
                let observation = levels.observe(rms, samples: next - cursor, activity: gate)
                let calibrated = levels.calibratedQuiet
                if let edge = gate.hear(observation.signal, samples: cursor..<next) {
                    edges.append(edge)
                    if case .quiet(_, true) = edge {
                        cuts.append(next)
                        quietAtCut.append(calibrated)
                    }
                }
                cursor = next
            }
        }
    }

    @Test(arguments: [0, 7, 23])
    func broadbandStartupLearnsFromEmptyPreviewsAndKeepsTheNextTurn(phase: Int) {
        var input = Input()
        let bands: [(Double, Double, Double, Double)] = [
            (-45, -41, -37, -33), (-46, -41, -37, -34), (-45, -41, -39, -35),
            (-47, -44, -39, -34), (-46, -43, -38, -33), (-48, -42, -39, -37),
            (-47, -43, -39, -34)
        ]
        for (i, band) in bands.enumerated() {
            input.halfSecond(band.0, band.1, band.2, peak: band.3, phase: phase + i)
            if i < 4 { input.gate.emptyPreview(endingAt: input.cursor) }
        }
        #expect(input.edges == [.began(1), .quiet(1, finalize: true)])
        #expect(input.quietAtCut == [true])
        #expect(input.gate.idle && !input.levels.calibratedQuiet)
        let onset = input.cursor
        input.feed(pow(10.0, -34.0 / 20), ms: 240)
        #expect(input.gate.latestStart == onset && input.gate.speaking == 2)
        let end = input.cursor
        input.halfSecond(-46, -43, -38, peak: -33, phase: phase)
        #expect(input.cuts.last == end + LiveSpeechGate.pauseSamples)
        #expect(input.quietAtCut == [true, false])
    }

    @Test(arguments: [false, true])
    func aDisturbedOpeningCanRecoverOnlyWithNewBlankEvidence(dip: Bool) {
        var input = Input()
        if dip { input.halfSecond(-49, -47, -41, peak: -39) }
        else { input.halfSecond(-48, -41, -36, peak: -34) }
        input.gate.emptyPreview(endingAt: input.cursor)
        for _ in 0..<2 {
            input.halfSecond(-46, -42, -38, peak: -34)
            input.gate.emptyPreview(endingAt: input.cursor)
        }
        #expect(input.gate.repeatedEmpty)
        input.halfSecond(-47, -43, -39, peak: -35)
        #expect(!input.levels.calibratedQuiet && input.cuts.isEmpty)
        input.gate.emptyPreview(endingAt: input.cursor)
        input.halfSecond(-46, -42, -38, peak: -34)
        #expect(input.quietAtCut == [true])
        input.feed(pow(10.0, -69.0 / 20), ms: 120)
        let onset = input.cursor
        input.feed(pow(10.0, -57.0 / 20), ms: 180)
        #expect(input.gate.speaking == 2 && input.gate.latestStart == onset)
    }

    @Test func variableStartupNoiseRequiresEmptyResultsAndRearms() {
        var input = Input()
        input.room(blocks: 16, blanks: true)
        #expect(input.gate.repeatedEmpty && input.cuts.isEmpty)
        let lastSignal = input.cursor
        input.room(blocks: 34)
        #expect(input.edges == [.began(1), .quiet(1, finalize: true)])
        #expect(input.cuts == [lastSignal + LiveSpeechGate.pauseSamples])
        let next = input.cursor
        input.feed(0.019, ms: 250)
        #expect(input.gate.latestStart == next && input.gate.speaking == 2)
        let end = input.cursor
        input.room(blocks: 10)
        #expect(input.cuts.last == end + LiveSpeechGate.pauseSamples && input.gate.idle)
        input.feed(0.0003, ms: 200)
        input.feed(0.0013, ms: 180)
        #expect(input.gate.speaking == 3)
    }

    @Test func speechInsideTheLearnedPauseKeepsTheOriginalTurn() {
        var input = Input()
        input.room(blocks: 16, blanks: true)
        input.room(blocks: 2)
        #expect(input.gate.untilPause == LiveSpeechGate.pauseSamples - 3200)
        #expect(input.levels.calibratedQuiet)
        input.feed(0.023, ms: 320)
        #expect(!input.levels.calibratedQuiet)
        let end = input.cursor
        #expect(input.gate.signalEnd == end && input.gate.latestStart == 0)
        input.room(blocks: 4)
        #expect(input.edges == [.began(1), .quiet(1, finalize: true)])
        #expect(input.cuts == [end + LiveSpeechGate.pauseSamples])
        #expect(input.quietAtCut == [false])
    }

    @Test func missingPreviewsAndRecognizedWordsDoNotTeachStartupNoise() {
        for recognized in [false, true] {
            var input = Input()
            input.room(blocks: 8, blanks: true)
            if recognized { input.gate.noteCaption("Continue", endingAt: input.cursor) }
            input.room(blocks: 42, blanks: recognized)
            #expect(!input.gate.repeatedEmpty)
            #expect(input.edges == [.began(1)] && input.gate.signalEnd == input.cursor)
        }
    }

    @Test func emptyPreviewsCannotTrainOnAMixedPrefixOrDelayedSpeech() {
        var mixed = Input()
        mixed.feed(0.009, ms: 500)
        mixed.gate.emptyPreview(endingAt: mixed.cursor)
        for _ in 0..<8 {
            mixed.feed(0.016, ms: 500)
            mixed.gate.emptyPreview(endingAt: mixed.cursor)
        }
        #expect(mixed.gate.repeatedEmpty && mixed.gate.signalEnd == mixed.cursor)
        #expect(mixed.edges == [.began(1)])

        var delayed = Input()
        delayed.room(blocks: 15, blanks: true)
        let blankEnd = delayed.cursor
        delayed.feed(0.021, ms: 250)
        delayed.gate.emptyPreview(endingAt: blankEnd)
        delayed.feed(0.021, ms: 400)
        #expect(delayed.gate.signalEnd == delayed.cursor && delayed.cuts.isEmpty)
        let end = delayed.cursor
        delayed.room(blocks: 5)
        #expect(delayed.cuts == [end + LiveSpeechGate.pauseSamples])
    }

    @Test(arguments: [0.0, 0.0001], [false, true])
    func returningRoomAfterNearSilenceSeparatesShortCommands(quiet: Double, fluctuating: Bool) {
        var input = Input()
        for _ in 0..<2 {
            input.feed(0.03, ms: 180)
            input.feed(quiet, ms: 300)
        }
        input.feed(quiet, ms: 16_000)
        #expect(input.cuts.count == 2 && input.gate.idle)

        if fluctuating {
            for _ in 0..<4 {
                for level in [0.00095, 0.00105, 0.001] { input.feed(level, ms: 10) }
            }
        } else {
            input.feed(0.00105, ms: 400)
        }
        for turn in 3...4 {
            let start = input.cursor
            input.feed(0.0021, ms: 120)
            #expect(input.gate.speaking == turn && input.gate.signalEnd == input.cursor)
            if turn == 4 { #expect(input.gate.latestStart == start) }
            let end = input.cursor
            input.feed(0.00105, ms: 300)
            #expect(input.cuts.count == turn && input.cuts.last == end + LiveSpeechGate.pauseSamples)
            #expect(input.gate.idle)
        }

        // A short word straight out of silence still owns its first sample.
        input.feed(quiet, ms: 600)
        let onset = input.cursor
        input.feed(0.00125, ms: 120)
        #expect(input.gate.latestStart == onset && input.gate.speaking == 5)
        input.feed(quiet, ms: 295)
        #expect(input.cuts.count == 5 && input.cuts.last == input.cursor)
    }

    @Test func mixedRoomFrameKeepsThePauseAndTheNextSoftOnset() {
        var input = Input()
        input.feed(0.0001, ms: 600)
        input.feed(0.00105, ms: 400)
        input.feed(0.0021, ms: 120)
        let end = input.cursor
        // 52 voiced samples and 108 room samples in one 10 ms window.
        input.feed(0.00148, ms: 10)
        input.feed(0.00105, ms: 290)
        #expect(input.cuts == [end + LiveSpeechGate.pauseSamples] && input.gate.idle)
        let next = input.cursor
        input.feed(0.0017, ms: 120)
        #expect(input.gate.latestStart == next && input.gate.speaking == 2)
        input.feed(0.00105, ms: 295)
        #expect(input.cuts == [end + LiveSpeechGate.pauseSamples, input.cursor])
    }

    @Test func lowContrastTailReleasesAndRearmsForASoftFollowUp() {
        var input = Input()
        // Only the onset contains 120 ms at the higher level. The lower
        // plateau is about 5 dB down, with no preceding room measurement.
        input.feed(0.016, ms: 120)
        input.feed(0.011, ms: 150)
        input.feed(0.0089, ms: 1800)
        #expect(input.edges == [.began(1), .quiet(1, finalize: true)])
        let next = input.cursor
        input.feed(0.015, ms: 240)
        #expect(input.gate.latestStart == next && input.gate.speaking == 2)
        let end = input.cursor
        input.feed(0.0089, ms: 295)
        #expect(input.cuts.count == 2 && input.cuts.last == end + LiveSpeechGate.pauseSamples)
        #expect(input.gate.idle)
    }

    @Test func fluctuatingRoomAfterFastSyllablesPreservesABreath() {
        var input = Input()
        for _ in 0..<24 {
            input.feed(0.0195, ms: 90)
            input.feed(0.009, ms: 30)
        }
        // A moderate spread defeats a comparison to the first block.
        for _ in 0..<11 {
            for level in [0.0064, 0.0075, 0.0089] { input.feed(level, ms: 30) }
        }
        input.feed(0.0195, ms: 300)
        #expect(input.edges == [.began(1)])
        for _ in 0..<32 {
            for level in [0.0089, 0.0075, 0.0064] { input.feed(level, ms: 30) }
        }
        #expect(input.edges == [.began(1), .quiet(1, finalize: true)])
        #expect(input.gate.idle)
    }

    @Test func isolatedTransientAndOngoingForegroundCannotQualifyAsRoom() {
        var input = Input()
        input.feed(0.009, ms: 300)
        input.feed(0.035, ms: 20)
        input.feed(0.009, ms: 3000)
        #expect(input.edges == [.began(1)] && input.gate.signalEnd == input.cursor)
        for _ in 0..<12 {
            input.feed(0.022, ms: 120)
            input.feed(0.009, ms: 240)
        }
        input.feed(0.022, ms: 120)
        #expect(input.edges == [.began(1)] && input.gate.signalEnd == input.cursor)
    }
}
#endif
