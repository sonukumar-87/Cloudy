#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

// Each scenario owns a short-lived main-actor hold and its release timer.
@Suite(.serialized)
@MainActor struct WithdrawnPreviewTests {
    // Use the real intent classifier and the same rejection signal as the
    // composer. Only final text can leave the session.
    private func session(requireName:Bool=true)->VoiceSession {
        let voice=VoiceSession()
        voice.reception={ words,background in
            var reason:VoiceIntent.Rejection?
            let directive=VoiceIntent.check(words,requireName:requireName,conversational:true,
                                           background:background,rejected:{reason=$0})
            return .init(accept:directive != .ignore,hold:SpokenInstruction(words).holdDuringSpeech,
                         rejection:reason,directive:directive)
        }
        return voice
    }

    @Test func withdrawnAddressExpiresWithContinuousRoomActivityAndNoFinal() {
        let voice=session()
        var gate=LiveSpeechGate(),levels=SpeechLevels(),cursor=0
        var holds=[Bool](),sent=[String](),visible=""
        voice.holdChanged={holds.append($0)}
        voice.onWords={_,text in sent.append(text)}
        voice.onDisplay={_,text,hearing in
            visible=text
            if let turn=gate.speaking {gate.offerFinish(hearing,for:turn)}
        }
        // Classifier inputs are scalar levels and sample indices only.
        func advance(to end:Int) {
            while cursor<end {
                let next=min(end,cursor+gate.windowSamples)
                let rms=(cursor/1600).isMultiple(of:2) ? 0.024:0.042
                let level=levels.observe(rms,samples:next-cursor,activity:gate)
                _=gate.hear(level.signal,samples:cursor..<next)
                cursor=next
            }
        }
        advance(to:40000)
        voice.receiveCaption("Cloudy, stop",final:false)
        #expect(gate.finishOption != nil && holds==[true])
        advance(to:51200)
        voice.receiveCaption("Claudia, stop",final:false)
        #expect(visible.isEmpty && gate.finishOption==nil)
        let now=ContinuousClock.now
        voice.abandonStalePreview(quiet:gate.idle,at:now.advanced(by:.seconds(1)))
        #expect(holds==[true])
        advance(to:60*16000)
        #expect(gate.speaking==1 && !gate.idle)
        voice.abandonStalePreview(quiet:gate.idle,at:now.advanced(by:.seconds(60)))
        voice.abandonStalePreview(quiet:gate.idle,at:now.advanced(by:.seconds(61)))
        #expect(holds==[true,false] && sent.isEmpty && !voice.hasNewerPreview(than:0))
    }

