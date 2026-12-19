#if SWIFT_PACKAGE
import Foundation
import AVFoundation
import CoreMedia
import Speech
import Synchronization
import Testing
@testable import DesktopAssistant

// These fixtures launch the same local speech worker and use the same
// system recognition resources. Keep their deadlines independent. The
// concurrent input, cancellation and back-to-back turns inside tests remain.
@Suite(.serialized)
@MainActor struct LocalSpeechTests {
    #if DEBUG || CLOUDY_ACOUSTIC_CHECK
    @Test func acousticProbeSeesWarmAndColdReadinessAfterAttaching() async throws {
        for warm in [false,true] {
            let worker=LocalCaptionStream(decode:{_ in ""})
            let caption=VoiceCaption(engine:.parakeet,injected:worker)
            let session=VoiceSession()
            if warm {caption.prepare();try await worker.drain()}
            #expect(!caption.listeningReady)
            session.attachDecoder(caption)
            if warm {#expect(caption.listeningReady)}
            try await worker.drain()
            #expect(caption.listeningReady)
            session.stop()
            #expect(!caption.listeningReady)
        }
    }
    #endif
    nonisolated private static var root:URL {URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()}

    // Drive Apple result delivery on the sample clock without starting a
    // recognizer. The same callbacks receive missing, partial and final turns.
    @MainActor private final class AppleResults {
        let caption=VoiceCaption(locale:Locale(identifier:"en_US"),engine:.apple)
        var turn=DictationTurn()
        var events=[String]()
        var finalEnds=[Int]()
        init() {
            caption.empty={ [weak self] end in self?.events.append("missing \(end)") }
            caption.update={ [weak self] text,final,_,end in
                if final,let end {self?.finalEnds.append(end)}
                self?.events.append((final ? "final " : "preview ")+text)
            }
        }
        func send(_ words:String,_ samples:Range<Int>,final:Bool,active:Bool=true) {
            let result=turn.receive(words,samples:samples,final:final){_,_ in active}
            caption.publishApple(result)
        }
    }

    @Test func appleUntimedFinalCannotStrandTheNextMissingTurn() throws {
        let voice=VoiceSession()
        defer {voice.stop()}
        let caption=VoiceCaption(locale:Locale(identifier:"en_US"),engine:.apple)
        let bound=voice.bindDecoder(caption)
        try #require(bound)
        let missing=try #require(caption.appleMissing)
        var holds=[Bool](),turns=[Int](),misses=0
        voice.holdChanged={holds.append($0)}
        voice.onWords={turn,_ in turns.append(turn)}
        voice.onEmptyResult={misses+=1}
        // An Apple final with no usable range counts as a transcript
        // even when the local gate has never seen an onset.
        voice.receiveCaption("Open Notes",final:true)
        voice.observeSpeech(true,samples:0..<3200) {}
        voice.receiveCaption("Cloudy, stop",final:false,endingAt:3200)
        let cut=3200+LiveSpeechGate.pauseSamples
        voice.observeSpeech(false,samples:3200..<cut) {}
        missing(cut)
        missing(cut)
        #expect(holds==[true,false] && misses==1 && !voice.hasNewerPreview(than:0))
        voice.observeSpeech(true,samples:cut..<(cut+3200)) {}
        voice.receiveCaption("Open Notes",final:true,endingAt:cut+3200)
        #expect(turns==[1,3] && voice.activity.idle)
    }

    @Test(arguments:[false,true])
    func olderFinalReleasesOnlyItsOwnInterruption(newerHolds:Bool) {
        let voice=VoiceSession()
        defer {voice.stop()}
        var holds=[Bool](),visible=""
        voice.onDisplay={_,text,_ in visible=text}
        voice.holdChanged={holds.append($0)}
        voice.reception={text,_ in .init(accept:true,hold:text=="Stop" || newerHolds)}
        voice.observeSpeech(true,samples:0..<3200) {}
        voice.receiveCaption("Stop",final:false,endingAt:3200)
        let cut=3200+LiveSpeechGate.pauseSamples
        voice.observeSpeech(false,samples:3200..<cut) {}
        voice.observeSpeech(true,samples:cut..<(cut+3200)) {}
        voice.receiveCaption("Open Notes",final:false,endingAt:cut+3200)
        voice.receiveCaption("Stop",final:true,endingAt:3200)
        #expect(visible=="Open Notes" && voice.activity.confirmed)
        #expect(holds == (newerHolds ? [true] : [true,false]))
        voice.receiveCaption("Open Notes",final:true,endingAt:cut+3200)
        #expect(visible.isEmpty && holds==[true,false])
    }

    @Test(arguments:[false,true],[false,true])
    func appleFirstFinalSurvivesTheNextPreview(firstPreview:Bool,repeated:Bool) {
        let next=repeated ? "Open Notes":"Open Calendar"
        for previewFirst in [false,true] {
            let input=AppleResults()
            if firstPreview {input.send("Open Notes",0..<12000,final:false)}
            #expect(input.turn.pause(signalEnd:12000,through:16720)==nil)
            #expect(input.turn.finished(through:16720)==nil)
            input.events.removeAll()
            if previewFirst {input.send(next,20000..<30000,final:false)}
            input.send("Open Notes",0..<12000,final:true,active:false)
            if !previewFirst {input.send(next,20000..<30000,final:false)}
            #expect(input.turn.pause(signalEnd:32000,through:36720)==nil)
            input.send(next,20000..<32000,final:true,active:false)
            let earlier=["final Open Notes","preview "+next]
            let expected=previewFirst ? Array(earlier.reversed()):earlier
            #expect(input.events==expected+["final "+next])
            #expect(input.finalEnds==[12000,32000])
        }
    }

    @Test(arguments:[12719,12720,12721,12880,12960])
    func appleLateFinalCannotCloseTheNextGate(end:Int) {
        var gate=LiveSpeechGate()
        let input=AppleResults()
        _=gate.hear(true,samples:0..<8000)
        input.send("Open Notes",0..<8000,final:false)
        #expect(gate.hear(false,samples:8000..<12720) == .quiet(1,finalize:true))
        _=input.turn.pause(signalEnd:8000,through:12720)
        _=gate.hear(true,samples:12720..<20720)
        input.send("Open Mail",12960..<20720,final:false)
        input.events.removeAll()
        input.send("Open Notes",0..<end,final:false)
        for _ in 0..<2 {input.send("Open Notes",0..<end,final:true)}
        #expect(input.events==["final Open Notes"])
        #expect(input.finalEnds==[min(end,12720)])
        for sample in input.finalEnds {_=gate.final(endingAt:sample)}
        #expect(gate.speaking==2)
        input.send("Open Mail",12960..<20720,final:true,active:gate.confirmed)
        #expect(input.finalEnds.count==1)
        #expect(gate.hear(false,samples:20720..<25440) == .quiet(2,finalize:true))
        let second=input.turn.pause(signalEnd:20720,through:25440)
        #expect(second?.words=="Open Mail" && second?.samples==12960..<20720)
        #expect(input.turn.finished(through:25440)==nil)
    }

    @Test(arguments:[12961,18000,20720,40000])
    func appleAmbiguousSpanRetiresOnlyItsOwnPause(end:Int) {
        let input=AppleResults()
        _=input.turn.pause(signalEnd:8000,through:12720)
        input.send("Open Notes",12960..<20720,final:false)
        input.events.removeAll()
        for _ in 0..<2 {input.send("Open Notes",0..<end,final:true)}
        #expect(input.events==["missing 12720"])
        #expect(input.turn.finished(through:12720)==nil)
        input.send("Open Notes",12960..<20720,final:true)
        #expect(input.finalEnds.isEmpty)
        let next=input.turn.pause(signalEnd:20720,through:25440)
        #expect(next?.words=="Open Notes" && next?.samples==12960..<20720)
    }

    @Test(arguments:[14320,14321])
    func applePaddingHasABoundEvenBeforeAnotherPreview(end:Int) {
        let input=AppleResults()
        _=input.turn.pause(signalEnd:8000,through:12720)
        input.send("Stop",0..<end,final:true)
        #expect(input.events == (end==14320 ? ["final Stop"]:["missing 12720"]))
        #expect(input.finalEnds == (end==14320 ? [12720]:[]))
        input.send("Open Mail",12720..<20720,final:true)
        #expect(input.turn.pause(signalEnd:20720,through:25440)?.samples==12720..<20720)
    }

    @Test func appleLongOverlapCannotConsumeAPausedCorrectionOrLaterTurn() {
        let input=AppleResults()
        _=input.turn.pause(signalEnd:8000,through:12720)
        input.send("Open Mail instead",12960..<23000,final:false)
        _=input.turn.pause(signalEnd:23000,through:43000)
        input.send("Open Notes",44000..<52000,final:false)
        input.events.removeAll()
        input.send("Stop",0..<50000,final:true)
        input.send("Open Mail",12960..<20720,final:true,active:false)
        #expect(input.turn.finished(through:43000)==nil)
        #expect(input.events==["missing 12720"])
        input.send("instead open Calendar",20720..<23000,final:true,active:false)
        input.send("Open Notes",44000..<52000,final:true)
        #expect(input.finalEnds==[23000])
        #expect(input.events==["missing 12720","final Open Mail instead open Calendar","preview Open Notes"])
        #expect(input.turn.pause(signalEnd:52000,through:56720)?.words=="Open Notes")
    }

    @Test func appleRetiredCorrectionCannotReturnAcrossItsCut() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<8000,final:false)
        input.send("Open Notes",0..<6200,final:true)
        _=input.turn.pause(signalEnd:8000,through:12720)
        input.events.removeAll()
        input.send("Open Mail",12960..<20720,final:false)
        input.send("Stop",6200..<12880,final:true)
        #expect(input.events==["missing 12720","preview Open Mail"])
        input.send("Open Mail",12960..<20720,final:true)
        #expect(input.turn.pause(signalEnd:20720,through:25440)?.words=="Open Mail")
    }

    @Test func appleLateFirstFinalLeavesTheNextCorrectionIntact() {
        let input=AppleResults()
        #expect(input.turn.pause(signalEnd:12000,through:16720)==nil)
        input.send("Open Calendar instead",20000..<35000,final:false)
        input.send("Open Notes",0..<12000,final:true,active:false)
        input.send("Open Calendar",20000..<32000,final:true)
        #expect(input.turn.pause(signalEnd:35000,through:39720)==nil)
        #expect(input.turn.finished(through:39720)==nil)
        // The final tail straddles the last committed run. Its old timed
        // words have already been trimmed by CaptionBoundary.
        input.send("instead open Mail",31000..<35400,final:true,active:false)
        #expect(input.events==["preview Open Calendar instead","final Open Notes",
                               "preview Open Calendar","final Open Calendar instead open Mail"])
        #expect(input.finalEnds==[12000,35400])
    }

    @Test func appleOlderCorrectionCanArriveAfterANewerPreviewBeforeRetirement() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<14400,final:false)
        #expect(input.turn.pause(signalEnd:14400,through:19120)==nil)
        input.send("Open Calendar",22000..<32000,final:false)
        input.events.removeAll()
        // Neither turn had a final when the second preview arrived.
        input.send("Open Notes",0..<12000,final:true,active:false)
        #expect(input.turn.finished(through:19120)==nil)
        #expect(input.events.isEmpty)
        input.send("instead open Mail",11000..<15000,final:true,active:false)
        input.send("Open Calendar",22000..<32000,final:true,active:false)
        #expect(input.events==["final Open Notes instead open Mail","final Open Calendar"])
    }

    @Test(arguments:[false,true])
    func appleRetiredCorrectionReportsItsPauseBeforeTheNextPreview(pauseFirst:Bool) {
        let input=AppleResults()
        input.send("Open Notes instead",0..<14400,final:false)
        if pauseFirst {#expect(input.turn.pause(signalEnd:14400,through:19120)==nil)}
        input.send("Open Notes",0..<12000,final:true,active:!pauseFirst)
        if !pauseFirst {#expect(input.turn.pause(signalEnd:14400,through:19120)==nil)}
        #expect(input.turn.finished(through:19120)==nil)
        #expect(input.turn.recoverFinal(through:64000,at:.now.advanced(by:.seconds(3)))==nil)
        #expect(input.events.allSatisfy{$0.hasPrefix("preview ")})
        input.events.removeAll()
        input.send("Open Calendar",22000..<32000,final:false)
        input.send("instead",12000..<14400,final:true,active:false)
        input.send("instead open Mail",11000..<17000,final:true,active:false)
        input.send("Open Notes",0..<12000,final:true,active:false)
        input.send("Open Notes instead",0..<14400,final:false)
        #expect(input.turn.finished(through:19120)==nil)
        input.send("Open Calendar",22000..<32000,final:true,active:false)
        #expect(input.events==["missing 19120","preview Open Calendar","final Open Calendar"])
    }

    @Test func appleExpiringAPauseCannotPromoteOrRestartItsIncompletePrefix() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<14400,final:false)
        input.send("Open Notes",0..<12000,final:true)
        #expect(input.turn.pause(signalEnd:14400,through:19120)==nil)
        input.events.removeAll()
        var expired=[Int]()
        for n in 1...32 {
            let end=19120+n*32000
            let result=input.turn.pause(signalEnd:end-4720,through:end){expired.append($0)}
            #expect(result==nil)
        }
        #expect(expired==[19120])
        #expect(input.turn.finished(through:19120)==nil)
        input.send("instead open Mail",11000..<15000,final:true,active:false)
        input.send("Open Calendar",1060000..<1072000,final:true,active:false)
        #expect(input.events==["final Open Calendar"])
    }

    @Test func appleDelayedDraftCannotReplaceANewerPausedPreview() {
        let input=AppleResults()
        #expect(input.turn.pause(signalEnd:12000,through:16720)==nil)
        input.send("Open Calendar instead",20000..<35000,final:false)
        #expect(input.turn.pause(signalEnd:35000,through:39720)==nil)
        input.send("Open Notes",0..<12000,final:false)
        input.send("Open Notes",0..<12000,final:true,active:false)
        input.send("Open Calendar",20000..<32000,final:true,active:false)
        #expect(input.turn.finished(through:39720)==nil)
        input.send("Open Mail",41000..<52000,final:true,active:false)
        #expect(input.events==["preview Open Calendar instead","final Open Notes",
                               "preview Open Calendar","missing 39720","final Open Mail"])
    }

    @Test func appleRetiredCorrectionUsesItsOwnCutBeforeADirectFinal() {
        let input=AppleResults()
        input.send("Open Notes",0..<12000,final:true)
        input.send("actually open Safari",12000..<23000,final:false)
        #expect(input.turn.pause(signalEnd:23000,through:43000)==nil)
        // The detector is two pauses ahead of the recognizer.
        #expect(input.turn.pause(signalEnd:49000,through:53720)==nil)
        input.events.removeAll()
        input.send("Stop",56000..<62000,final:true)
        input.send("Stop",56000..<62000,final:true)
        #expect(input.events==["missing 43000","final Stop"])
    }

    private func appleWithTwoPendingCuts(correction:Bool) -> AppleResults {
        let input=AppleResults()
        if correction {input.send("Open Notes instead",0..<8000,final:false)}
        input.send("Open Notes",0..<6200,final:true)
        // The first final ends too early for the pause to commit it. Both
        // pauses have arrived before the analyzer returns its next final.
        let first=input.turn.pause(signalEnd:8000,through:12720)
        let second=input.turn.pause(signalEnd:20720,through:25440)
        #expect(first==nil && second==nil)
        input.events.removeAll()
        return input
    }

    @Test(arguments:[false,true])
    func appleOverrunPreservesTheEarlierFinalOrMissInOrder(correction:Bool) {
        let input=appleWithTwoPendingCuts(correction:correction)
        let first=correction ? "missing 12720":"final Open Notes"
        // The second final exceeds its pause by more than 100 ms.
        for _ in 0..<2 {input.send("Open Mail",12960..<27200,final:true,active:false)}
        input.caption.publishApple(input.turn.retire(through:27200))
        #expect(input.events==[first,"missing 25440"])
        input.send("Open Calendar",28000..<36000,final:true,active:false)
        #expect(input.events==[first,"missing 25440","final Open Calendar"])
    }

    @Test(arguments:[false,true])
    func appleDeliveryStopsBetweenTwoMisses(cancel:Bool) async {
        let task=Task { @MainActor in
            let input=appleWithTwoPendingCuts(correction:true)
            defer {input.caption.stop()}
            var ends=[Int]()
            input.caption.empty={ end in
                ends.append(end)
                if cancel {withUnsafeCurrentTask {$0?.cancel()}}
                else {input.caption.stop()}
            }
            input.send("Open Mail",12960..<27200,final:true,active:false)
            return ends
        }
        let ends=await task.value
        #expect(ends==[12720])
    }

    @Test(arguments:[false,true])
    func heldAppleCorrectionUsesThePauseBeforeTrailingSilence(finalAfterPause:Bool) throws {
        let session=VoiceSession()
        defer {session.stop()}
        let caption=VoiceCaption(locale:Locale(identifier:"en_US"),engine:.apple)
        let bound=session.bindDecoder(caption)
        try #require(bound)
        var misses=0,ends=[Int](),finals=[String]()
        session.onEmptyResult={misses+=1}
        let missing=try #require(caption.appleMissing)
        caption.appleMissing={end in ends.append(end);missing(end)}
        caption.update={words,final,_,_ in if final {finals.append(words)}}

        // Only advance the sample clock. The onset and Apple hypotheses
        // are explicit, with no microphone or recognizer running.
        let span=caption.feed(Data(count:8000*2),rate:16000)
        session.observeSpeech(true,samples:span) {}
        func result(_ words:String,_ end:Int64,final:Bool) {
            let range=CMTimeRange(start:.zero,duration:CMTime(value:end,timescale:16000))
            caption.emit(AttributedString(words),range:range,final:final)
        }
        result("Open Notes instead",8000,final:false)
        if !finalAfterPause {result("Open Notes",6200,final:true)}
        let quiet=session.activity.untilPause
        let cut=span.upperBound+quiet
        session.consumeHeldPacket(Data(count:(quiet+320)*2),rate:16000)
        #expect(session.activity.idle && session.activity.submitted==cut+320)
        if finalAfterPause {result("Open Notes",6200,final:true)}
        #expect(ends.isEmpty && finals.isEmpty)
        for _ in 0..<2 {caption.retireApple(through:session.activity.submitted)}
        #expect(ends==[cut] && misses==1 && finals.isEmpty)
    }

    @Test(arguments:[false,true])
    func appleStopRetiresPendingPrefixAndLateTiming(cumulative:Bool) {
        let caption=VoiceCaption(engine:.apple)
        defer {caption.stop()}
        func range(_ start:Int64,_ end:Int64)->CMTimeRange {
            .init(start:.init(value:start,timescale:16000),duration:.init(value:end-start,timescale:16000))
        }
        var finals=[String]()
        caption.update={words,final,_,_ in if final {finals.append(words)}}
        caption.inSpeech={_,_ in true}
        _=caption.feed(Data(count:16000),rate:16000)
        caption.beganSpeech(at:0)
        var old=AttributedString("Open Mail ")
        old.audioTimeRange=range(0,6000)
        caption.emit(old,range:range(0,6000),final:true)
        caption.retireSpeech(through:8000)
        _=caption.feed(Data(count:16000),rate:16000)
        caption.beganSpeech(at:8000)
        caption.inSpeech={_,_ in false}
        caption.emit(AttributedString("Stop"),range:.invalid,final:true)
        caption.emit(AttributedString("Open Mail"),range:range(0,8000),final:true)
        caption.emit(AttributedString("Open Mail"),range:range(0,16000),final:true)
        var fresh=AttributedString("Open Notes")
        fresh.audioTimeRange=range(8000,14000)
        caption.emit(cumulative ? old+fresh : fresh,range:range(cumulative ? 0:8000,14000),final:true)
        #expect(finals==["Open Notes"])
    }

    @Test func appleOverlappingTailCanStillCompleteAfterAPauseDrain() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<16000,final:false)
        input.send("Open Notes",0..<12000,final:true)
        #expect(input.turn.pause(signalEnd:17500,through:22220)==nil)
        #expect(input.turn.finished(through:22220)==nil)
        input.events.removeAll()
        // CaptionBoundary already removed any fully committed timed runs.
        input.send("instead open Calendar",11000..<17500,final:true,active:false)
        input.send("Open Mail",24000..<32000,final:true,active:false)
        #expect(input.events==["final Open Notes instead open Calendar","final Open Mail"])
    }

    @Test func appleOlderDraftCannotEraseTheCorrection() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<14400,final:false)
        input.send("Open Notes",0..<12800,final:false)
        #expect(input.events==["preview Open Notes instead"])
        input.send("Open Notes",0..<12000,final:true)
        #expect(input.turn.pause(signalEnd:12480,through:17200)==nil)
        input.events.removeAll()
        input.send("Open Mail",18000..<32000,final:true,active:false)
        #expect(input.events==["missing 17200","final Open Mail"])
    }

    @Test func appleEndOfInputRetiresAnUnresolvedPrefixOnlyOnce() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<14400,final:false)
        input.send("Open Notes",0..<12000,final:true)
        input.events.removeAll()
        for _ in 0..<2 {input.caption.publishApple(input.turn.retire(through:16000))}
        input.send("instead",12000..<14400,final:true,active:false)
        #expect(input.events==["missing 16000"])
    }

    @Test func appleSameTurnInterruptionReplacesThePrefixWithoutAMiss() {
        let input=AppleResults()
        input.send("Open Notes instead",0..<14400,final:false)
        input.send("Open Notes",0..<12000,final:true)
        input.events.removeAll()
        input.send("Stop",11800..<16000,final:true)
        input.caption.publishApple(input.turn.retire(through:16000))
        #expect(input.events==["final Stop"])
    }

    @Test func appleStalePreviewAloneCannotRetireTheNextRequest() {
        let input=AppleResults()
        #expect(input.turn.pause(signalEnd:12480,through:17200)==nil)
        input.send("Open Notes instead",0..<24000,final:false)
        input.events.removeAll()
        input.send("Open Mail",18000..<23000,final:false)
        input.send("Open Mail",18000..<22500,final:true,active:false)
        #expect(input.events==["preview Open Mail","final Open Mail"])
    }

    @Test func onlyInstalledEnglishDefaultsToParakeet() {
        let english=Locale(identifier:"en_IN"), hindi=Locale(identifier:"hi_IN")
        #expect(LocalSpeechEngine.resolved("",locale:english,installed:true) == .parakeet)
        #expect(LocalSpeechEngine.resolved("automatic",locale:hindi,installed:true) == .apple)
        #expect(LocalSpeechEngine.resolved("automatic",locale:english,installed:false) == .apple)
        #expect(LocalSpeechEngine.resolved("apple",locale:english,installed:true) == .apple)
    }

    @Test(arguments:[0,50],[false,true])
    func softFollowUpAfterTheRoomQuietsDuringAPause(extraQuietMS:Int,roomReturns:Bool) {
        var gate=LiveSpeechGate(),levels=SpeechLevels(),cursor=0
        var edges=[LiveSpeechGate.Edge]()
        func observe(_ rms:Double,forMS ms:Int) {
            let limit=cursor+ms*VoiceExcerpt.rate/1000
            while cursor<limit {
                let end=min(limit,cursor+gate.windowSamples)
                let level=levels.observe(rms,samples:end-cursor,activity:gate)
                if let edge=gate.hear(level.signal,samples:cursor..<end) {edges.append(edge)}
                cursor=end
            }
        }
        observe(0.003,forMS:200) // Establish the initial room level.
        observe(0.020,forMS:500)
        gate.noteCaption("Open Notes",endingAt:cursor)
        // A brief return to the old room level must not restart the pause.
        observe(0.0005,forMS:100)
        observe(roomReturns ? 0.003:0.0005,forMS:100)
        observe(0.0005,forMS:95)
        #expect(edges == [.began(1),.quiet(1,finalize:true)])

        // The pause itself contained more than 50 ms of near-silence.
        observe(0.0005,forMS:extraQuietMS)
        let onset=cursor
        observe(0.004,forMS:400)
        #expect(gate.latestStart==onset && gate.speaking==2)
        observe(0.0005,forMS:295)
        #expect(edges == [.began(1),.quiet(1,finalize:true),.began(2),.quiet(2,finalize:true)])
    }

    @Test(arguments:[0.0012,0.002,0.004])
    func lowSteadyTailLetsASecondCommandStart(voice:Double) {
        var gate=LiveSpeechGate(),levels=SpeechLevels(),cursor=0
        var edges=[LiveSpeechGate.Edge]()
        func observe(_ rms:Double,forMS ms:Int) {
            let limit=cursor+ms*VoiceExcerpt.rate/1000
            while cursor<limit {
                let end=min(limit,cursor+gate.windowSamples)
                let level=levels.observe(rms,samples:end-cursor,activity:gate)
                if let edge=gate.hear(level.signal,samples:cursor..<end) {edges.append(edge)}
                cursor=end
            }
        }
        observe(0.0004,forMS:300)
        observe(voice,forMS:600)
        gate.noteCaption("Open Notes",endingAt:cursor)
        observe(0.0008,forMS:1900)
        #expect(edges == [.began(1),.quiet(1,finalize:true)])
        observe(0.003,forMS:500)
        #expect(gate.speaking==2)
    }

    @Test func shortQuietAnswerUsesOnlyTheTailFromItsOwnPause() throws {
        for blocks in 12...14 {
            var window=CaptionAudio()
            let end=320*blocks
            var frames=[Int16](repeating:40,count:end)
            for i in 0..<(4*320) {frames[i]=17}
            frames.append(contentsOf:repeatElement(0,count:4800-end))
            window.append(frames)
            window.speech.begin(0)
            window.speech.close(signalEnd:end,through:4800)
            let excerpt=window.excerpt(samples:0..<end,final:true)
            let clip=try #require(excerpt)
            #expect(clip.voicedSeconds>=0.24)
            #expect(window.excerpt(samples:0..<4800,final:true)==nil)
        }
    }

    @Test func delayedHalfSecondPreviewCannotCutOffThreeSecondsOfSpeech() async {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<8_000)
        let previewEnd=gate.signalEnd
        // The main actor cannot release this result until the first await.
        let delayed=Task { @MainActor in
            gate.noteCaption("Open Notes",endingAt:previewEnd)
            return gate.untilPause
        }
        _=gate.hear(true,samples:8_000..<48_000)
        _=gate.hear(false,samples:48_000..<49_600)
        #expect(gate.untilPause==18_400)
        let remaining=await delayed.value
        #expect(remaining==18_400) // 1,150 ms left after 100 ms of quiet
        #expect(gate.hear(false,samples:49_600..<67_999)==nil)
        #expect(gate.hear(false,samples:67_999..<68_000) == .quiet(1,finalize:true))
    }

    @Test(arguments:[false,true])
    func backwardsPreviewCannotChangeTheNewerDeadline(needsBreath:Bool) {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<9_600)
        // Both results are recent. Only their order distinguishes them.
        gate.noteCaption(needsBreath ? "Open Notes and":"Open Notes",endingAt:9_600)
        _=gate.hear(false,samples:9_600..<11_200)
        let expected=needsBreath ? 18_400:3_120
        #expect(gate.untilPause==expected)
        gate.noteCaption(needsBreath ? "Open Notes":"Open Notes and",endingAt:8_000)
        #expect(gate.untilPause==expected)
    }

    @Test func freshCompletionDuringQuietStillUsesTheFastEndpoint() {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<48_000)
        gate.noteCaption("Open Notes and",endingAt:46_400)
        _=gate.hear(false,samples:48_000..<49_600)
        #expect(gate.untilPause==18_400)
        gate.noteCaption("Open Notes",endingAt:48_000)
        #expect(gate.untilPause==3_120)
        #expect(gate.hear(false,samples:49_600..<52_719)==nil)
        #expect(gate.hear(false,samples:52_719..<52_720) == .quiet(1,finalize:true))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func blankPrefixStillReportsEmptyPreviewsButCannotExecuteTheSuffix() async throws {
        let speech=try publicSpeech("1089-134691-0017")
        let split=16_000*21/2
        try #require(speech.count>split+6400)
        let calls=Mutex(0)
        let decoder=LocalCaptionStream(decode:{pcm in
            guard pcm != nil else {return ""}
            let number=calls.withLock{$0+=1;return $0}
            // The part and its one retry both fail. The next preview is also blank.
            return number<=3 ? "":"Open Notes"
        })
        defer {decoder.stop()}
        var audio=CaptionAudio(),previews=[Int](),misses=[Int](),output=[String]()
        decoder.emptyPreview={previews.append($0)}
        decoder.empty={misses.append($0)}
        decoder.output={line,_,_,_ in output.append(line)}
        decoder.prepare()
        try await decoder.drain()
        decoder.begin(0)
        audio.append(Array(speech[..<split]))
        decoder.advance(&audio,signalEnd:audio.end)
        try await decoder.drain()
        audio.append(Array(speech[split..<split+6400]))
        decoder.advance(&audio,signalEnd:audio.end)
        try await decoder.drain()
        #expect(previews==[audio.end])
        decoder.advance(&audio,signalEnd:audio.end,final:true)
        try await decoder.drain()
        #expect(calls.withLock{$0}==4)
        #expect(decoder.retryRevision==1)
        #expect(misses==[audio.end] && output.isEmpty)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"),
          arguments:[false,true])
    func retryBlankLongSpeechOncePerCommittedPiece(split:Bool) async throws {
        let speech=try publicSpeech("1089-134691-0017")
        let sizes=Mutex([Int]())
        let stream=LocalCaptionStream(decode:{data in
            guard let data else {return ""}
            let n=sizes.withLock{$0.append(data.count);return $0.count}
            if n%2==1 {return ""}
            return n==2 ? "Find the document":"and zoom in"
        })
        defer {stream.stop()}
        var audio=CaptionAudio()
        var finals=[String](),empty=[Int]()
        stream.output={line,final,_,_ in if final {finals.append(line)}}
        stream.empty={empty.append($0)}
        stream.prepare()
        try await stream.drain()
        audio.speech.begin(0)
        stream.begin(0)
        if split {
            audio.append(Array(speech.prefix(168000)))
            stream.advance(&audio,signalEnd:audio.end)
            try await stream.drain()
            #expect(finals.isEmpty && empty.isEmpty)
        }
        audio.append(Array(speech.prefix(64000)))
        audio.speech.close(signalEnd:audio.end,through:audio.end)
        stream.advance(&audio,signalEnd:audio.end,final:true)
        try await stream.drain()
        #expect(finals==[split ? "Find the document and zoom in":"Find the document"])
        #expect(empty.isEmpty)
        let calls=sizes.withLock{$0}
        try #require(calls.count==(split ? 4:2))
        for i in stride(from:0,to:calls.count,by:2) {
            #expect(calls[i+1]==calls[i]+(200+350)*32)
            #expect(calls[i+1]<=16*16000*2)
        }
    }

    // Scalar detector readings only. Use an absolute offset and 400 ms of
    // pre-roll so a preceding turn cannot count as evidence for this one.
    private func shortRetry(_ levels:[Double],before:Double?=0.0004,after:Double?=0.0004)->Bool {
        let hop=VoiceExcerpt.rate/100
        let start=3*VoiceExcerpt.rate, onset=start+(before == nil ? 0:40*hop)
        let end=onset+levels.count*hop
        let cut=end+(after == nil ? 0:LiveSpeechGate.pauseSamples)
        return LocalCaptionStream.supportsShortRetry(in:start..<cut,onset:onset,signalEnd:end) { span in
            if span.lowerBound<onset {return before ?? 0}
            if span.lowerBound>=end {return after ?? 0}
            return levels[(span.lowerBound-onset)/hop]
        }
    }

    @Test func briefWordsCanRetryWithoutSpeakerEvidence() {
        let quietWord=[0.002,0.004,0.003,0.002,0.005,0.004,0.0003,0.0004,0.003,0.002,0.004,0.006]
        #expect(shortRetry(quietWord))
        #expect(shortRetry(quietWord,after:nil))
        #expect(shortRetry(quietWord,before:nil,after:nil))
        #expect(shortRetry(Array(repeating:0.018,count:21),after:0.007))
        #expect(!shortRetry(Array(quietWord.dropLast())))
    }

    @Test func briefRetryCannotUsePaddingRoomToneOrIsolatedPeaks() {
        #expect(!shortRetry(Array(repeating:0.0,count:20),before:0.09,after:0.08))
        #expect(!shortRetry(Array(repeating:0.0,count:20),before:0.09))
        #expect(!shortRetry(Array(repeating:0.0005,count:24)))
        #expect(!shortRetry(Array(repeating:0.0013,count:20),before:nil,after:nil))
        #expect(!shortRetry(Array(repeating:0.008,count:18),after:0.007))
        #expect(!shortRetry(Array(repeating:0.008,count:18),before:0.007,after:nil))
        #expect(!shortRetry((0..<90).map{$0.isMultiple(of:5) ? 0.12:0.0003}))
        #expect(!shortRetry(Array(repeating:0.08,count:4)+Array(repeating:0.0,count:20)))
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"),
          arguments:[false,true])
    func briefFourthFinalRetriesOnceAtItsOwnCut(recover:Bool) async throws {
        // The same public recording used for the clipped-word alignment tests.
        // At 220 ms this interval is too short to yield a speaker excerpt.
        let source=try publicSpeech("4970-29095-0034")
        let word=Array(source.dropFirst(64000).prefix(3520))
        try #require(word.count==3520)
        let sizes=Mutex([Int]())
        let stream=LocalCaptionStream(decode:{pcm in
            guard let pcm else {return ""}
            let call=sizes.withLock{$0.append(pcm.count);return $0.count}
            if call==4 {return "…"}
            if call==5 {return recover ? "Stop":""}
            return "Open Notes"
        })
        defer {stream.stop()}
        var audio=CaptionAudio(),finals=[Int](),misses=[Int]()
        stream.output={words,final,excerpt,end in
            #expect(final && excerpt==nil)
            #expect(words == (end==4*word.count ? "Stop":"Open Notes"))
            finals.append(end)
        }
        stream.empty={misses.append($0)}
        stream.prepare()
        try await stream.drain()
        for _ in 1...5 {
            audio.speech.begin(audio.end)
            stream.begin(audio.end)
            audio.append(word)
            audio.speech.close(signalEnd:audio.end,through:audio.end)
            stream.advance(&audio,signalEnd:audio.end,final:true)
        }
        try await stream.drain()
        let bytes=word.count*2
        #expect(sizes.withLock{$0} == [bytes,bytes,bytes,bytes,bytes+(300+600)*32,bytes])
        #expect(stream.retryRevision==1)
        #expect(finals == (recover ? [1,2,3,4,5]:[1,2,3,5]).map{$0*word.count})
        #expect(misses == (recover ? []:[4*word.count]))
    }

    @Test(arguments:[true,false]) func retryDitherIsBoundedAndReproducible(brief:Bool) {
        let samples=[Int16.min,Int16.max]+Array(repeating:Int16(0),count:1024)
        let original=samples.withUnsafeBytes{Data($0)}
        var first=original,second=original
        LocalCaptionStream.ditherRetry(&first,brief:brief)
        LocalCaptionStream.ditherRetry(&second,brief:brief)
        #expect(first==second && first != original && first.count==original.count)
        let changed=first.withUnsafeBytes { Array($0.bindMemory(to:Int16.self)) }
        let limit=brief ? 64:16
        #expect(zip(samples,changed).allSatisfy { abs(Int($0)-Int($1))<=limit })
        #expect(changed.dropFirst(2).contains(where:{$0>0}) && changed.dropFirst(2).contains(where:{$0<0}))
    }

    @Test func silentSplitNeverGainsASecondChanceFromPreviousWords() async throws {
        let calls=Mutex(0)
        let stream=LocalCaptionStream(decode:{pcm in
            guard pcm != nil else {return ""}
            return calls.withLock{$0+=1;return $0==1 ? "Earlier words":""}
        })
        defer {stream.stop()}
        var audio=CaptionAudio(),finals=[String](),empty=[Int]()
        stream.output={line,final,_,_ in if final {finals.append(line)}}
        stream.empty={empty.append($0)}
        stream.prepare()
        try await stream.drain()
        stream.begin(0)
        audio.append(Array(repeating:0,count:168000))
        stream.advance(&audio,signalEnd:audio.end)
        try await stream.drain()
        stream.advance(&audio,signalEnd:audio.end,final:true)
        try await stream.drain()
        #expect(calls.withLock{$0}==2 && finals.isEmpty && empty==[audio.end])
    }

    @Test @concurrent nonisolated func wrappedPCMIsBoundedAndFinalizedAudioIsInaccessible() async {
        var audio=CaptionAudio()
        let block=Array(repeating:Int16(18),count:16000)
        for _ in 0..<15 {audio.append(block)}
        #expect(audio.pcm(0..<10)==nil)
        let boundary=14*16000
        #expect(audio.pcm(boundary-200..<boundary+200)?.count==800)
        _=audio.excerpt(samples:boundary-200..<boundary+200,final:true)
        #expect(audio.pcm(boundary..<boundary+1)==nil)
        #expect(audio.pcm(boundary+200..<boundary+201)?.count==2)
    }
    @Test func longSpeechKeepsOneFinalAndNoLatePreview() async throws {
        var audio=CaptionAudio(),finals=[String]()
        let stream=LocalCaptionStream(decode:{input in input==nil ? "":"same"})
        stream.output={line,final,_,_ in if final {finals.append(line)}}
        stream.prepare()
        stream.begin(0)
        for _ in 0..<23 {
            audio.append(Array(repeating:10,count:16000))
            stream.advance(&audio,signalEnd:audio.end)
        }
        stream.advance(&audio,signalEnd:audio.end,final:true)
        stream.advance(&audio,signalEnd:audio.end,final:true)
        try await stream.drain()
        #expect(finals==["same same same"])
        stream.stop()
    }
    @Test(arguments:[false,true],[false,true])
    func parakeetStopRetiresSplitBeforeNextRequest(inFlight:Bool,missing:Bool) async throws {
        let entered=AsyncStream<Void>.makeStream()
        let release=AsyncStream<Void>.makeStream()
        let decoder=LocalCaptionStream(decode:{pcm in
            guard let pcm else {return ""}
            if pcm.count==16000 {return "Open Notes"}
            entered.continuation.finish()
            for await _ in release.stream {}
            return missing ? "" : "Open Mail"
        })
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        defer {release.continuation.finish();caption.stop()}
        var finals=[String](),misses=[Int]()
        caption.update={words,final,_,_ in if final {finals.append(words)}}
        caption.empty={misses.append($0)}
        caption.start()
        try await decoder.drain()
        caption.beganSpeech(at:0)
        let cut=16000*21/2
        _=caption.feed(Data(count:cut*2),rate:16000)
        caption.recoverFinal(signalEnd:cut)
        for await _ in entered.stream {}
        if !inFlight {
            release.continuation.finish()
            try await decoder.drain()
        }
        caption.retireSpeech(through:cut)
        caption.beganSpeech(at:cut)
        _=caption.feed(Data(count:16000),rate:16000)
        caption.recordPause(signalEnd:cut+8000)
        release.continuation.finish()
        try await decoder.drain()
        #expect(finals==["Open Notes"] && misses.isEmpty)
    }

    @Test func noiseDiscardAndStopPreventLateWords() async throws {
        var audio=CaptionAudio(),calls=0
        let stream=LocalCaptionStream(decode:{_ in "wrong"})
        stream.output={_,_,_,_ in calls+=1}
        stream.prepare()
        stream.begin(0)
        audio.append(Array(repeating:1,count:4200))
        stream.discard(through:audio.end)
        stream.advance(&audio,signalEnd:audio.end,final:true)
        try await stream.drain()
        #expect(calls==0)
        stream.begin(audio.end)
        audio.append(Array(repeating:1,count:4200))
        stream.advance(&audio,signalEnd:audio.end,final:true)
        stream.stop()
        await Task.yield()
        #expect(calls==0)
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                    FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func shortSpokenCutsRecoverOneEmptyFinalWithoutReplayingACommand() async throws {
        let source=try publicSpeech("237-134500-0020")
        let pipe=SpeechPipe(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        let calls=Mutex([Int]())
        let stream=LocalCaptionStream(decode:{pcm in
            if let pcm {
                let count=calls.withLock{$0.append(pcm.count);return $0.count}
                // Only the second short request gets a transient empty result.
                if count==2 {return ""}
            }
            return try await pipe.request(pcm)
        },shutdown:{pipe.stop()})
        defer {stream.stop()}
        var audio=CaptionAudio()
        var ends=[Int](),empty=[Int]()
        stream.output={words,final,excerpt,end in
            #expect(final && !words.isEmpty && excerpt != nil)
            ends.append(end)
        }
        stream.empty={empty.append($0)}
        stream.prepare()
        try await stream.drain()
        // Run several commands in one session with no intermediate reset.
        let speech=Array(source.prefix(18640))
        for turn in 1...5 {
            let at=audio.end
            audio.speech.begin(at)
            stream.begin(at)
            audio.append(speech)
            audio.speech.close(signalEnd:audio.end,through:audio.end)
            stream.advance(&audio,signalEnd:audio.end,final:true)
            try await stream.drain()
            #expect(ends.count==turn && ends.last==audio.end && empty.isEmpty)
        }
        let sizes=calls.withLock{$0}
        try #require(sizes.count==6)
        #expect(sizes[2]>sizes[1] && sizes[3]==sizes[0])
    }

    @Test func emptyFinalReleasesItsPreviewWithoutExecutingIt() async throws {
        let decoder=LocalCaptionStream(decode:{pcm in
            guard let pcm else {return ""}
            // A dithered retry can end with a negative, near-zero
            // sample. Check the whole tail for speech, not its sign byte.
            let silent=pcm.suffix(1600).withUnsafeBytes { bytes in
                bytes.bindMemory(to:Int16.self).allSatisfy { abs(Int(Int16(littleEndian:$0)))<=64 }
            }
            return silent ? "…" : "Open"
        })
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        let session=VoiceSession()
        var words=[String](),holds=[Bool]()
        session.personalSpeech={_ in false}
        session.onWords={_,text in words.append(text)}
        session.holdChanged={holds.append($0)}
        // send() supplies every packet directly. An empty capture source would time out.
        session.attachDecoder(caption)
        defer {session.stop()}
        func send(_ data:Data) {
            session.consumeSpeech(data,rate:16000,submit:{caption.feed($0,rate:16000)},
                                  finalize:{caption.finalizePause(signalEnd:session.activity.signalEnd)})
            caption.recoverFinal(signalEnd:session.activity.signalEnd)
        }
        for _ in 0..<2 {
            send(Array(repeating:Int16(700),count:8000).withUnsafeBytes{Data($0)})
            try await decoder.drain()
            await session.waitForCaptions()
            #expect(holds.last==true)
            send(Data(count:VoiceExcerpt.rate*3))
            try await decoder.drain()
            await session.waitForCaptions()
            #expect(holds.last==false)
            #expect(words.isEmpty)
        }
        #expect(holds==[true,false,true,false])
    }

    @Test func missingPacketsSuspendOnlyTheFailedDecoderUntilReconnect() async throws {
        let session=VoiceSession()
        defer {session.stop()}
        var errors=0,stalls=0,words=[String]()
        var statuses=[String]()
        session.onDisplay={status,_,_ in
            if statuses.last != status {statuses.append(status)}
        }
        session.onError={_ in errors+=1}
        session.onCaptureStall={stalls+=1;return true}
        session.personalSpeech={_ in false}
        session.onWords={_,text in words.append(text)}
        func prepared() -> VoiceCaption {
            VoiceCaption(engine:.parakeet,injected:LocalCaptionStream(decode:{_ in ""}))
        }
        var first:VoiceCaption?=prepared()
        session.start(sample:VoiceSample(rate:16000),prepared:first,permitted:{true})
        let oldCallback=try #require(first?.update)
        first=nil
        let limit=ContinuousClock.now.advanced(by:.seconds(6))
        while stalls==0 && errors==0 && ContinuousClock.now<limit {
            try await Task.sleep(for:.milliseconds(25))
        }
        try #require(stalls==1 && errors==0)
        #expect(statuses.first=="Starting mic")
        #expect(statuses.contains("No mic signal") && !statuses.contains("Listening"))
        // Both weak references can now be nil. That must not make an old
        // decoder callback valid while the replacement is being prepared.
        oldCallback("Stale request",true,nil,nil)
        await session.waitForCaptions()
        #expect(words.isEmpty)
        let next=prepared()
        session.replaceInput(VoiceSample(rate:16000),prepared:next)
        #expect(statuses.last=="Starting mic")
        next.update("Fresh request",true,nil,nil)
        await session.waitForCaptions()
        #expect(words==["Fresh request"])
    }

    @Test func captureOverrunCanReplaceInputWithoutRevivingOldCaptions() async throws {
        let format=try #require(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        let frame=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48001))
        frame.frameLength=48001
        frame.floatChannelData?[0].update(repeating:0.1,count:48001)
        func prepared() -> VoiceCaption {
            VoiceCaption(engine:.parakeet,injected:LocalCaptionStream(decode:{_ in ""}))
        }
        for recover in [true,false] {
            let input=VoiceSample(rate:16000),first=prepared(),replacement=prepared()
            let session=VoiceSession()
            defer {session.stop()}
            var errors=0,stalls=0,words=[String]()
            session.onError={_ in errors+=1}
            session.personalSpeech={_ in false}
            session.onWords={_,text in words.append(text)}
            if recover {
                session.onCaptureStall={ [weak session] in
                    stalls+=1
                    session?.suspendInput()
                    session?.replaceInput(VoiceSample(rate:16000),prepared:replacement)
                    return true
                }
            }
            session.start(sample:input,prepared:first,permitted:{true})
            let late=first.update
            input.append(frame)
            #expect(input.lostAudio)
            for _ in 0..<200 where stalls+errors==0 {try await Task.sleep(for:.milliseconds(5))}
            late("Old request",true,nil,nil)
            replacement.update("New request",true,nil,nil)
            await session.waitForCaptions()
            #expect(stalls == (recover ? 1:0))
            #expect(errors == (recover ? 0:1))
            #expect(words == (recover ? ["New request"]:[]))
        }
    }

    private func publicBuffer(_ id:String) throws -> AVAudioPCMBuffer {
        let file=try AVAudioFile(forReading:Self.root.appendingPathComponent(".build/voice-control/office/libri-test/"+id+".flac"))
        let buffer=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)))
        try file.read(into:buffer)
        return buffer
    }
    private func publicSpeech(_ id:String="1089-134691-0000") throws -> [Int16] {
        let buffer=try publicBuffer(id)
        let channel=try #require(buffer.floatChannelData?[0])
        return (0..<Int(buffer.frameLength)).map{Int16(clamping:Int(channel[$0]*32767))}
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func softSpeechOnlyRecoversEvidenceOnItsOwnCommittedPhrase() throws {
        let source=try publicSpeech()
        // Scale the human recording just below the fixed speaker-energy floor.
        let x=source.map{Float($0)/32768}
        let powers=stride(from:0,through:x.count-320,by:320).map {start in
            x[start..<start+320].reduce(Float.zero){$0+$1*$1}/320
        }.sorted()
        let ratio=sqrt(Float(0.0000013)/powers[powers.count*9/10])
        let pcm=source.map{Int16(clamping:Int((Float($0)*ratio).rounded()))}
        let values=pcm.map{Float($0)/32768}
        #expect(VoiceExcerpt(values)==nil)
        let range=0..<pcm.count
        var window=CaptionAudio()
        window.append(pcm)
        window.speech.begin(0)
        #expect(window.excerpt(samples:range,final:false)==nil)
        window.speech.close(signalEnd:pcm.count,through:pcm.count)
        let measured=window.excerpt(samples:range,final:true)
        let clip=try #require(measured)
        #expect(clip.voicedSeconds>=0.24 && clip.samples.count<=pcm.count)
        #expect(window.excerpt(samples:range,final:true)==nil)
        #expect(VoiceExcerpt.committedSpeech(Array(repeating:0.0011,count:16000))==nil)
        #expect(VoiceExcerpt.committedSpeech(values.map{$0/10})==nil)
        #expect(VoiceExcerpt.committedSpeech(Array(values.prefix(4000)))==nil)
        var incomplete=CaptionAudio()
        incomplete.append(pcm)
        incomplete.speech.begin(0)
        #expect(incomplete.excerpt(samples:range,final:true)==nil)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func recordedRoomLevelRequiresSustainedDrop() throws {
        let pcm=try publicSpeech("908-157963-0019")
        let reference=VoiceSession.rms(pcm[..<16000].withUnsafeBytes{Data($0)})
        var room=SteadyRoomTone()
        func observe(_ range:Range<Int>) -> [Double] {
            stride(from:range.lowerBound,to:range.upperBound,by:160).compactMap { i in
                let rms=VoiceSession.rms(pcm[i..<(i+160)].withUnsafeBytes{Data($0)})
                return room.observe(rms,samples:160,foreground:reference)
            }
        }
        // Start at the room tone and continue into the reader's next words.
        // Only the sustained drop during the pause should qualify.
        let start=106080,end=start+12000
        #expect(observe(start..<end-160).isEmpty)
        let estimate=try #require(observe(end-160..<end).first)
        #expect(estimate>0.001 && estimate<reference*0.316)
        #expect(observe(end..<end+16000).isEmpty)
    }

    @Test func heldDecoderRetiresOnlyAfterACompleteDrain() async throws {
        var parked=0,closed=0
        func stream()->LocalCaptionStream {
            LocalCaptionStream(decode:{_ in ""},shutdown:{closed+=1},park:{parked+=1})
        }
        let interrupted=stream()
        interrupted.prepare()
        interrupted.finishHeld()
        interrupted.stop()
        #expect(parked==0 && closed==1)
        let clean=stream()
        clean.prepare()
        try await clean.drain()
        clean.finishHeld()
        // Release, cancellation and a late callback on the old session
        // cannot retire or check out the same worker twice.
        clean.stop()
        clean.prepare()
        clean.finishHeld()
        clean.stop()
        #expect(parked==1 && closed==1)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func consecutiveRecordedHoldsReuseOnlyTheDecoder() async throws {
        let root=Self.root.appendingPathComponent("Build/LocalSpeech")
        let pool=SpeechStandby(directory:root)
        defer {pool.discard()}
        pool.prewarm()
        pool.prewarm()
        #expect(pool.launches==1)
        var sessions=[VoiceSession]()
        var previous=[String]()
        defer {for session in sessions {session.stop()}}
        for id in ["237-134500-0020","1089-134691-0000","237-134500-0020"] {
            let source=try publicBuffer(id)
            let stream=pool.open()
            #expect(!pool.hasIdleWorker)
            let caption=VoiceCaption(engine:.parakeet,injected:stream)
            let session=VoiceSession(), input=VoiceSample(rate:16000)
            session.start(sample:input,prepared:caption,permitted:{true})
            // Cleanup of the last owner must not stop an active new user.
            sessions.last?.stop()
            sessions.append(session)
            var cuts=[Int](),words=[String]()
            caption.update={text,final,_,end in
                guard final,let end else {return}
                cuts.append(end);words.append(text)
            }
            input.append(source)
            try await session.drainHeldSpeech(stopInput:{})
            #expect(!words.isEmpty && pool.hasIdleWorker)
            #expect(pool.launches==1)
            if id=="237-134500-0020" {
                #expect(cuts==[18640,31200])
                if previous.isEmpty {previous=words}
                else {#expect(previous==words)}
            } else {#expect(!words.contains(where:previous.contains))}
        }
        let stale=pool.open()
        stale.prepare()
        try await stale.drain()
        pool.discard()
        stale.finishHeld()
        #expect(!pool.hasIdleWorker)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func recordedKeyReleasePreservesBothBufferedPauses() async throws {
        let source=try publicBuffer("237-134500-0020")
        let decoder=LocalCaptionStream(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        let session=VoiceSession(),input=VoiceSample(rate:16000)
        session.start(sample:input,prepared:caption,permitted:{true})
        defer {session.stop()}
        var cuts=[Int]()
        caption.update={_,final,_,end in if final,let end {cuts.append(end)}}
        // Key up before the first pump tick. Both pauses are in the backlog.
        input.append(source)
        try await session.drainHeldSpeech(stopInput:{})
        #expect(cuts==[18640,31200])
        #expect(session.activity.idle)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)),
          arguments:[false,true],[1,2])
    func recordedEmptyCutWithoutPreviewSignalsMissAndRearms(backlogged:Bool,failures:Int) async throws {
        let pcm=try publicSpeech().withUnsafeBytes{Data($0)}
        let pipe=SpeechPipe(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        // Fail the first and fourth turns. A single empty result should
        // recover. Two should signal one miss and leave the next turn intact.
        let calls=Mutex(0)
        let decoder=LocalCaptionStream(decode:{data in
            if data != nil {
                let call=calls.withLock{$0+=1;return $0}
                if call<=failures || (5..<(5+failures)).contains(call) {return ""}
            }
            return try await pipe.request(data)
        },shutdown:{pipe.stop()})
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        let session=VoiceSession()
        var misses=0,turns=[Int]()
        session.personalSpeech={_ in false}
        session.onError={reason in Issue.record("Replay failed. \(reason)")}
        session.onFocusMiss={reason in Issue.record("Intent check rejected the turn. \(reason)")}
        session.onEmptyResult={misses+=1}
        session.onWords={turn,_ in turns.append(turn)}
        session.attachDecoder(caption)
        defer {session.stop()}
        try await decoder.drain()
        for turn in 1...6 {
            session.consumeSpeech(pcm,rate:16000,submit:{caption.feed($0,rate:16000)},
                                  finalize:{caption.finalizePause(signalEnd:session.activity.signalEnd)})
            if backlogged && (turn==1 || turn==4) {continue}
            try await decoder.drain()
            await session.waitForCaptions()
            #expect(session.activity.idle)
            let expected=(1...turn).filter{failures==1 || ($0 != 1 && $0 != 4)}
            #expect(misses==turn-expected.count)
            #expect(turns==expected)
        }
        #expect(calls.withLock{$0}==8)
    }

    @Test func unrecognizedConversationReportsOnlyTheFinalRejection() {
        let session=VoiceSession()
        var rejected=0,accepted=0
        session.onFocusMiss={if $0 == .conversation {rejected+=1}}
        session.onWords={_,_ in accepted+=1}
        session.receiveCaption("Are you coming",final:false,personal:true)
        #expect(rejected==0)
        session.receiveCaption("Are you coming",final:true,personal:true)
        #expect(rejected==1 && accepted==0)
        session.stop()
    }

    @Test(arguments:[false,true])
    func explicitlyAddressedKeepsTheCalendarFollowUp(held:Bool) async {
        let first="Check my calendar.",second="Am I free Friday at six?"
        for queued in [false,true] {
            let session=VoiceSession()
            defer {session.stop()}
            #expect(!session.explicitlyAddressed)
            if held {session.explicitlyAddressed=true}
            let checks=Mutex(0)
            session.personalSpeech={text in checks.withLock{$0+=1};return text==second}
            var accepted=[String](),misses=0
            session.onWords={_,text in accepted.append(text)}
            session.onFocusMiss={if $0 == .conversation {misses+=1}}
            if queued {
                session.enqueueCaption(first,final:true,audio:nil)
                session.enqueueCaption(second,final:true,audio:nil)
                await session.waitForCaptions()
                #expect(checks.withLock{$0} == (held ? 0:2))
            } else {
                session.receiveCaption(first,final:true)
                session.receiveCaption(second,final:false,personal:true)
                #expect(accepted==[first] && misses==0)
                session.receiveCaption(second,final:true,personal:true)
            }
            #expect(accepted == (held ? [first,second]:[first]))
            #expect(misses == (held ? 0:1))
        }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func heldInputAcceptsDifferentRecordedVoicesAndShortCommands() async throws {
        // Public recordings exercise two different voices. Caption labels
        // exercise reception independently of the recognizer.
        let owner=try #require(VoiceExcerpt(try publicSpeech().map{Float($0)/32768}))
        let other=try #require(VoiceExcerpt(try publicSpeech("4970-29095-0034").map{Float($0)/32768}))
        let session=VoiceSession()
        defer {session.stop()}
        session.explicitlyAddressed=true
        session.personalSpeech={_ in true}
        var accepted=[Int](),misses=[VoiceFocus.Result]()
        session.onWords={turn,_ in accepted.append(turn)}
        session.onFocusMiss={misses.append($0)}
        let words="Am I free Friday at six?"
        session.receiveCaption(words,final:true,personal:true)
        session.receiveCaption(words,final:true,personal:true)
        session.receiveCaption(words,final:true,personal:true)
        session.enqueueCaption(words,final:true,audio:owner)
        session.enqueueCaption(words,final:true,audio:other)
        session.enqueueCaption(words,final:true,audio:nil)
        await session.waitForCaptions()
        #expect(accepted==[1,2,3,4,5,6])
        #expect(misses.isEmpty)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func recordedLongTurnNeverDispatchesAroundMissingSpeech() async throws {
        let speech=try publicSpeech("1089-134691-0017")
        let pipe=SpeechPipe(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        // Exercise loss of either chunk, then a complete turn on the same worker.
        let calls=Mutex(0)
        let decoder=LocalCaptionStream(decode:{pcm in
            if pcm != nil {
                let n=calls.withLock{$0+=1;return $0}
                // Withhold the first part and its retry on turn one, the
                // last part and its retry on turn two. Both turns must fail.
                if n==1 || n==2 || n==5 || n==6 {return ""}
            }
            return try await pipe.request(pcm)
        },shutdown:{pipe.stop()})
        defer {decoder.stop()}
        var audio=CaptionAudio(),cuts=[Int](),misses=[Int]()
        decoder.output={_,final,_,end in if final {cuts.append(end)}}
        decoder.empty={misses.append($0)}
        decoder.prepare()
        try await decoder.drain()
        for turn in 1...3 {
            decoder.begin(audio.end)
            for i in stride(from:0,to:speech.count,by:3200) {
                audio.append(Array(speech[i..<min(i+3200,speech.count)]))
                decoder.advance(&audio,signalEnd:audio.end)
            }
            decoder.advance(&audio,signalEnd:audio.end,final:true)
            try await decoder.drain()
            #expect(calls.withLock{$0}==[3,6,8][turn-1])
            #expect(audio.through==turn*speech.count)
        }
        #expect(misses==[speech.count,speech.count*2])
        #expect(cuts==[speech.count*3])
    }

    @Test(arguments:["end","resume","bound"])
    func longTurnDoesNotSplitAnExistingEndPause(_ path:String) async throws {
        let requests=Mutex([Int]())
        let decoder=LocalCaptionStream(decode:{ pcm in
            if let pcm {requests.withLock{$0.append(pcm.count/2)}}
            return pcm == nil ? "" : "part"
        },shutdown:{})
        defer { decoder.stop() }
        var audio=CaptionAudio(),finished=[Int]()
        decoder.output={_,final,_,cut in if final {finished.append(cut)}}
        decoder.prepare()
        try await decoder.drain()
        decoder.begin(0)
        // Only sample lengths matter to this stub. No audio device or model.
        let edge=16_000*10+4_800
        audio.append(Array(repeating:0,count:16_000*10+8_000))
        decoder.advance(&audio,signalEnd:edge)
        try await decoder.drain()
        // The whole span can still be previewed at 200 ms of quiet.
        // No 7–9 second prefix may have been committed at this point.
        let preview=requests.withLock{ values in
            let lengths=values
            values.removeAll()
            return lengths
        }
        #expect(finished.isEmpty && preview == [audio.end])
        switch path {
        case "resume","bound":
            audio.append(Array(repeating:0,count:path=="resume" ? 320:24_000))
            decoder.advance(&audio,signalEnd:path=="resume" ? audio.end:edge)
            try await decoder.drain()
            #expect(requests.withLock{$0.count}==1 && finished.isEmpty)
        default: audio.append(Array(repeating:0,count:1_520))
        }
        decoder.advance(&audio,signalEnd:path=="resume" ? audio.end:edge,final:true)
        try await decoder.drain()
        let chunks=requests.withLock{$0}
        #expect(chunks.count==(path=="end" ? 1:2))
        #expect(chunks.reduce(0,+)==audio.end)
        #expect(finished==[audio.end])
    }

    @Test(arguments:[15_999,16_000])
    func queuedPreviewChecksAgeBeforeUsingTheDecoder(_ lag:Int) async throws {
        let calls=Mutex([Int]())
        let decoder=LocalCaptionStream(decode:{pcm in
            guard let pcm else {return ""}
            calls.withLock{$0.append(pcm.count/2)}
            return "caption"
        })
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        defer {caption.stop()}
        var previews=[Int](),finals=[Int]()
        caption.inSpeech={_,_ in true}
        caption.update={_,final,_,end in
            if final {finals.append(end ?? -1)} else {previews.append(end ?? -1)}
        }
        caption.start()
        try await decoder.drain()
        caption.beganSpeech(at:0)
        // The pump can consume multiple packets on the main actor before
        // the scheduled worker gets a turn. Let it run before key-up.
        let first=8_000,end=first+lag
        _=caption.feed(Data(count:first*2),rate:16_000)
        caption.recoverFinal(signalEnd:first)
        _=caption.feed(Data(count:lag*2),rate:16_000)
        caption.recoverFinal(signalEnd:end)
        try await decoder.drain()
        let expected=lag<16_000 ? [first]:[]
        #expect(calls.withLock{$0} == expected)
        #expect(previews == expected && finals.isEmpty)
        try await caption.releaseKey()
        #expect(calls.withLock{$0} == expected+[end])
        #expect(finals == [end])
    }

    @Test func resumedSpeechSkipsQueuedSilentGuess() async throws {
        let calls=Mutex([Int]())
        let decoder=LocalCaptionStream(decode:{pcm in
            guard let pcm else {return ""}
            calls.withLock{$0.append(pcm.count/2)}
            return "caption"
        })
        defer {decoder.stop()}
        var audio=CaptionAudio(),finals=[Int]()
        decoder.output={_,final,_,end in
            #expect(final)
            finals.append(end)
        }
        decoder.prepare()
        try await decoder.drain()
        decoder.begin(0)
        // 120 ms of detector activity and 220 ms of quiet queue an early
        // guess. Activity resumes before it starts, still below 400 ms.
        audio.append(Array(repeating:0,count:340*16))
        decoder.advance(&audio,signalEnd:120*16)
        audio.append(Array(repeating:0,count:10*16))
        decoder.advance(&audio,signalEnd:audio.end)
        try await decoder.drain()
        #expect(calls.withLock{$0}.isEmpty)
        decoder.advance(&audio,signalEnd:audio.end,final:true)
        try await decoder.drain()
        #expect(calls.withLock{$0} == [audio.end])
        #expect(finals == [audio.end])
    }

    @Test(arguments:["quiet","stale","resumed","noise","empty"])
    func keyReleaseReusesOnlyVerifiedEarlyWords(_ tail:String) async throws {
        // Drive the detector clock directly. At 340 ms the ordinary 400 ms
        // preview is not due, so only a silent speculative decode can run.
        let signal=120*16,early=signal+220*16,release=signal+270*16
        let calls=Mutex([Int]())
        let decoder=LocalCaptionStream(decode:{pcm in
            guard let pcm else {return ""}
            calls.withLock{$0.append(pcm.count/2)}
            if pcm.count==early*2 {return tail=="empty" ? "…":"Open Notes"}
            return "Open Calendar"
        })
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        defer {caption.stop()}
        var words=[String](),ends=[Int]()
        caption.inSpeech={_,_ in true}
        caption.update={line,final,_,end in
            #expect(final)
            words.append(line)
            if let end {ends.append(end)}
        }
        caption.start()
        try await decoder.drain()
        caption.beganSpeech(at:0)
        _=caption.feed(Data(count:early*2),rate:16000)
        caption.recoverFinal(signalEnd:signal)
        try await decoder.drain()
        try #require(calls.withLock{$0} == [early])
        #expect(words.isEmpty)

        var extra=Data(count:(release-early)*2)
        if tail=="noise" {extra[extra.count-1]=0x7f} // One spike missed by the gate.
        _=caption.feed(extra,rate:16000)
        if tail != "stale" {caption.recoverFinal(signalEnd:tail=="resumed" ? release:signal)}
        try await caption.releaseKey()
        try await caption.releaseKey()
        #expect(calls.withLock{$0} == (tail=="quiet" ? [early]:[early,release]))
        #expect(words == (tail=="quiet" ? ["Open Notes"]:["Open Calendar"]))
        #expect(ends == [release])
    }

    @Test(arguments:[0,160])
    func sameBufferPreviewRequiresTheSameSignalEnd(_ revision:Int) async throws {
        let calls=Mutex(0)
        let decoder=LocalCaptionStream(decode:{pcm in
            if pcm != nil {calls.withLock{$0+=1}}
            return "Open Notes"
        })
        defer {decoder.stop()}
        var audio=CaptionAudio()
        let signal=8000
        audio.append(Array(repeating:0,count:signal+220*16))
        decoder.prepare()
        try await decoder.drain()
        decoder.begin(0)
        decoder.advance(&audio,signalEnd:signal)
        try await decoder.drain()
        try #require(calls.withLock{$0}==1)
        decoder.advance(&audio,signalEnd:signal+revision,final:true)
        try await decoder.drain()
        #expect(calls.withLock{$0} == (revision==0 ? 1:2))
        #expect(audio.through==audio.end)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func publicRecordingReusesOnlyCompleteSpeech() async throws {
        let speech=try publicSpeech()
        let pipe=SpeechPipe(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        let calls=Mutex(0)
        let decoder=LocalCaptionStream(decode:{pcm in
            if pcm != nil {calls.withLock{$0+=1}}
            return try await pipe.request(pcm)
        },shutdown:{pipe.stop()})
        defer {decoder.stop()}
        var audio=CaptionAudio(),finals=[Int](),previews=0
        decoder.output={words,final,excerpt,end in
            guard final else {previews+=1;return}
            #expect(SpeechPhrase.terms(words)==["he","could","wait","no","longer"])
            #expect(excerpt != nil)
            finals.append(end)
        }
        decoder.prepare()
        try await decoder.drain()
        // Real recording, including its own quiet tail. The live gate last
        // hears speech at 1680 ms and cuts 295 ms later.
        let signal=1680*16,cut=signal+LiveSpeechGate.pauseSamples
        // A later signal edge and sound missed by the gate must each be
        // sufficient on their own to force a new decode.
        for (preview,lastSignal,finalSignal,reuse) in [
            (cut,cut,cut,true),                       // key release
            (1900*16,signal,signal,true),             // padded pause
            (1900*16,signal,signal+160,false),        // changed gate
            (1530*16,1530*16,signal,false),           // speech continues
            (1530*16,1300*16,1300*16,false)           // voiced tail
        ] {
            let start=audio.end
            let previous=finals.count
            decoder.begin(start)
            audio.append(Array(speech[..<preview]))
            decoder.advance(&audio,signalEnd:start+lastSignal)
            try await decoder.drain()
            #expect(finals.count==previous)
            #expect(previews==previous+1)
            let before=calls.withLock{$0}
            audio.append(Array(speech[preview..<cut]))
            decoder.advance(&audio,signalEnd:start+finalSignal,final:true)
            try await decoder.drain()
            #expect(calls.withLock{$0}-before == (reuse ? 0:1))
            #expect(finals.count==previous+1 && finals.last==start+cut)
            #expect(audio.through==start+cut)
        }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func publicRecordingFinishesInFlightDecodeAtActualPause() async throws {
        let speech=try publicSpeech()
        let pipe=SpeechPipe(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        let calls=Mutex(0)
        let release=AsyncStream<Void>.makeStream()
        let decoder=LocalCaptionStream(decode:{pcm in
            if pcm != nil,calls.withLock({$0+=1;return $0})==2 {
                // Make the cut while the second request is outstanding.
                for await _ in release.stream {break}
            }
            return try await pipe.request(pcm)
        },shutdown:{pipe.stop()})
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        let session=VoiceSession()
        defer {release.continuation.finish();caption.stop()}
        var finals=[Int](),previews=0
        caption.inSpeech={_,_ in true}
        caption.update={words,final,_,end in
            if final {
                #expect(SpeechPhrase.terms(words)==["he","could","wait","no","longer"])
                finals.append(end ?? -1)
            } else {previews+=1}
        }
        caption.start()
        try await decoder.drain()
        func feed(_ range:Range<Int>) {
            let packet=speech[range].withUnsafeBytes{Data($0)}
            session.consumeSpeech(packet,rate:16000,submit:{caption.feed($0,rate:16000)},
                                  finalize:{caption.finalizePause(signalEnd:session.activity.signalEnd)})
        }
        feed(0..<1600*16)
        caption.beganSpeech(at:try #require(session.activity.latestStart))
        caption.recoverFinal(signalEnd:session.activity.signalEnd)
        try await decoder.drain()
        #expect(previews==1)
        // This packet is too soon for another visible preview. Recognition
        // can start, but the gate has not committed anything yet.
        feed(1600*16..<1900*16)
        caption.recoverFinal(signalEnd:session.activity.signalEnd)
        for _ in 0..<100 where calls.withLock({$0})<2 {try await Task.sleep(for:.milliseconds(5))}
        try #require(calls.withLock{$0}==2)
        #expect(!session.activity.idle && finals.isEmpty)
        let cut=session.activity.signalEnd+LiveSpeechGate.pauseSamples
        feed(1900*16..<speech.count)
        #expect(session.activity.idle && finals.isEmpty)
        release.continuation.finish()
        try await decoder.drain()
        #expect(previews==1 && finals==[cut])
        #expect(calls.withLock{$0}==2)
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func publicRecordingRepeatsAcrossALongRoomPauseOnOneWorker() async throws {
        let speech=try publicSpeech()
        let decoder=LocalCaptionStream(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
        let caption=VoiceCaption(engine:.parakeet,injected:decoder)
        let session=VoiceSession()
        var results=[String](),errors=[String](),ready=0
        session.personalSpeech={_ in false}
        session.onWords={_,text in results.append(text)}
        session.onReady={ready+=1}
        session.onError={errors.append($0)}
        session.attachDecoder(caption)
        defer {session.stop()}
        try await decoder.drain()
        // Advance the audio clock through a gap longer than the PCM ring.
        // Each decode must come from a new range even for identical words.
        for seconds in [75,2] {
            let pcm=speech+Array(repeating:Int16(60),count:VoiceExcerpt.rate*seconds)
            for i in stride(from:0,to:pcm.count,by:1600) {
                let block=pcm[i..<min(i+1600,pcm.count)].withUnsafeBytes{Data($0)}
                session.consumeSpeech(block,rate:16000,submit:{caption.feed($0,rate:16000)},
                                      finalize:{caption.finalizePause(signalEnd:session.activity.signalEnd)})
                caption.recoverFinal(signalEnd:session.activity.signalEnd)
                // Keep the first cut queued through a full 14-second ring wrap.
                // Then yield once per sample-clock second of the remaining silence.
                if i>=speech.count+15*VoiceExcerpt.rate,i.isMultiple(of:VoiceExcerpt.rate),session.activity.idle {
                    await Task.yield()
                }
            }
            try await decoder.drain()
            await session.waitForCaptions()
            #expect(session.activity.idle)
        }
        #expect(ready==1 && errors.isEmpty)
        #expect(results.map(SpeechPhrase.terms)==Array(repeating:["he","could","wait","no","longer"],count:2))
    }

    // Use an existing public LibriSpeech recording. No microphone, API or task executor.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func publicRecordingThroughLiveCaptureAndKeyRelease() async throws {
        let file=try AVAudioFile(forReading:Self.root.appendingPathComponent(".build/voice-control/office/libri-test/1089-134691-0000.flac"))
        let buffer=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)))
        try file.read(into:buffer)
        for held in [false,true] {
            let input=VoiceSample(rate:16000)
            let decoder=LocalCaptionStream(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
            let caption=VoiceCaption(engine:.parakeet,injected:decoder)
            let session=VoiceSession()
            var results=[String](),errors=[String]()
            session.personalSpeech={_ in false}
            session.onWords={_,text in results.append(text)}
            session.onError={errors.append($0)}
            session.start(sample:input,prepared:caption,permitted:{true})
            defer {session.stop()}
            var received=[String]()
            let onCaption=caption.update
            caption.update={words,final,excerpt,end in
                if final {received.append(words)}
                onCaption(words,final,excerpt,end)
            }
            input.append(buffer)
            if held {
                try await session.drainHeldSpeech(stopInput:{})
            } else {
                // A working mic keeps delivering quiet packets while Parakeet
                // starts. A single tail and no more callbacks instead simulate
                // unplugging the device and trip the real 3 s watchdog under load.
                let frames=AVAudioFrameCount(file.processingFormat.sampleRate / 50)
                let tail=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:frames))
                tail.frameLength=frames
                for channel in 0..<Int(file.processingFormat.channelCount) {
                    tail.floatChannelData![channel].initialize(repeating:0,count:Int(frames))
                }
                let deadline=ContinuousClock.now.advanced(by:.seconds(15))
                while errors.isEmpty && results.isEmpty && ContinuousClock.now < deadline {
                    try await Task.sleep(for:.milliseconds(20))
                    input.append(tail)
                }
                await session.waitForCaptions()
            }
            #expect(received==results)
            #expect(errors.isEmpty)
            #expect(results.map(SpeechPhrase.terms)==[["he","could","wait","no","longer"]])
        }
    }
}
#endif
