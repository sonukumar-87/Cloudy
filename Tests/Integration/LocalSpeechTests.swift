#if SWIFT_PACKAGE
import Foundation
import AVFoundation
import Testing
@testable import DesktopAssistant

@MainActor struct LocalSpeechTests {
    nonisolated private static var root:URL {URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()}

    @Test func onlyInstalledEnglishDefaultsToParakeet() {
        let english=Locale(identifier:"en_IN"), hindi=Locale(identifier:"hi_IN")
        #expect(LocalSpeechEngine.resolved("",locale:english,installed:true) == .parakeet)
        #expect(LocalSpeechEngine.resolved("automatic",locale:hindi,installed:true) == .apple)
        #expect(LocalSpeechEngine.resolved("automatic",locale:english,installed:false) == .apple)
        #expect(LocalSpeechEngine.resolved("apple",locale:english,installed:true) == .apple)
    }
    @Test func wrappedPCMIsBoundedAndFinalizedAudioIsInaccessible() {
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

    // Use an existing public LibriSpeech recording. No microphone, API or task executor.
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1" &&
                   FileManager.default.fileExists(atPath:Self.root.appendingPathComponent("Build/LocalSpeech/start").path)))
    func publicRecordingThroughLiveCaptureAndKeyRelease() async throws {
        let file=try AVAudioFile(forReading:Self.root.appendingPathComponent(".build/voice-control/office/libri-test/1089-134691-0000.flac"))
        let buffer=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length)))
        try file.read(into:buffer)
        let encoder=VoiceEncoder(url:Self.root.appendingPathComponent("App/Resources/VoiceMatch/wespeaker_v2.mlmodelc"))
        for held in [false,true] {
            let input=VoiceSample(rate:16000)
            let decoder=LocalCaptionStream(directory:Self.root.appendingPathComponent("Build/LocalSpeech"))
            let caption=VoiceCaption(engine:.parakeet,injected:decoder)
            let session=VoiceSession()
            var results=[String](),errors=[String]()
            session.recognizeVoice={try await encoder.extract($0)}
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
                // Keep the test burst inside the three-second live input buffer.
                let tail=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:9600))
                tail.frameLength=9600
                tail.floatChannelData![0].initialize(repeating:0,count:9600)
                input.append(tail)
                for _ in 0..<180 {
                    if !errors.isEmpty || !results.isEmpty {break}
                    try await Task.sleep(for:.milliseconds(15))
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