    @Test func repeatedRejectionsCannotRestartTheGracePeriod() {
        let voice=session()
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:false)
        let afterFirst=ContinuousClock.now.advanced(by:.seconds(2))
        voice.receiveCaption("Claudia, stop talking",final:false)
        voice.abandonStalePreview(quiet:false,at:afterFirst)
        #expect(holds==[true,false])
    }

    @Test func acceptedRevisionKeepsTheHoldUntilItsFinal() {
        let voice=session()
        var events=[String]()
        voice.holdChanged={events.append($0 ? "held":"released")}
        voice.onWords={_,text in events.append(text)}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:false)
        voice.receiveCaption("Cloudy, open Notes",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(60)))
        #expect(events==["held"])
        voice.receiveCaption("Cloudy, open Notes",final:true)
        #expect(events==["held","Cloudy, open Notes","released"])
    }

    @Test func ambiguousRevisionStillWaitsForQuietAndNewSpeechCanHoldAgain() {
        let voice=session(requireName:false)
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("I",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(60)))
        #expect(holds==[true])
        voice.abandonStalePreview(quiet:true,at:.now.advanced(by:.seconds(3)))
        voice.receiveCaption("Cloudy, stop",final:false)
        #expect(holds==[true,false,true])
        voice.stop()
        #expect(holds==[true,false,true,false])
    }

    @Test func aLateFinalRemainsAuthoritativeWithoutReplayingTheDraft() {
        let voice=session()
        var turns=[Int](),holds=[Bool](),empty=0
        voice.holdChanged={holds.append($0)}
        voice.onWords={id,_ in turns.append(id)}
        voice.onEmptyResult={empty+=1}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false] && turns.isEmpty && empty==0)
        voice.receiveCaption("Cloudy, stop",final:true)
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:true)
        #expect(turns==[1] && holds==[true,false,true,false] && empty==0)
    }

    @Test(arguments:[false,true])
    func reportedOrPersonalSpeechCanWithdrawButNeverDispatch(_ personal:Bool) {
        let voice=session(requireName:false)
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.onWords={_,_ in Issue.record("Unexpected request")}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption(personal ? "Are we meeting?" : "She said stop",final:false,personal:personal)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false])
    }

    @Test func neverReleaseAcrossAnInFlightRevisionOrAnInputChange() async {
        let voice=session()
        voice.personalSpeech={_ in false}
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.onWords={_,_ in Issue.record("Partial text cannot commit")}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:false)
        // The pump can check the deadline before this queued revision runs.
        voice.enqueueCaption("Cloudy, stop",final:false,audio:nil)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(3)))
        await voice.waitForCaptions()
        #expect(holds==[true])
        voice.enqueueCaption("Claudia, stop",final:false,audio:nil)
        await voice.waitForCaptions()
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false])
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:false)
        voice.suspendInput()
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(60)))
        #expect(holds==[true,false,true,false,true])
        voice.stop()
        #expect(holds==[true,false,true,false,true,false])
    }

    @Test func quietExpiryCannotResumeWorkAheadOfTheHeldFinal() async {
        let voice=session()
        voice.personalSpeech={_ in false}
        var events=[String]()
        voice.holdChanged={events.append($0 ? "held":"released")}
        voice.onWords={_,words in events.append(words)}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.enqueueCaption("Cloudy, stop",final:true,audio:nil)
        // The same pump tick can reach expiry before the final job starts.
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(events==["held"])
        await voice.waitForCaptions()
        #expect(events==["held","Cloudy, stop","released"])
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(events.suffix(2)==["held","released"])
    }

    @Test func olderPendingFinalDoesNotExtendAnAbandonedNewerHold() async {
        let voice=session()
        voice.personalSpeech={_ in false}
        var events=[String]()
        voice.holdChanged={events.append($0 ? "held":"released")}
        voice.onWords={_,words in events.append(words)}
        voice.enqueueCaption("Cloudy, open Notes",final:true,audio:nil)
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(events==["held","released"])
        await voice.waitForCaptions()
        #expect(events==["held","released","Cloudy, open Notes"])
    }

    @Test func correctedAddresseeWithNamesOptionalDoesNotLeaveWorkHeld() {
        let voice=session(requireName:false)
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.onWords={_,_ in Issue.record("A changed addressee cannot submit the draft")}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("Claudia, stop",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false])
    }

    @Test func unrelatedIndirectFragmentIsNotAnAddressWithdrawal() {
        let voice=session(requireName:false)
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.receiveCaption("I was thinking",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(60)))
        #expect(holds==[true])
        voice.receiveCaption("Cloudy, stop",final:true)
        #expect(holds==[true,false])
    }

    @MainActor private final class ReadOnly:WindowSurface {
        var reads=0
        func readWindow() async throws ->WindowSample {
            reads+=1
            return .init(image:Data(),text:"[#1] AXStaticText \"Blue\" (read)",size:.zero)
        }
        func press(_ index:Int) async throws {throw WindowPlanError.unsupported}
        func set(_ index:Int,value:String) async throws {throw WindowPlanError.unsupported}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.unsupported}
        func close() {}
    }

    @Test func releaseResumesOnlyTheOriginalJob() async {
        let voice=session(),surface=ReadOnly()
        let job=WindowAgent(target:.init(id:99,pid:88,name:"Fixture"),surface:surface,provider:"Fixture",
                            profileID:nil,external:false,vision:false,deadline:.seconds(2))
        defer {voice.stop();job.stop()}
        voice.holdChanged={job.setSpeechHold($0)}
        voice.onWords={_,_ in Issue.record("A preview cannot submit a new task")}
        voice.receiveCaption("Cloudy, stop",final:false)
        job.run("What color?") { _,_,_ in #"{"finish":"answer","message":"Blue"}"# }
        for _ in 0..<100 where surface.reads==0 {try? await Task.sleep(for:.milliseconds(5))}
        #expect(surface.reads==1 && job.calls==0 && job.active)
        voice.receiveCaption("Claudia, stop",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(3)))
        await job.waitUntilDone()
        #expect(job.complete && job.calls==1 && job.status=="Blue")
    }
}
#endif
