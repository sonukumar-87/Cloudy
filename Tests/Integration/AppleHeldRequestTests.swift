#if SWIFT_PACKAGE
import CoreMedia
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct AppleHeldRequestTests {
    /// Advance only the sample clock. Bind the real delivery callbacks without
    /// starting a recognizer, opening an input or generating speech.
    @MainActor private final class Hold {
        let session=VoiceSession()
        let caption=VoiceCaption(locale:Locale(identifier:"en_US"),engine:.apple)
        var held=ComposerSession.HeldUtterance()
        var misses=0
        var finals=[String]()

        init() throws {
            session.explicitlyAddressed=true
            let bound=session.bindDecoder(caption)
            try #require(bound)
            session.onWords={ [weak self] _,words in
                self?.finals.append(words)
                self?.held.append(words)
            }
            session.onEmptyResult={ [weak self] in
                self?.misses+=1
                self?.held.reject("Missed part")
            }
        }
        @discardableResult func advance(_ count:Int,signal:Bool=true)->Range<Int> {
            let span=caption.feed(Data(count:count*2),rate:16000)
            session.observeSpeech(signal,samples:span) {
                self.caption.recordPause(signalEnd:self.session.activity.signalEnd)
            }
            return span
        }
        func pause() {advance(session.activity.untilPause,signal:false)}
        func emit(_ words:String,_ span:Range<Int>,final:Bool) {
            let range=CMTimeRange(start:CMTime(value:Int64(span.lowerBound),timescale:16000),
                                  duration:CMTime(value:Int64(span.count),timescale:16000))
            caption.emit(AttributedString(words),range:range,final:final)
        }
        func release() async {
            caption.retireApple(through:session.activity.submitted)
            await session.waitForCaptions()
        }
    }

    @Test(arguments:[false,true],[false,true])
    func unfinishedCorrectionRejectsTheEntireHold(paused:Bool,lateFirst:Bool) async throws {
        let input=try Hold()
        defer {input.session.stop()}
        let first=input.advance(12000)
        if !lateFirst {input.emit("Open Notes",first,final:true)}
        input.pause()
        let second=input.advance(16000)
        input.emit("Actually open Calendar",second,final:false)
        if lateFirst {input.emit("Open Notes",first,final:true)}
        if paused {
            input.pause()
            input.advance(3200,signal:false)
        }
        await input.session.waitForCaptions()
        #expect(input.held.words=="Open Notes" && input.misses==0)
        await input.release()
        await input.release()
        #expect(input.finals==["Open Notes"])
        #expect(input.misses==1)
        #expect(input.held.words.isEmpty && input.held.issue != nil)
    }

    @Test(arguments:[false,true])
    func singleFinalSurvivesSilenceAndHarmlessPreview(preview:Bool) async throws {
        let input=try Hold()
        defer {input.session.stop()}
        let first=input.advance(12000)
        input.pause()
        if preview {input.emit("open  notes",0..<12400,final:false)}
        input.emit("Open Notes.",first,final:true)
        if preview {input.emit("Open Notes.",0..<12500,final:false)}
        input.advance(3200,signal:false)
        await input.release()
        await input.release()
        #expect(input.misses==0 && input.held.words=="Open Notes.")
        #expect(input.finals==["Open Notes."])
    }

    @Test(arguments:[false,true])
    func laterFinalCanResolveItsPreviewUntilRelease(paused:Bool) async throws {
        let input=try Hold()
        defer {input.session.stop()}
        let first=input.advance(12000)
        input.emit("Open Notes",first,final:true)
        input.pause()
        let second=input.advance(16000)
        input.emit("Actually open",second,final:false)
        if paused {input.pause()}
        input.emit("Actually open Calendar",second,final:true)
        await input.release()
        await input.release()
        #expect(input.finals==["Open Notes","Actually open Calendar"])
        #expect(input.misses==0 && input.held.words=="Open Notes Actually open Calendar")
    }

    @Test func previewInSilenceCannotClaimLaterSound() async throws {
        let input=try Hold()
        defer {input.session.stop()}
        let first=input.advance(12000)
        input.emit("Open Notes",first,final:true)
        input.pause()
        let gap=input.advance(3200,signal:false)
        input.emit("Notes",gap,final:false)
        input.advance(2400)
        input.pause()
        await input.release()
        #expect(input.misses==0 && input.held.words=="Open Notes")
    }

    @Test func standalonePreviewNeverBecomesARequest() async throws {
        let input=try Hold()
        defer {input.session.stop()}
        input.emit("Open Notes",input.advance(12000),final:false)
        input.pause()
        await input.release()
        #expect(input.finals.isEmpty && input.misses==0 && input.held.words.isEmpty)
    }

    @Test(arguments:[false,true])
    func heldOpeningQualifierMustResolveBeforeTheSuffix(resolved:Bool) async throws {
        let input=try Hold()
        defer {input.session.stop()}
        let first=input.advance(12000)
        input.emit("Do not",first,final:false)
        input.pause()
        let second=input.advance(12000)
        input.emit("Open Mail",second,final:false)
        if resolved {input.emit("Do not",first,final:true)}
        input.pause()
        input.emit("Open Mail",second,final:true)
        await input.session.waitForCaptions()
        // Key-up checks completeness before the composer may use these words.
        #expect(input.held.words == (resolved ? "Do not Open Mail":"Open Mail"))
        let complete=input.caption.retireApple(through:input.session.activity.submitted)
        #expect(complete == resolved)
    }

    @Test func handsFreePreviewDoesNotInvalidateIndependentFinals() async throws {
        let input=try Hold()
        defer {input.session.stop()}
        input.session.explicitlyAddressed=false
        input.session.personalSpeech={_ in false}
        input.emit("Open Notes",input.advance(12000),final:true)
        input.pause()
        input.emit("Actually open Calendar",input.advance(16000),final:false)
        input.pause()
        input.emit("Open Mail",input.advance(12000),final:true)
        input.pause()
        await input.session.waitForCaptions()
        #expect(input.misses==0 && input.finals==["Open Notes","Open Mail"])
    }
}
#endif
