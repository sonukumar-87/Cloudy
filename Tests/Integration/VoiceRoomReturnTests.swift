#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// Scalar dBFS readings on the decoder clock. No audio or recognizer.
struct VoiceRoomReturnTests {
    private struct Input {
        var levels=SpeechLevels()
        var gate=LiveSpeechGate()
        var cursor=0
        var starts=[Int]()
        var cuts=[Int]()
        var calibrated=[Bool]()

        mutating func feed(_ db:Double,ms:Int) {
            let rms=pow(10.0,db/20)
            let end=cursor+ms*VoiceExcerpt.rate/1000
            while cursor<end {
                let next=min(end,cursor+gate.windowSamples)
                let reading=levels.observe(rms,samples:next-cursor,activity:gate)
                switch gate.hear(reading.signal,samples:cursor..<next) {
                case .began: starts.append(gate.latestStart ?? -1)
                case .quiet(_,true):
                    cuts.append(next)
                    calibrated.append(levels.calibratedQuiet)
                default: break
                }
                cursor=next
            }
        }

        mutating func room(ms:Int,phase:Int=0) {
            // A -43 dB center with isolated peaks well above the release threshold.
            let db:[Double]=[-45,-43,-42,-44,-43,-40,-43,-44,-42,-41,
                             -45,-43,-30,-44,-43,-40,-43,-44,-42,-41]
            for i in 0..<(ms/10) {feed(db[(i+phase)%db.count],ms:10)}
        }

        mutating func opening(blanks:Bool) {
            feed(-70,ms:1000)
            let readings:[Double]=[-33,-32,-31,-30,-32]
            for _ in 0..<8 {
                for _ in 0..<10 {
                    for db in readings {feed(db,ms:10)}
                }
                if blanks {gate.emptyPreview(endingAt:cursor)}
            }
        }
    }

    @Test func aFastBrokenOnsetKeepsTheFirstSampleAndBothVoicedMinimums() {
        for last in [20,30] {
            var input=Input()
            input.feed(-22,ms:30)
            input.feed(-60,ms:10)
            input.feed(-22,ms:20)
            #expect(input.starts.isEmpty)
            input.feed(-22,ms:10)
            #expect(input.starts == [0])
            input.feed(-60,ms:30)
            input.feed(-24,ms:30)
            input.feed(-60,ms:20)
            input.feed(-24,ms:last)
            let end=input.cursor
            input.feed(-60,ms:295)
            #expect(input.cuts == (last==30 ? [end+LiveSpeechGate.pauseSamples]:[]))
            #expect(input.gate.idle)
        }
    }

    @Test func multipleDipsCannotAccumulateAnOnset() {
        var input=Input()
        for _ in 0..<8 {
            input.feed(-24,ms:30)
            input.feed(-60,ms:10)
            input.feed(-24,ms:20)
            input.feed(-60,ms:60)
        }
        #expect(input.starts.isEmpty && input.gate.idle)
    }

    @Test func pairedRoomPeaksDoNotJoinCommandsAcrossAThreeSecondGap() {
        var input=Input()
        input.feed(-20,ms:1000)
        input.gate.noteCaption("Open Notes and",endingAt:input.cursor)
        let end=input.cursor
        for _ in 0..<30 {
            input.feed(-49,ms:80)
            input.feed(-37,ms:20)
        }
        input.feed(-49,ms:100)
        #expect(input.cuts.count == 1 && input.gate.idle)
        let gap=(input.cuts.first ?? input.cursor)-end
        #expect(gap >= VoiceExcerpt.rate*5/4 && gap < VoiceExcerpt.rate*2)
        let onset=input.cursor
        input.feed(-20,ms:180)
        input.feed(-49,ms:300)
        #expect(input.starts == [0,onset] && input.cuts.count == 2)
    }

    @Test func loudBlankOpeningRebasesWhenTheRoomGetsQuieter() {
        var input=Input()
        input.opening(blanks:true)
        #expect(input.calibrated == [true] && input.gate.idle)
        input.room(ms:1000)
        let onset=input.cursor
        input.feed(-36,ms:360)
        #expect(input.gate.latestStart == onset && input.gate.speaking == 2)
        let end=input.cursor
        input.room(ms:800)
        #expect(input.cuts.last == end+LiveSpeechGate.pauseSamples)
        #expect(input.calibrated == [true,false] && input.gate.idle)
    }

    @Test func elevatedLevelsAloneAreNotBlankEvidence() {
        var input=Input()
        input.opening(blanks:false)
        #expect(input.starts == [VoiceExcerpt.rate] && input.cuts.isEmpty)
        input.gate.noteCaption("Open Notes",endingAt:input.cursor)
        for _ in 0..<5 {
            input.feed(-32,ms:400)
            input.gate.emptyPreview(endingAt:input.cursor)
        }
        #expect(input.gate.signalEnd == input.cursor && !input.levels.calibratedQuiet)
    }

    @Test(arguments:[0,4,8])
    func fluctuatingTailSeparatesRepeatedCommands(phase:Int) {
        var input=Input()
        input.feed(-70,ms:1000)
        var expectedStarts=[Int]()
        for turn in 1...8 {
            expectedStarts.append(input.cursor)
            input.feed(-24,ms:300)
            input.feed(-16,ms:80)
            input.feed(-26,ms:220)
            let end=input.cursor
            input.gate.noteCaption("Open Notes",endingAt:end)
            input.room(ms:1000,phase:phase)
            #expect(input.cuts.count == turn && input.gate.idle)
            let delay=(input.cuts.last ?? input.cursor)-end
            if turn==1 {
                #expect(delay >= LiveSpeechGate.pauseSamples && delay <= VoiceExcerpt.rate*7/10)
            } else {
                #expect(delay == LiveSpeechGate.pauseSamples)
            }
        }
        #expect(input.starts == expectedStarts && !input.calibrated.contains(true))
    }

    @Test func aReturnToTheRoomStillAllowsTheWholeBreath() {
        var input=Input()
        input.feed(-22,ms:3000)
        input.gate.noteCaption("Open Notes and",endingAt:input.cursor)
        input.room(ms:1000)
        input.feed(-26,ms:400)
        #expect(input.starts == [0] && input.cuts.isEmpty)
        let end=input.cursor
        input.room(ms:1500)
        #expect(input.cuts == [end+VoiceExcerpt.rate*5/4])
        #expect(input.calibrated == [false] && input.gate.idle)
    }
}
#endif
