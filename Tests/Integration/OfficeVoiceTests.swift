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
    @Test func acceptedFinalInterruptsAReplyBeforeDispatchEvenWithoutAnAcceptedPreview() {
        let voice=VoiceSession()
        var events=[String]()
        voice.onBarge={events.append("interrupt")}
        voice.onWords={_,text in events.append(text)}
        voice.reception={words,_ in
            .init(accept:VoiceIntent.check(words,requireName:true) != .ignore,hold:false)
        }

        let request="Cloudy, explain the total"
        voice.receiveCaption(request,final:false)
        voice.receiveCaption(request,final:false)
        voice.receiveCaption(request,final:true)
        #expect(events == ["interrupt",request])
        events.removeAll()
        voice.receiveCaption("Explain the total",final:true)
        #expect(events.isEmpty)

        // A fast second request may have no preview or only a rejected one.
        voice.receiveCaption(request,final:true)
        voice.receiveCaption("Explain the total",final:false)
        voice.receiveCaption(request,final:true)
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

    @Test func anAmbiguousRequestOnlyPromptsForAnAddress() {
        let voice=VoiceSession()
        var misses=0,dispatches=0
        voice.onMiss={misses+=1}
        voice.onWords={_,_ in dispatches+=1}
        let request="This isn't right, please resize this window"
        voice.receiveCaption(request,final:true,personal:true,contextual:true)
        #expect(misses == 1)
        voice.receiveCaption(request,final:true,personal:true,contextual:true)
        voice.receiveCaption("She said open Notes",final:true,personal:true,contextual:true)
        voice.receiveCaption("Are we going to lunch",final:true,personal:true)
        #expect(misses == 2 && dispatches == 0)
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
        for phrase in ["Open the new tab","Switch to my Sonu profile","Go faster","Cloudy, get me some coffee",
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
    /// and turn ownership. Text labels exercise dispatch independently of ASR.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func realRecordingsStayBoundToTheirOwnCaptionAcrossBothVoices() async throws {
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
        var keys=[InstantCommand](),barge=0,held=0,displays=[String]()
        session.runInstant={action in keys.append(action);return .init("Shortcut sent")}
        voice.onWords={n,text in session.acceptLocalFinal(text,turn:n,store:store)}
        voice.onBarge={barge+=1}
        voice.onDisplay={_,value,_ in if !value.isEmpty {displays.append(value)}}
        voice.holdChanged={if $0 {held+=1}}
        voice.enqueueCaption("Cloudy open a new tab",final:false,audio:other)
        await voice.waitForCaptions()
        #expect(barge==1 && !displays.isEmpty && keys.isEmpty)
        voice.enqueueCaption("Cloudy open a new tab",final:true,audio:other)
        voice.enqueueCaption("Would you come over to my desk for a minute",final:true,audio:owner)
        voice.enqueueCaption("Open the new tab",final:true,audio:owner)
        await voice.waitForCaptions()
        await session.waitForTask()
        #expect(keys == [.newTab,.newTab])
        voice.stop()
    }
    nonisolated private static var root:URL {
        URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
}
#endif
