#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// Sample positions, scalar level observations and text only.
struct HandsFreeFinishTests {
    private let rate=VoiceExcerpt.rate

    @Test func persistentSignalNeedsAnExplicitCutAndKeepsTheTail() throws {
        var gate=LiveSpeechGate(),levels=SpeechLevels()
        var cursor=0,edges=[LiveSpeechGate.Edge]()
        func advance(to limit:Int) {
            while cursor<limit {
                let next=min(limit,cursor+gate.windowSamples)
                // Alternating foreground levels never settle into a quieter room band.
                let level=(cursor/(rate/10)).isMultiple(of:2) ? 0.024:0.042
                let result=levels.observe(level,samples:next-cursor,activity:gate)
                if let edge=gate.hear(result.signal,samples:cursor..<next) {edges.append(edge)}
                cursor=next
            }
        }
        advance(to:rate)
        gate.noteCaption("Open Notes",endingAt:cursor)
        gate.offerFinish(true,for:1)
        #expect(gate.finishOption==nil)
        advance(to:2*rate)
        let id=try #require(gate.finishOption)
        advance(to:60*rate)
        #expect(edges == [.began(1)])
        #expect(gate.takeFinish()==nil)
        #expect(gate.finishOption==id)
        gate.requestFinish(id)
        gate.requestFinish(id)
        #expect(gate.finishOption==nil)
        advance(to:61*rate)
        gate.recordSubmission(through:cursor+17) // partial detector window
        let result=gate.takeFinish()
        let cut=try #require(result)
        #expect(cut.turn==1 && cut.end==cursor+17)
        #expect(gate.idle && gate.takeFinish()==nil)
        #expect(gate.hear(true,samples:cut.end..<(cut.end+rate)) == .began(2))
        #expect(gate.final(endingAt:cut.end)==nil)
        #expect(gate.speaking==2)
    }

    @Test func bufferedPauseWinsAndClickCannotCutTheNextRequest() throws {
        var gate=LiveSpeechGate()
        let end=2*rate
        _=gate.hear(true,samples:0..<end)
        gate.noteCaption("Open Notes",endingAt:end)
        gate.offerFinish(true,for:1)
        let id=try #require(gate.finishOption)
        gate.requestFinish(id)
        let next=end+LiveSpeechGate.pauseSamples
        #expect(gate.hear(false,samples:end..<next) == .quiet(1,finalize:true))
        _=gate.hear(true,samples:next..<(next+end))
        gate.offerFinish(true,for:2)
        gate.requestFinish(id)
        #expect(gate.takeFinish()==nil)
        #expect(gate.speaking==2 && gate.finishOption != nil)
    }

    @Test func rejectedPreviewAndInputReplacementInvalidateOldControls() throws {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<(2*rate))
        #expect(gate.finishOption==nil)
        gate.offerFinish(true,for:1)
        let id=try #require(gate.finishOption)
        gate.offerFinish(false,for:1)
        gate.offerFinish(true,for:1)
        gate.requestFinish(id)
        #expect(gate.takeFinish()==nil)
        let current=try #require(gate.finishOption)
        gate.requestFinish(current)
        gate=LiveSpeechGate(after:gate.nextID)
        _=gate.hear(true,samples:0..<(2*rate))
        gate.offerFinish(true,for:1)
        #expect(gate.finishOption==nil)
        gate.offerFinish(true,for:2)
        gate.requestFinish(current)
        #expect(gate.takeFinish()==nil && gate.confirmed)
    }

    @Test func finalizationDoesNotCompleteADanglingClause() {
        let prefix="Type "+String(repeating:"é",count:3895)+" and"
        #expect(prefix.utf8.count==7799)
        #expect(SpeechPhrase.completion(prefix,plan:.ordinary) == .needsMore)
        #expect(SpeechPhrase.completion(prefix+".",plan:.ordinary) == .tooLong)
        #expect(SpeechPhrase.completion(prefix+" stop",plan:.later("")) == .tooLong)
        #expect(SpeechPhrase.completion("Open Notes",plan:.ordinary) == .ready)
    }
}
#endif
