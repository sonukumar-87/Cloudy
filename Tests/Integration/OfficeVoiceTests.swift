#if SWIFT_PACKAGE
import Foundation
import AVFoundation
import CoreMedia
import NaturalLanguage
import Testing
import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct OfficeVoiceTests {
    private func unit(_ index:Int)->VoiceVector {
        var v=[Float](repeating:0,count:256)
        v[index]=1
        return VoiceVector(v)!
    }
    private func clip(_ person:Int=0,_ end:Int?=nil,_ seconds:Double=1.5)->VoiceFeatures {
        let v=unit(person)
        return VoiceFeatures(whole:v,leading:v,trailing:unit(end ?? person),seconds:seconds)
    }
    @Test func firstEnrollmentReadingDoesNotPromptForTheWakeName() {
        let phrase=VoiceEnrollment().phrase
        #expect(!phrase.isEmpty)
        #expect(!SpokenInstruction(phrase).addressed)
    }

    @Test func independentOwnerMatchesRecoverAChangingToneButNotANewVoice() throws {
        let saved=VoiceReference(center:unit(0),enrolled:true)
        func half(_ n:Int) throws -> VoiceVector {
            var v=[Float](repeating:0,count:256)
            v[0]=0.5
            v[n]=sqrt(0.75)
            return try #require(VoiceVector(v))
        }
        let a=try half(1),b=try half(2)
        let same=VoiceFeatures(whole:unit(0),leading:a,trailing:b,seconds:1.8)
        #expect(a.similarity(b)<0.32)
        #expect(saved.compare(same) == .accepted)
        #expect(saved.compare(.init(whole:unit(0),leading:a,trailing:unit(3),seconds:1.8)) == .mixed)
        #expect(saved.compare(.init(whole:unit(3),leading:a,trailing:b,seconds:1.8)) == .mixed)
        #expect(VoiceReference(center:unit(0),enrolled:false).compare(same) == .mixed)
    }

    @Test func acceptedFinalInterruptsAReplyBeforeDispatchEvenWithoutAnAcceptedPreview() {
        let voice=VoiceSession()
        voice.configureFocus(.init(center:unit(0),enrolled:true))
        var events=[String]()
        voice.onBarge={events.append("interrupt")}
        voice.onWords={_,text in events.append(text)}
        voice.reception={words,_ in
            .init(accept:VoiceIntent.check(words,requireName:true) != .ignore,hold:false)
        }

        let request="Cloudy, explain the total"
        voice.receiveCaption(request,final:false,features:clip())
        voice.receiveCaption(request,final:false,features:clip())
        voice.receiveCaption(request,final:true,features:clip())
        #expect(events == ["interrupt",request])
        events.removeAll()
        voice.receiveCaption(request,final:true,features:clip(1))
        voice.receiveCaption("Explain the total",final:true,features:clip())
        #expect(events.isEmpty)

        // A fast second request may have no preview or only a rejected one.
        voice.receiveCaption(request,final:true,features:clip())
        voice.receiveCaption("Explain the total",final:false,features:clip())
        voice.receiveCaption(request,final:true,features:clip())
        #expect(events == ["interrupt",request,"interrupt",request])
    }

    @Test func bargeInCannotDeliverAcrossAStopOrInputChange() {
        for stop in [true,false] {
            let voice=VoiceSession()
            var requests=[String]()
            voice.onWords={_,text in requests.append(text)}
            voice.onBarge={ [weak voice] in
                if stop {voice?.stop()} else {voice?.suspendInput()}
            }
            voice.receiveCaption("Explain the total",final:true)
            voice.onBarge={}
            voice.receiveCaption("Describe the header",final:true)
            #expect(requests == (stop ? [] : ["Describe the header"]))
        }
    }

    @Test func filteredVoiceGetsFeedbackAndNextCommandCanStart() {
        let voice=VoiceSession()
        voice.configureFocus(.init(center:unit(0),enrolled:true))
        var notices=[VoiceFocus.Result](),requests=[Int]()
        voice.onFocusMiss={notices.append($0)}
        voice.onWords={turn,_ in requests.append(turn)}
        voice.receiveCaption("open chrome",final:false,features:clip(1))
        voice.receiveCaption("open chrome",final:true,features:clip(1))
        voice.receiveCaption("open chrome",final:true,features:clip(0,1))
        voice.receiveCaption("open chrome",final:true,features:clip(0))
        #expect(notices == [.otherSpeaker,.multipleSpeakers])
        #expect(requests == [3])
    }
    @Test func aWakeWordDoesNotAllowSomeoneElseToIssueARequest() {
        let focus=VoiceFocus(VoiceReference(center:unit(0),enrolled:true))
        #expect(focus.assess("Cloudy open the new tab",features:clip(1),personal:false) == .otherSpeaker)
        #expect(focus.assess("Cloudy open the new tab",features:clip(),personal:true) == .pass)
        #expect(focus.assess("Could you bring me a coffee?",features:clip(),personal:true) == .conversation)
        #expect(focus.assess("Cloudy open Notes",features:clip(0,1),personal:false) == .multipleSpeakers)
        #expect(focus.assess("Open the new tab",features:nil,personal:false) == .unclearSpeaker)
        #expect(focus.assess("Stop it and open Chrome",features:nil,personal:false) == .unclearSpeaker)
        #expect(focus.assess("Stop listening",features:nil,personal:false) == .pass)
    }
    @Test func aMatchedButAmbiguousRequestOnlyPromptsForAnAddress() {
        let voice=VoiceSession()
        voice.configureFocus(VoiceReference(center:unit(0),enrolled:true))
        var misses=0,dispatches=0
        voice.onMiss={misses+=1}
        voice.onWords={_,_ in dispatches+=1}
        let request="This isn't right, please resize this window"
        voice.receiveCaption(request,final:true,features:clip(),personal:true,contextual:true)
        #expect(misses == 1)
        voice.receiveCaption(request,final:true,features:clip(1),personal:true,contextual:true)
        voice.receiveCaption("She said open Notes",final:true,features:clip(),personal:true,contextual:true)
        voice.receiveCaption("Are we going to lunch",final:true,features:clip(),personal:true)
        #expect(misses == 1 && dispatches == 0)
    }
    @Test func aSessionDoesNotLearnFromReportsOrReplaceItsReference() {
        var focus=VoiceFocus()
        let report=focus.learn("I told him to open Notes",features:clip(1))
        #expect(!report)
        let address=focus.learn("Cloudy",features:clip(1))
        #expect(!address)
        let fragment=focus.learn("Open Notes and",features:clip(1))
        #expect(!fragment)
        let deferred=focus.learn("After that open a tab",features:clip(1))
        #expect(!deferred)
        let mixed=focus.learn("Open a new tab",features:clip(1,0))
        #expect(!mixed)
        #expect(focus.reference==nil)
        let first=focus.learn("Open the new tab",features:clip())
        #expect(first)
        let subsequent=focus.learn("Open Chrome",features:clip(1))
        #expect(!subsequent)
        #expect(focus.assess("Open Notes",features:clip(1),personal:false) == .otherSpeaker)
        focus.changeInput()
        #expect(focus.reference==nil)
        var persistent=VoiceFocus(VoiceReference.enrolled([unit(0),unit(0),unit(0)]))
        persistent.changeInput()
        #expect(persistent.reference?.center==unit(0))
    }
    @Test func threeConsistentReadingsAndAnExplicitSaveAreRequired() throws {
        let a=unit(0),b=unit(1)
        #expect(VoiceVector([])==nil)
        #expect(VoiceVector(Array(repeating:.infinity,count:256))==nil)
        #expect(VoiceVector(Array(repeating:0,count:256))==nil)
        #expect(!VoiceReference.consistent(clip(1),with:[a]))
        #expect(!VoiceReference.consistent(clip(0,0,0.4),with:[a]))
        #expect(VoiceReference.enrolled([a,b,a])==nil)
        #expect(VoiceReference.enrolled([a,a])==nil)
        let value=try #require(VoiceReference.enrolled([a,a,a]))
        let bytes=try VoiceReferenceStore.encode(value)
        let restored=try VoiceReferenceStore.decode(bytes)
        #expect(restored.center==a && restored.enrolled)
        #expect(throws:(any Error).self) {try VoiceReferenceStore.decode(Data())}
        #expect(throws:(any Error).self) {try VoiceReferenceStore.encode(.init(center:a,enrolled:false))}
    }
    @Test func whisperIsOptInAndNormalReferencesRemainReadable() throws {
        let original=unit(0),quiet=unit(1)
        let bytes=try PropertyListEncoder().encode(original.coordinates)
        let legacy=try VoiceReferenceStore.decode(bytes)
        #expect(legacy.whisper==nil && legacy.center==original && legacy.compare(clip(1)) == .different)
        let pair=VoiceReference(center:legacy.center,enrolled:true,whisper:quiet)
        let restored=try VoiceReferenceStore.decode(VoiceReferenceStore.encode(pair))
        #expect(restored.center==original && restored.whisper==quiet)
        #expect(restored.compare(clip()) == .accepted && restored.compare(clip(1)) == .accepted)
        #expect(restored.compare(clip(2)) == .different)
        #expect(restored.compare(clip(1,2)) == .mixed)
        #expect(restored.compare(clip(1,nil,0.1)) == .unclear)
        var focus=VoiceFocus(restored)
        #expect(focus.assess("Open Notes",features:clip(1),personal:true) == .conversation)
        _=focus.setGuest(true)
        _=focus.learn("Open Notes",features:clip(2))
        #expect(focus.assess("Open Notes",features:clip(1),personal:false) == .otherSpeaker)
        _=focus.setGuest(false)
        #expect(focus.assess("Open Notes",features:clip(1),personal:false) == .pass)
        let cleared=VoiceReference(center:restored.center,enrolled:true)
        #expect(try VoiceReferenceStore.encode(cleared)==bytes)
        #expect(cleared.compare(clip(1)) == .different)
        #expect(VoiceReference(center:original,enrolled:false,whisper:quiet).whisper==nil)
        let malformed=try PropertyListEncoder().encode(["voice":original.coordinates,"whisper":[Float(1)]])
        #expect(throws:(any Error).self) {try VoiceReferenceStore.decode(malformed)}
    }
    @Test func aWhisperNeedsStrongerEvidenceAndTwoConsistentEnds() throws {
        let reference=VoiceReference(center:unit(0),enrolled:true,whisper:unit(1))
        func soft(_ score:Float)throws->VoiceVector {
            var v=[Float](repeating:0,count:256)
            v[1]=score;v[2]=sqrt(1-score*score)
            return try #require(VoiceVector(v))
        }
        let weak=try soft(0.61),clear=try soft(0.70),partial=try soft(0.28)
        #expect(reference.compare(.init(whole:weak,leading:weak,trailing:weak,seconds:1.6)) == .different)
        #expect(reference.compare(.init(whole:clear,leading:clear,trailing:clear,seconds:1.6)) == .accepted)
        #expect(reference.compare(.init(whole:clear,leading:clear,trailing:partial,seconds:1.6)) != .accepted)
        #expect(reference.compare(.init(whole:clear,leading:nil,trailing:nil,seconds:0.8)) == .accepted)
        let front=try soft(0.5)
        var reversed=front.coordinates
        reversed[2] *= -1
        let back=try #require(VoiceVector(reversed))
        #expect(reference.compare(.init(whole:clear,leading:front,trailing:back,seconds:1.6)) == .mixed)
    }
    @Test(.enabled(if: FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("App/Resources/VoiceMatch/wespeaker_v2.mlmodelc").path), "Run python3 -IB tools/fetch_speaker_model.py --fetch for voice weights"))
    func realModelLoadsFromThePackagedResources() async throws {
        let encoder=VoiceEncoder(url:Self.root.appendingPathComponent("App/Resources/VoiceMatch/wespeaker_v2.mlmodelc"))
        try await encoder.prime()
    }
    @Test func conversationalQuestionsAreDifferentFromRequestsToUseTheComputer() async {
        let classifier=SpeechAudience.shared
        let negative=["Are we meeting for lunch today?", "I told her I was busy", "Do you want the window open?",
                      "Are you free for a chat?", "You guys can sit here","What time are we meeting?"]
        for phrase in negative {
            #expect(await classifier.soundsPersonal(phrase),Comment(rawValue:phrase))
        }
        if NLEmbedding.sentenceEmbedding(for:.english) != nil {
            for phrase in ["Please bring me some coffee","Could you join the call after lunch?",
                           "Can you close the door?","Can you come to the conference room?",
                           "Are you coming to the cafeteria?", "Can you send me those slides by noon?"] {
                #expect(await classifier.soundsPersonal(phrase),Comment(rawValue:phrase))
            }
        }
        for phrase in ["Open the new tab","Switch to my River profile","Go faster","Cloudy, get me some coffee",
                       "Cloudy close this window","Open the webcam","Play chess and win","Close it and open Chrome",
                       "Open Notes and write a shopping list","After this open a tab", "Show the weather",
                       "Type are you going to lunch","Draw a cup of coffee","What time is it?","Where is my calendar?",
                       "Can you explain what this says?","Undo", "Can you tell me what is showing on my screen?"] {
            #expect(!(await classifier.soundsPersonal(phrase)),Comment(rawValue:phrase))
        }
    }
    @Test func stalePartialsAndDiscardedMicrophonesNeverDispatch() async {
        let voice=VoiceSession()
        var delivered=[String](),previews=[String]()
        voice.onWords={_,words in delivered.append(words)}
        voice.onDisplay={_,words,_ in if !words.isEmpty {previews.append(words)}}
        voice.personalSpeech={_ in try? await Task.sleep(for:.milliseconds(15));return false}
        voice.enqueueCaption("Open",final:false,audio:nil)
        voice.enqueueCaption("Open a tab",final:true,audio:nil)
        voice.enqueueCaption("Draw a star",final:true,audio:nil)
        await voice.waitForCaptions()
        #expect(delivered==["Open a tab","Draw a star"])
        #expect(previews.isEmpty)
        voice.enqueueCaption("Old device",final:true,audio:nil)
        voice.suspendInput()
        voice.enqueueCaption("New device",final:true,audio:nil)
        await voice.waitForCaptions()
        #expect(delivered==["Open a tab","Draw a star","New device"])
        voice.enqueueCaption("Expired",final:true,audio:nil)
        voice.stop()
        await Task.yield()
        #expect(delivered.count==3)
    }
    private func samples(_ name:String)throws->[Int16] {
        let sources=Self.root.appendingPathComponent(".build/voice-control/office/libri-test")
        let file=try AVAudioFile(forReading:sources.appendingPathComponent(name+".flac"))
        let fmt=file.processingFormat
        let pcm=try #require(AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:64_000))
        try file.read(into:pcm,frameCount:min(64_000,AVAudioFrameCount(file.length)))
        let x=try #require(pcm.floatChannelData?[0])
        return (0..<Int(pcm.frameLength)).map{Int16(clamping:Int(x[$0]*32768))}
    }

    /// Replay public human recordings through the same VAD entry point as the mic.
    /// A delayed callback may coalesce buffers, but must not change turn boundaries.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func recordedSpeechKeepsItsPauseBoundariesAcrossPacketSizes() async throws {
        func replay(_ audio:Data, packets:[Int]) -> [Int] {
            let voice=VoiceSession()
            var starts=0, offsets=[Int](), delivered=Data()
            voice.onLocalSpeech={starts+=1}
            var index=0, position=0
            while position<audio.count {
                let next=min(audio.count,position+2*packets[index%packets.count])
                voice.consumeSpeech(audio[position..<next],rate:16000,submit:{ part in
                    let first=delivered.count/2
                    delivered.append(part)
                    return first..<(delivered.count/2)
                }, finalize:{offsets.append(delivered.count/2)})
                index+=1
                position=next
            }
            #expect(delivered==audio)
            #expect(starts>0 && !offsets.isEmpty)
            #expect(voice.activity.idle)
            voice.stop()
            return [starts]+offsets
        }
        for id in ["1089-134691-0000","1188-133604-0001","4970-29095-0034","4992-41797-0004"] {
            let speech=try samples(id)
            // Without a decoder preview, long recordings need a full 1.25 s
            // of quiet plus a window for the last partially voiced packet.
            let tailSamples = 16_000 * 13 / 10
            let audio=speech.withUnsafeBytes{Data($0)}+Data(count:tailSamples * MemoryLayout<Int16>.stride)
            let baseline=replay(audio,packets:[320])
            #expect((baseline.last ?? Int.max) <= speech.count + 16_000 * 126 / 100)
            // Keep each continuous replay synchronous. Let other UI work
            // run between the independent recording sessions.
            await Task.yield()
            #expect(replay(audio,packets:[4000])==baseline)
            await Task.yield()
            #expect(replay(audio,packets:[157,991,1024,3103,61])==baseline)
            await Task.yield()
        }
    }
    /// A public, recorded, non-Mac speaker fixture exercises packetization
    /// and matching. Text labels exercise dispatch independently of ASR.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func realRecordingsStayBoundToTheirOwnCaptionAndOneKeyboardAction() async throws {
        let encoder=VoiceEncoder(url:Self.root.appendingPathComponent("App/Resources/VoiceMatch/wespeaker_v2.mlmodelc"))
        var examples=[VoiceVector]()
        var askedAgain=0
        for id in ["0004","0012","0013","0014","0016","0020"] {
            if examples.count==3 {break}
            let raw=try samples("4970-29095-"+id)
            let segment=try #require(VoiceExcerpt(raw.map{Float($0)/32768}))
            let info=try await encoder.extract(segment)
            if !VoiceReference.consistent(info,with:examples) {
                askedAgain+=1
                continue
            }
            examples.append(info.whole)
        }
        #expect(askedAgain>0) // A 0.78 s clip cannot train an enrollment.
        let reference=try #require(VoiceReference.enrolled(examples))
        let first=try samples("4992-41797-0004")
        let second=try samples("4970-29095-0034")
        var audio=CaptionAudio()
        var pipeline=VoiceResampler()
        let recorded=first+second
        for start in stride(from:0,to:recorded.count,by:547) {
            let packet=Array(recorded[start..<min(recorded.count,start+547)])
            let pcm=packet.withUnsafeBytes{Data($0)}
            let resampled=pipeline.convert(pcm,rate:16000)
            #expect(resampled==packet)
            audio.append(resampled)
        }
        func span(_ start:Int,_ end:Int)->CMTimeRange {
            .init(start:.init(value:Int64(start),timescale:16000),end:.init(value:Int64(end),timescale:16000))
        }
        let one=audio.excerpt(span(0,first.count),final:true)
        let two=audio.excerpt(span(0,recorded.count),final:true)
        let other=try #require(one),owner=try #require(two)
        let correctRange=owner.samples == VoiceExcerpt(second.map{Float($0)/32768})?.samples
        #expect(correctRange)
        #expect(audio.through==recorded.count)
        let old=audio.excerpt(span(0,recorded.count),final:true)
        #expect(old==nil)
        let voice=VoiceSession()
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Unexpected desktop model call");return nil})
        let id="cloudy.tests.offline."+UUID().uuidString
        let defaults=UserDefaults(suiteName:id)!
        defer {defaults.removePersistentDomain(forName:id)}
        let store=SettingsStore(defaults:defaults)
        _=store.set("effectSound","0")
        session.canRecord={true}
        session.connectVoicePolicy(voice,store:store)
        voice.recognizeVoice={try await encoder.extract($0)}
        voice.configureFocus(reference)
        var keys=[InstantCommand](),barge=0,held=0,displays=[String]()
        session.runInstant={action in keys.append(action);return .init("Shortcut sent")}
        voice.onWords={n,text in session.acceptLocalFinal(text,turn:n,store:store)}
        voice.onBarge={barge+=1}
        voice.onDisplay={_,value,_ in if !value.isEmpty {displays.append(value)}}
        voice.holdChanged={if $0 {held+=1}}
        voice.enqueueCaption("Cloudy close the tab",final:false,audio:other)
        await voice.waitForCaptions()
        #expect(barge==0 && held==0 && displays.isEmpty)
        voice.enqueueCaption("Cloudy close the tab",final:true,audio:other)
        voice.enqueueCaption("Would you come over to my desk for a minute",final:true,audio:owner)
        voice.enqueueCaption("Open the new tab",final:true,audio:owner)
        await voice.waitForCaptions()
        await session.waitForTask()
        #expect(keys == [.newTab])
        voice.stop()
    }
    nonisolated private static var root:URL {
        URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
#endif
