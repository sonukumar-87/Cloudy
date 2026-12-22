#if SWIFT_PACKAGE
import Testing
import Foundation
import CoreMedia
import os
import AVFoundation
import AudioToolbox
import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct DictationTurnTests {
    @Test func automaticKeepsItsPickerIdentityAndLanguageControl() {
        let en=Locale(identifier:"en_US"),fr=Locale(identifier:"fr_FR")
        let automatic=LocalVoiceSelection("automatic",locale:en,installed:true)
        #expect(automatic.choice == .automatic)
        #expect(automatic.decoder == .parakeet)
        #expect(automatic.showsLanguage)
        #expect(LocalVoiceSelection("automatic",locale:fr,installed:true).decoder == .apple)
        #expect(LocalVoiceSelection("",locale:en,installed:false).decoder == .apple)
        #expect(LocalVoiceSelection("apple",locale:en,installed:true).decoder == .apple)
        let pinned=LocalVoiceSelection("parakeet",locale:fr,installed:false)
        #expect(pinned.decoder == .parakeet)
        #expect(!pinned.showsLanguage)
    }

    @Test func recognitionSummaryFollowsInstalledDecoderAndFlagsLanguageChanges() {
        let fr=Locale(identifier:"fr_FR"),en=Locale(identifier:"en_US")
        let fallback=VoiceCaption.selectRecognition(locale:fr,dictation:[en],speech:[],dictationMatch:nil,speechMatch:nil)
        #expect(fallback?.changesLanguage(from:fr) == true)
        #expect(fallback?.summary(for:fr).contains("instead") == true)
        #expect(fallback?.title.hasPrefix("Apple Dictation · ") == true)
        let same=VoiceCaption.selectRecognition(locale:fr,dictation:[en],speech:[fr],dictationMatch:nil,speechMatch:nil)
        #expect(same?.title.hasPrefix("Apple Speech · ") == true)
        #expect(same?.changesLanguage(from:Locale(identifier:"fr_CA")) == false)
        #expect(same?.summary(for:fr).contains("instead") == false)
        #expect(VoiceCaption.selectRecognition(locale:fr,dictation:[],speech:[],dictationMatch:nil,speechMatch:nil) == nil)
    }

    @Test func installedLocaleBeatsAnEquivalentAcrossModels() {
        let us=Locale(identifier:"en_US"),india=Locale(identifier:"en_IN")
        for requested in [india,Locale(identifier:"en_US@rg=inzzzz")] {
            let choice=VoiceCaption.selectRecognition(locale:requested,dictation:[us],speech:[india],
                                                     dictationMatch:us,speechMatch:india)
            #expect(choice?.locale == india)
            #expect(choice?.modelLabel == "Apple Speech")
            #expect(choice?.localeLabel.isEmpty == false)
        }
        let explicit=VoiceCaption.selectRecognition(locale:us,dictation:[us],speech:[india,us],
                                                    dictationMatch:us,speechMatch:us)
        #expect(explicit?.locale == us)
        #expect(explicit?.modelLabel == "Apple Dictation")
    }
    @Test func supportedButUninstalledModelsAreNeverChosen() {
        let india=Locale(identifier:"en_IN"),us=Locale(identifier:"en_US")
        let fallback=VoiceCaption.selectRecognition(locale:india,dictation:[us],speech:[],
                                                    dictationMatch:us,speechMatch:india)
        #expect(fallback?.locale == us)
        #expect(VoiceCaption.selectRecognition(locale:india,dictation:[],speech:[],
                                              dictationMatch:india,speechMatch:india) == nil)
    }
    @Test func oneSecondBreathDoesNotSplitDictationOrLongSpeech() {
        for hint in ["Type very","Open Notes and",""] {
            var gate=LiveSpeechGate()
            let end=hint.isEmpty ? 40000 : 6400
            #expect(gate.hear(true,samples:0..<end) == .began(1))
            if !hint.isEmpty {gate.noteCaption(hint,endingAt:end)}
            #expect(gate.hear(false,samples:end..<(end+16000)) == nil)
            #expect(gate.hear(true,samples:(end+16000)..<(end+19200)) == nil)
            #expect(gate.hear(false,samples:(end+19200)..<(end+39199)) == nil)
            #expect(gate.hear(false,samples:(end+39199)..<(end+39200)) == .quiet(1,finalize:true))
        }
    }
    @Test(arguments: [
        "Scroll to the bottom of this page",
        "Cloudy, open the first link in a new tab.",
        "Move the pointer to the top right corner of the screen"
    ])
    func currentSingleActionClosesAt295Milliseconds(_ words:String) {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<48_000)
        _=gate.hear(false,samples:48_000..<49_600)
        #expect(gate.untilPause==18_400)
        gate.noteCaption(words,endingAt:48_000)
        #expect(gate.untilPause==3_120)
        #expect(gate.hear(false,samples:49_600..<52_719)==nil)
        #expect(gate.hear(false,samples:52_719..<52_720) == .quiet(1,finalize:true))
    }

    @Test(arguments: [
        "Open the first link in a new",
        "Move the first file in this folder",
        "Switch from this tab to the next",
        "Open the first link in the new tab and",
        "Open the first link then select the text",
        "Open the first link click the next button",
        "Open the first link in a new tab...",
        "Open the first link in the window, the next tab",
        "Type open the first link in a new tab",
        "And write the next line in this document",
        "Cloudy, the first item in this browser window",
        "Which of the tabs is the current tab",
        "After this open the first link in a new tab"
    ])
    func ambiguousLongPreviewsKeepTheFullBreath(_ words:String) {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<48_000)
        gate.noteCaption(words,endingAt:48_000)
        #expect(gate.hear(false,samples:48_000..<67_999)==nil)
        #expect(gate.hear(false,samples:67_999..<68_000) == .quiet(1,finalize:true))
    }

    @Test func longActionMustStillCoverTheLatestSpeech() {
        let words="Scroll to the bottom of this page"
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<48_000)
        gate.noteCaption(words,endingAt:47_999)
        #expect(gate.untilPause==20_000)
        gate.noteCaption(words,endingAt:48_000)
        #expect(gate.untilPause==4_720)
        // A resumed sentence invalidates even a previously complete preview.
        _=gate.hear(false,samples:48_000..<51_200)
        _=gate.hear(true,samples:51_200..<51_360)
        #expect(gate.untilPause==20_000)
        gate.noteCaption(words+" and",endingAt:51_360)
        gate.noteCaption(words,endingAt:48_000)
        #expect(gate.hear(false,samples:51_360..<67_360)==nil)
        gate.noteCaption(words,endingAt:51_360)
        #expect(gate.untilPause==4_000) // Cannot backdate a cut past submitted audio.
    }

    @Test func dictatedActionKeepsItsBreathUntilTheNextTurn() {
        let words="Scroll to the bottom of this page"
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<16_000)
        gate.noteCaption("Type the following",endingAt:16_000)
        _=gate.hear(true,samples:16_000..<48_000)
        gate.noteCaption(words,endingAt:48_000)
        #expect(gate.untilPause==20_000)
        #expect(gate.hear(false,samples:48_000..<68_000) == .quiet(1,finalize:true))
        _=gate.hear(true,samples:68_000..<116_000)
        gate.noteCaption(words,endingAt:116_000)
        #expect(gate.untilPause==4_720)
    }

    @Test func longActionsRetainBufferedAndHeldBoundaries() {
        let words="Scroll to the bottom of this page"
        var held=LiveSpeechGate()
        _=held.hear(true,samples:0..<48_000)
        held.noteCaption(words,endingAt:48_000,held:true)
        #expect(held.untilPause==20_000)
        var buffered=LiveSpeechGate()
        _=buffered.hear(true,samples:0..<48_000)
        buffered.recordSubmission(through:52_720)
        buffered.noteCaption(words,endingAt:48_000)
        #expect(buffered.untilPause==20_000)
    }

    @Test func revisedShortCommandStillUsesTheFastPause() {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<6400)
        gate.noteCaption("Open",endingAt:3200)
        _=gate.hear(false,samples:6400..<8000)
        gate.noteCaption("Open Notes",endingAt:6400)
        #expect(gate.hear(false,samples:8000..<11120) == .quiet(1,finalize:true))
    }
    @Test func letterLabelsAndKeysAreCompleteButArticlesWait() {
        for words in ["Select column A","Select column a.","Choose option A","Press A.",
                      "Press the letter a","Press Command-A","Type A","Select A"] {
            #expect(!SpeechPhrase.unfinished(words))
        }
        for words in ["Select a","Open a","Type a…","Find a","Create a","Press a","Choose an"] {
            #expect(SpeechPhrase.unfinished(words))
        }
        #expect(!SpeechPhrase.needsBreath("Select column A"))
    }
    @Test func affirmationsStillNeedPermissionToAnswer() {
        for words in ["yes","yeah","right","all right","alright"] {
            func check(answering:Bool,name:Bool=false,background:Bool=false)->VoiceIntent.Directive {
                VoiceIntent.check(words,requireName:name,conversational:true,fragment:true,
                                  background:background,joining:true,answering:answering)
            }
            #expect(check(answering:false) == .ignore)
            #expect(check(answering:true) == .task(words))
            #expect(check(answering:true,name:true) == .ignore)
            #expect(check(answering:true,background:true) == .ignore)
        }
        #expect(VoiceIntent.check("thanks",conversational:true,joining:true,answering:true) == .ignore)
    }
    @Test func revisionCannotMoveThePauseBehindBufferedSamples() {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<6400)
        gate.noteCaption("Open",endingAt:3200)
        _=gate.hear(false,samples:6400..<11040)
        gate.recordSubmission(through:11140)
        gate.noteCaption("Open Notes",endingAt:6400)
        #expect(gate.untilPause>100)
    }
    @Test func spontaneousFinalAndRevisedTailProduceOneTask() {
        var turn=DictationTurn()
        let early=turn.receive("Type very",samples:0..<12000,final:true){_,_ in true}
        #expect(early.committed.isEmpty)
        #expect(early.preview?.words == "Type very")
        let duplicate=turn.receive("Type very",samples:0..<12000,final:true){_,_ in true}
        #expect(duplicate.committed.isEmpty && duplicate.preview == nil)
        let draft=turn.receive("bad",samples:12000..<36000,final:false){_,_ in true}
        #expect(draft.preview?.words == "Type very bad")
        let last=turn.receive("very good",samples:12000..<40000,final:true){_,_ in true}
        #expect(last.committed.isEmpty)
        let complete=turn.pause(signalEnd:40000,through:60000)
        #expect(complete?.words == "Type very very good")
        #expect(complete?.samples == 0..<40000)
        #expect(turn.pause(signalEnd:40000,through:60000) == nil)
    }
    @Test func delayedSegmentsRespectTheOriginalPause() {
        var turn=DictationTurn()
        _=turn.pause(signalEnd:48000,through:68000)
        let prefix=turn.receive("Write a",samples:0..<18000,final:true){_,_ in false}
        #expect(prefix.committed.isEmpty)
        let tail=turn.receive("letter",samples:18000..<48000,final:true){_,_ in false}
        #expect(tail.committed.map(\.words) == ["Write a letter"])
        let next=turn.receive("Open Notes",samples:69000..<75000,final:true){_,_ in false}
        #expect(next.committed.map(\.words) == ["Open Notes"])
    }
    @Test func stopWinsOverAnUnfinishedRequest() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes and",samples:0..<12000,final:true){_,_ in true}
        let stop=turn.receive("Stop",samples:12000..<18000,final:true){_,_ in true}
        #expect(stop.committed.map(\.words) == ["Stop"])
        #expect(turn.pause(signalEnd:18000,through:24000) == nil)
    }
    @Test func newTurnRetiresAnUnresolvedCorrectionAndItsLateFinal() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in true}
        _=turn.receive("actually open Safari",samples:12000..<23000,final:false){_,_ in true}
        #expect(turn.pause(signalEnd:23000,through:43000) == nil)
        #expect(turn.finished(through:43000) == nil)
        let later=ContinuousClock.now.advanced(by:.seconds(3))
        #expect(turn.recoverFinal(through:71000,at:later) == nil)
        let next=turn.receive("Stop",samples:72000..<80000,final:false){_,_ in true}
        #expect(next.committed.isEmpty)
        #expect(next.preview?.words == "Stop")
        #expect(next.preview?.samples == 72000..<80000)
        let late=turn.receive("actually open Safari",samples:12000..<23000,final:true){_,_ in false}
        #expect(late.committed.isEmpty && late.preview == nil)
        let stop=turn.receive("Stop",samples:72000..<80000,final:true){_,_ in true}
        #expect(stop.committed.map(\.words) == ["Stop"])
        #expect(turn.pause(signalEnd:80000,through:84720) == nil)
    }
    @Test func missingCorrectionCannotPrefixTheNextRequest() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in true}
        _=turn.receive("actually open Safari",samples:12000..<23000,final:false){_,_ in true}
        _=turn.pause(signalEnd:23000,through:43000)
        let next=turn.receive("Open Calendar",samples:45000..<56000,final:true){_,_ in true}
        #expect(next.committed.isEmpty)
        #expect(next.preview?.words == "Open Calendar")
        #expect(turn.finished(through:43000) == nil)
        let done=turn.pause(signalEnd:56000,through:60720)
        #expect(done?.words == "Open Calendar")
        #expect(done?.samples == 45000..<56000)
    }
    @Test func deliberatePauseKeepsACompleteEarlierRequestOnce() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in true}
        #expect(turn.pause(signalEnd:16000,through:20720) == nil)
        let next=turn.receive("Open Calendar",samples:22000..<33000,final:false){_,_ in true}
        #expect(next.committed.map(\.words) == ["Open Notes"])
        #expect(next.preview?.words == "Open Calendar")
        #expect(turn.finished(through:20720) == nil)
        _=turn.receive("Open Calendar",samples:22000..<33000,final:true){_,_ in true}
        #expect(turn.pause(signalEnd:33000,through:37720)?.words == "Open Calendar")
    }
    @Test func correctionCuesAllowABreathWithoutSlowingCompleteCommands() {
        for cue in ["actually", "I mean", "on second thought"] {
            let prefix="Open Notes, \(cue)…"
            #expect(SpeechPhrase.unfinished(prefix))
            #expect(!SpeechPhrase.unfinished("Type \(cue)"))
            var gate=LiveSpeechGate()
            _=gate.hear(true,samples:0..<12800)
            gate.noteCaption(prefix,endingAt:12800)
            #expect(gate.untilPause == 20000)
            #expect(gate.hear(false,samples:12800..<22400) == nil)
            #expect(gate.hear(true,samples:22400..<32000) == nil)
            var turn=DictationTurn()
            _=turn.receive(prefix,samples:0..<12800,final:true){_,_ in true}
            let revised=turn.receive("open Safari",samples:22400..<32000,final:true){_,_ in true}
            #expect(revised.committed.isEmpty)
            #expect(turn.pause(signalEnd:32000,through:52000)?.words == prefix+" open Safari")
        }
        for text in ["Open Notes","Stop","Cloudy, stop listening"] {
            var gate=LiveSpeechGate()
            _=gate.hear(true,samples:0..<12800)
            gate.noteCaption(text,endingAt:12800)
            #expect(gate.untilPause == 4720)
        }
    }
    @Test func splitLiteralControlsStayInTheDictation() {
        for (prefix,tail) in [("Type","stop"),("Write","hold on"),("Dictate","stop listening"),
                              ("Please type the word","cancel"),("Write she said","“stop”")] {
            var turn=DictationTurn()
            _=turn.receive(prefix,samples:0..<12000,final:true){_,_ in true}
            let draft=turn.receive(tail,samples:12000..<20000,final:false){_,_ in true}
            #expect(draft.committed.isEmpty)
            #expect(draft.preview?.words == prefix+" "+tail)
            let result=turn.receive(tail,samples:12000..<20000,final:true){_,_ in true}
            let words=prefix+" "+tail
            #expect(result.committed.isEmpty)
            #expect(result.preview?.words == words)
            #expect(turn.pause(signalEnd:20000,through:40000)?.words == words)
            #expect(VoiceIntent.check(words) == .task(words))
        }
    }
    @Test func intentionalInterruptionsStillCommitImmediately() {
        for (prefix,tail,start) in [("Type","Cloudy, stop",12000),("Write","Actually, cancel",12000),
                                    ("Type","stop now",12000),("Type","no stop",12000),
                                    ("Type hello","Stop",12000),("Dictate","stop listening",16720),
                                    ("Type","hold on",21600),("Open Notes and","stop everything",12000)] {
            var turn=DictationTurn()
            _=turn.receive(prefix,samples:0..<12000,final:true){_,_ in true}
            let draft=turn.receive(tail,samples:start..<30000,final:false){_,_ in true}
            #expect(draft.committed.isEmpty)
            #expect(draft.preview?.words == tail)
            let result=turn.receive(tail,samples:start..<30000,final:true){_,_ in true}
            #expect(result.committed.map(\.words) == [tail])
            #expect(result.committed.first?.samples == start..<30000)
            #expect(result.preview == nil)
            #expect(turn.pause(signalEnd:30000,through:50000) == nil)
        }
    }
    @Test func drainedPauseReleasesANoisyTailOnlyOnce() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in true}
        #expect(turn.pause(signalEnd:16000,through:20720) == nil)
        #expect(turn.finished(through:20720)?.words == "Open Notes")
        #expect(turn.finished(through:20720) == nil)
        _=turn.receive("Write a note",samples:21000..<32000,final:true){_,_ in true}
        #expect(turn.finished(through:20720) == nil)
        #expect(turn.pause(signalEnd:32000,through:52000)?.words == "Write a note")
    }
    @Test func finalWithShorterSilenceReplacesItsOwnPreviewOnce() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes",samples:0..<12800,final:false){_,_ in true}
        let final=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in true}
        #expect(final.committed.isEmpty)
        let cut=turn.pause(signalEnd:12480,through:17200)
        #expect(cut?.words=="Open Notes" && cut?.samples==0..<12000)
        #expect(turn.finished(through:17200)==nil)
        // A real correction that outlasts the final still blocks it.
        _=turn.receive("Open Notes instead",samples:18000..<30800,final:false){_,_ in true}
        _=turn.receive("Open Notes",samples:18000..<30000,final:true){_,_ in true}
        #expect(turn.pause(signalEnd:30480,through:35200)==nil)
        #expect(turn.finished(through:35200)==nil)
    }
    @Test func trimmedNativeFinalSurvivesFormattingAndRepeatedAttempts() {
        for pauseFirst in [false,true] {
            var turn=DictationTurn()
            var words=[String]()
            for (i,length) in [12800,14400,14400].enumerated() {
                let start=i*32000,end=start+12000,cut=start+17200
                let provisional=turn.receive("open  Notes",samples:start..<start+length,final:false){_,_ in true}
                #expect(provisional.committed.isEmpty)
                if pauseFirst {#expect(turn.pause(signalEnd:start+12480,through:cut)==nil)}
                let result=turn.receive("Open Notes.",samples:start..<end,final:true){_,_ in !pauseFirst}
                if !pauseFirst {#expect(result.committed.isEmpty)}
                words+=result.committed.map(\.words)
                if !pauseFirst,let final=turn.pause(signalEnd:start+12480,through:cut) {words.append(final.words)}
                #expect(turn.finished(through:cut)==nil)
                let duplicate=turn.receive("Open Notes.",samples:start..<end,final:true){_,_ in false}
                #expect(duplicate.committed.isEmpty && duplicate.preview==nil)
            }
            #expect(words==Array(repeating:"Open Notes.",count:3))
        }
    }
    @Test func trimmedNativeFinalCannotDiscardAnUnresolvedSuffix() {
        for (draft,range) in [("Open Notes instead",0..<14400),("Open Notes Notes",0..<14400),
                              ("Open Notes",1600..<14400),("Open Notes",0..<24000)] {
            var turn=DictationTurn()
            _=turn.receive(draft,samples:range,final:false){_,_ in true}
            _=turn.pause(signalEnd:12480,through:17200)
            let result=turn.receive("Open Notes.",samples:0..<12000,final:true){_,_ in false}
            #expect(result.committed.isEmpty)
            #expect(turn.finished(through:17200)==nil)
            #expect(turn.recoverFinal(through:64000,at:.now.advanced(by:.seconds(3)))==nil)
        }
    }
    @Test func speakerEvidenceUsesTheClippedWordsOwnPause() throws {
        var speech=CaptionSpeech(),turn=DictationTurn()
        speech.begin(18000)
        _=turn.receive("Yes",samples:20000..<24000,final:true){_,_ in true}
        speech.close(signalEnd:24000,through:28720)
        let paused=turn.pause(signalEnd:24000,through:28720)
        let final=try #require(paused)
        speech.begin(30000)
        speech.close(signalEnd:42000,through:46720)
        // The next speaker is already buffered. Keep Apple's original
        // caption clock and recover the first speaker's full 375 ms.
        #expect(final.samples==20000..<24000)
        #expect(speech.ranges(for:final.samples,final:true,through:0,end:46720)==[18000..<24000])
        #expect(speech.ranges(for:18000..<22000,final:true,through:0,end:46720)==[18000..<24000])
        #expect(speech.ranges(for:20000..<22000,final:false,through:0,end:46720)==[20000..<22000])
        #expect(speech.ranges(for:28720..<46720,final:true,through:24000,end:46720)==[30000..<42000])
        #expect(speech.ranges(for:20000..<42000,final:true,through:0,end:46720).isEmpty)
    }
    @Test func heldSpeakerEvidenceUsesOnlyACurrentDetectorReading() {
        var speech=CaptionSpeech()
        speech.begin(6400)
        speech.observe(signalEnd:14400,through:18000)
        #expect(speech.ranges(for:0..<18000,final:false,through:0,end:18000)==[6400..<14400])
        var drained=speech
        speech.release(through:18000)
        #expect(speech.ranges(for:0..<18000,final:true,through:0,end:18000)==[6400..<14400])
        // More samples arrived on release. An older reading cannot clip them.
        drained.release(through:20500)
        #expect(drained.ranges(for:0..<20500,final:true,through:0,end:20500)==[6400..<20500])
    }
    @Test func speakerEvidenceCannotBorrowFromRejectedOrUnrelatedIntervals() {
        var speech=CaptionSpeech()
        speech.begin(1000)
        speech.close(signalEnd:11000,through:15720)
        speech.begin(17000)
        speech.close(signalEnd:0,through:23000)
        speech.begin(25000)
        for span in [1000..<11000,11000..<15000,17000..<21000,23000..<24900,25000..<33000] {
            #expect(speech.ranges(for:span,final:true,through:11000,end:32000).isEmpty)
        }
        #expect(speech.ranges(for:2000..<11000,final:true,through:8000,end:32000)==[8000..<11000])
        #expect(speech.ranges(for:21000..<32000,final:false,through:11000,end:32000)==[25000..<32000])
    }
    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func shortSpeakerEvidenceKeepsOnlyTheQuietEndOfItsOwnPause() throws {
        // A 280 ms real speech excerpt followed by 20 ms of quiet. Trimming
        // back to the detected end used to discard the entire match input.
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file=try AVAudioFile(forReading:root.appendingPathComponent(".build/voice-control/office/libri-test/4970-29095-0034.flac"))
        file.framePosition=64000
        let buffer=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:4800))
        try file.read(into:buffer,frameCount:4800)
        let data=try #require(buffer.floatChannelData?[0])
        try #require(file.processingFormat.sampleRate==16000 && buffer.frameLength==4800)
        let samples=(0..<4800).map {Int16(clamping:Int(data[$0]*32767))}
        let natural=try #require(VoiceExcerpt(samples.map{Float($0)/32768}))
        #expect(natural.voicedSeconds>=0.24)
        #expect(VoiceExcerpt(samples.prefix(4480).map{Float($0)/32768})==nil)
        func prepare(_ audio:[Int16],end:Int=4480,cut:Int=4800)->CaptionAudio {
            var window=CaptionAudio()
            window.append(audio)
            window.speech.begin(0)
            window.speech.close(signalEnd:end,through:cut)
            return window
        }
        var window=prepare(samples)
        #expect(window.excerpt(samples:0..<4480,final:false)==nil)
        let result=window.excerpt(samples:0..<4480,final:true)
        let accepted=try #require(result)
        #expect(accepted.voicedSeconds==natural.voicedSeconds)
        #expect(accepted.samples==natural.samples)
        #expect(window.excerpt(samples:0..<4800,final:true)==nil)

        // A second speaker, another pause or too little actual voice
        // must never supply the missing duration.
        var loudTail=prepare(Array(samples.prefix(4480))+Array(samples.prefix(320)))
        #expect(loudTail.excerpt(samples:0..<4480,final:true)==nil)
        var separate=prepare(samples,cut:4480)
        separate.speech.begin(4480)
        #expect(separate.excerpt(samples:0..<4480,final:true)==nil)
        var short=prepare(samples,end:3520)
        #expect(short.excerpt(samples:0..<3520,final:true)==nil)
    }

    @Test func longSpeakerEvidenceIncludesBothEndsAndNoDecoderPadding() {
        var speech=CaptionSpeech()
        let start=6400,last=start+18*16000,cut=last+20000
        speech.begin(start)
        #expect(speech.needsLeadingSamples(from:start,since:cut-14*16000))
        speech.close(signalEnd:last,through:cut)
        let ranges=speech.ranges(for:0..<cut,final:true,through:0,end:cut)
        #expect(ranges==[start..<start+80000,last-80000..<last])
        #expect(ranges.reduce(0){$0+$1.count}==VoiceExcerpt.maximum)
        #expect(speech.needsLeadingSamples(from:start,since:cut-14*16000))
        #expect(!speech.needsLeadingSamples(from:start,since:last))
        #expect(speech.ranges(for:0..<cut,final:true,through:cut,end:cut).isEmpty)
    }
    @Test func pauseBeforeShorterFinalCannotPromoteAnUnresolvedCorrection() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes instead",samples:0..<12800,final:false){_,_ in true}
        #expect(turn.pause(signalEnd:12480,through:17200)==nil)
        let late=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in false}
        #expect(late.committed.isEmpty)
        #expect(turn.finished(through:17200)==nil)
    }
    @Test func continuousNoiseCannotStrandANativeFinalOrPromoteAPreview() {
        var turn=DictationTurn()
        _=turn.receive("Open Notes",samples:0..<12000,final:true){_,_ in true}
        let later=ContinuousClock.now.advanced(by:.seconds(3))
        #expect(turn.recoverFinal(through:48000) == nil)
        #expect(turn.recoverFinal(through:16000,at:later) == nil)
        #expect(turn.recoverFinal(through:48000,at:later)?.words == "Open Notes")
        #expect(turn.recoverFinal(through:48000,at:later) == nil)
        _=turn.receive("Write a",samples:48000..<60000,final:true){_,_ in true}
        _=turn.receive("letter",samples:60000..<69000,final:false){_,_ in true}
        #expect(turn.recoverFinal(through:100000,at:later) == nil)
    }
    @Test func explicitlyDictatedConversationIsContent() {
        #expect(SpeechPhrase.unfinished("Please dictate"))
        let words="Dictate are we meeting for lunch"
        #expect(VoiceIntent.check(words) == .task(words))
        #expect(VoiceIntent.check("She said dictate are we meeting for lunch") == .ignore)
        #expect(VoiceIntent.check(words,requireName:true) == .ignore)
    }
}

@MainActor struct VoiceContinuityTests {
    @Test func namedMicrophonesCannotFallBackEvenAtInitialLiveStart() throws {
        try VoiceRecorder.requireRoute(preferred:"",actual:"built-in",reconnecting:false)
        for reconnecting in [false,true] {
            try VoiceRecorder.requireRoute(preferred:"headset",actual:"headset",reconnecting:reconnecting)
            for actual in ["built-in", "", nil] {
                #expect(throws:VoiceRecorder.DeviceError.unavailable) {
                    try VoiceRecorder.requireRoute(preferred:"headset",actual:actual,reconnecting:reconnecting)
                }
            }
        }
        #expect(throws:VoiceRecorder.DeviceError.unavailable) {
            try VoiceRecorder.requireRoute(preferred:"",actual:"",reconnecting:true)
        }
    }

    /// PCM level fixtures only. The sink records exactly what the decoder
    /// would have received by the time a pause was requested.
    @MainActor private final class PacketFixture {
        let voice=VoiceSession()
        var sent=Data()
        var pauses=[Int]()
        var starts=0
        var words=[String]()
        init() {
            voice.onLocalSpeech={ [weak self] in self?.starts+=1 }
            voice.onWords={ [weak self] _,text in self?.words.append(text) }
        }
        func feed(_ data:Data,rate:UInt32=16000,packets:[Int]=[4000]) {
            var index=0,position=data.startIndex
            while position<data.endIndex {
                let end=min(data.endIndex,position+packets[index%packets.count]*2)
                voice.consumeSpeech(data[position..<end],rate:rate,submit:{ chunk in
                    let first=self.sent.count/2
                    self.sent.append(chunk)
                    return first..<(self.sent.count/2)
                },finalize:{self.pauses.append(self.sent.count/2)})
                index+=1
                position=end
            }
        }
    }
    private func level(_ samples:Int,_ value:Int16=655) -> Data {
        Array(repeating:value.littleEndian,count:samples).withUnsafeBytes {Data($0)}
    }
    private func bind(_ voice:VoiceSession,to session:ComposerSession,store:SettingsStore) {
        _=store.set("spokenStatus","0")
        session.canRecord={true}
        session.mode = .recording
        session.bindLiveVoice(voice,store:store)
        voice.onWords={ [weak session,weak voice] turn,text in
            session?.acceptLocalFinal(text,turn:turn,store:store,accepted:voice?.acceptedDirective)
        }
        voice.personalSpeech={_ in false}
        voice.onBarge={}
    }
    @Test(arguments:["miss","retry","unbind"])
    func completionDoesNotHideTheNextEmptyFinal(followUp:String) async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let session=ComposerSession(respond:{_,_,emit in
                emit(world.frames==1 ? "move 340,550\n" : "finish Moved",0)
                return nil
            })
            session.injectedWorld=world
            let voice=VoiceSession()
            bind(voice,to:session,store:store)
            defer {session.unbindLiveVoice()}
            voice.receiveCaption("Move the pointer to the middle of the screen",final:true)
            await session.waitForTask()
            try #require(world.performed.count==1 && session.mode == .recording)
            try #require(session.controlHint=="Moved")
            session.draft="Parked draft"
            voice.onEmptyResult()
            #expect(session.queuedSpeech.isEmpty && session.controlHint=="Moved")
            if followUp=="retry" {
                voice.receiveCaption("Undo the last change",final:true)
                #expect(session.queuedSpeech==["Undo the last change"])
            } else if followUp=="unbind" {session.unbindLiveVoice()}
            session.expireControlHint()
            let expected=["miss":"Didn’t catch that"]
            #expect(session.controlHint==expected[followUp])
            session.expireControlHint()
            #expect(session.controlHint==nil && world.performed.count==1)
        }
    }

    private func attachDecoder(to voice:VoiceSession) -> VoiceCaption {
        let caption=VoiceCaption(engine:.parakeet,injected:LocalCaptionStream(decode:{_ in ""}))
        // PacketFixture drives the gate directly, with no live input to poll.
        voice.attachDecoder(caption)
        return caption
    }

    // Use the real decoder callbacks and numeric pause boundaries. Deliver
    // all three cuts in one actor turn so the first check cannot finish early.
    @Test func emptyMiddleWaitsForEarlierFinalBeforeAcceptingTheSuffix() async throws {
        try await AgentLoopTests().usingStore {store in
            let fixture=PacketFixture(),voice=fixture.voice
            let session=ComposerSession()
            session.draft="Parked draft"
            bind(voice,to:session,store:store)
            defer {session.unbindLiveVoice()}
            let caption=attachDecoder(to:voice)
            for _ in 1...3 {fixture.feed(level(8000)+level(4720,0))}
            try #require(fixture.pauses.count==3)
            session.conversationNow={ [now=ContinuousClock.now] in now }
            caption.update("Draft the",true,nil,fixture.pauses[0])
            caption.empty(fixture.pauses[1])
            caption.update("Friday",true,nil,fixture.pauses[2])
            await voice.waitForCaptions()
            #expect(session.queuedSpeech.isEmpty && session.liveText.isEmpty)
            #expect(session.controlHint=="Missed part. Repeat the request.")
            voice.receiveCaption("Draft the invitation for Friday",final:true)
            #expect(session.queuedSpeech==["Draft the invitation for Friday"])
        }
    }

    @Test func expiredFirstPreviewCannotInterruptButItsFinalStillCan() async {
        let voice=VoiceSession()
        defer {voice.stop()}
        var events=[String]()
        voice.onBarge={events.append("interrupt")}
        voice.onPreview={events.append("preview")}
        voice.holdChanged={events.append($0 ? "held":"released")}
        voice.onWords={_,text in events.append(text)}
        voice.personalSpeech={ [weak voice] _ in
            await voice?.recoverPreview(at:.now.advanced(by:.seconds(3)))
            return false
        }
        voice.enqueueCaption("Cloudy, stop",final:false,audio:nil)
        await voice.waitForCaptions()
        #expect(events.isEmpty && !voice.hasNewerPreview(than:0))
        voice.receiveCaption("Cloudy, stop",final:true)
        #expect(events==["interrupt","Cloudy, stop"])
    }

    @Test(arguments:["continue","expired","empty","rejected","failed","overlap"])
    func heldFragmentOnlySurvivesAnUnbrokenContinuation(_ scenario:String) async throws {
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        for key in ["spokenStatus","effectSound","localFast"] {_=store.set(key,"0")}
        let session=ComposerSession()
        defer {session.stop()}
        session.canRecord={true}
        session.injectedWorld=SimulatedDesktop()
        var clock=ContinuousClock.now
        session.conversationNow={clock}
        var releases=0
        session.heldInput = .init(begin:{_ in},freeze:{_ in},finish:{_ in
            releases+=1
            var result=ComposerSession.HeldUtterance()
            if releases==1 {result.append("Draft the")}
            else if releases==2 && scenario=="empty" {return result}
            else if releases==2 && scenario=="rejected" {result.reject("Missed part")}
            else if releases==2 && (scenario=="failed" || scenario=="overlap") {throw CancellationError()}
            else {result.append("rest of the")}
            return result
        })
        func release() throws {
            let token=session.beginHeldSpeech(store)
            try #require(token != nil)
            session.endHeldSpeech(store)
        }
        try release()
        if scenario=="overlap" {
            // The next key is already up before the first fragment arrives.
            try release()
            let child=try #require(session.followUpMic)
            await session.waitForTask()
            await child.waitForTask()
            #expect(session.followUpMic==nil)
        } else {
            await session.waitForTask()
            try #require(session.liveText=="Draft the …")
            if scenario=="continue" || scenario=="expired" {
                let seconds=scenario=="continue" ? 180 : 181
                clock=clock.advanced(by:.seconds(seconds))
            } else {
                try release()
                await session.waitForTask()
            }
        }
        try release()
        await session.waitForTask()
        let expected=scenario=="continue" ? "Draft the rest of the …" : "rest of the …"
        #expect(session.liveText==expected)
        #expect(session.acceptingHold && session.queuedSpeech.isEmpty)
    }

    @Test func keyReleaseDrainsFinalAddedByDeliveryBeforeFinishing() async throws {
        let fixture=PacketFixture(),voice=fixture.voice
        let caption=attachDecoder(to:voice)
        defer {voice.stop()}
        var delivered=[Int]()
        voice.personalSpeech={_ in false}
        for _ in 1...3 {fixture.feed(level(8000)+level(4720,0))}
        let cuts=fixture.pauses
        try #require(cuts.count==3)
        voice.onWords={ [weak caption] id,_ in
            delivered.append(id)
            if id<3 {caption?.update("Open Calendar",true,nil,cuts[id])}
        }
        caption.update("Open Notes",true,nil,cuts[0])
        await voice.waitForCaptions()
        #expect(delivered==[1,2,3])
    }

    @Test func emptyFinalsRespectNewerPreviewAndInputReplacement() async throws {
        let fixture=PacketFixture(),voice=fixture.voice
        let caption=attachDecoder(to:voice)
        defer {voice.stop()}
        var events=[String](),holds=[Bool]()
        voice.personalSpeech={_ in false}
        voice.onWords={_,text in events.append(text)}
        voice.onEmptyResult={events.append("miss")}
        voice.holdChanged={holds.append($0)}
        for _ in 1...5 {fixture.feed(level(8000)+level(4720,0))}
        try #require(fixture.pauses.count==5)
        let cuts=fixture.pauses
        caption.update("Open Notes",true,nil,cuts[0])
        caption.empty(cuts[1])
        caption.empty(cuts[2])
        caption.update("Actually",false,nil,cuts[4])
        await voice.waitForCaptions()
        #expect(events==["Open Notes","miss","miss"] && holds==[true])
        // With no pending final, an empty callback remains synchronous.
        caption.empty(cuts[3])
        #expect(events.count==4 && holds==[true])
        caption.empty(cuts[4])
        #expect(events.count==5 && holds==[true,false])

        // A stop or input switch from inside a final invalidates the rest
        // of that decoder's pending results, including a trailing miss.
        for _ in 1...2 {fixture.feed(level(8000)+level(4720,0))}
        try #require(fixture.pauses.count==7)
        voice.onWords={ [weak voice] _,text in events.append(text);voice?.suspendInput() }
        caption.update("Switch",true,nil,fixture.pauses[5])
        caption.empty(fixture.pauses[6])
        await voice.waitForCaptions()
        #expect(events==["Open Notes","miss","miss","miss","miss","Switch"])
    }

    @Test(arguments:[20,40,60])
    func splitOnsetKeepsShortInterruptionsAfterThreeCommands(gapMS:Int) async throws {
        // A 40 ms attack and an 80 ms vowel meet the voiced minimum
        // together. The quiet consonant between them contributes no time.
        let voice=VoiceSession()
        defer {voice.stop()}
        let pause=level(LiveSpeechGate.pauseSamples,0)
        let request=level(6400)+pause
        let stop=level(640)+level(gapMS*16,0)+level(1280)+pause
        let stream=LocalCaptionStream(decode:{ pcm in
            guard let pcm else {return ""}
            if pcm==request {return "Open Notes"}
            if pcm==stop {return "Stop"}
            Issue.record("The decoder received a clipped or overlapping turn")
            return ""
        })
        let decoder=VoiceCaption(engine:.parakeet,injected:stream)
        voice.attachDecoder(decoder)
        try await stream.drain()
        voice.personalSpeech={_ in false}
        var starts=[Int](),events=[String]()
        voice.reception={words,_ in
            let directive=VoiceIntent.check(words)
            return .init(accept:directive != .ignore,hold:false,directive:directive)
        }
        voice.onLocalSpeech={ [weak voice] in starts.append(voice?.activity.latestStart ?? -1) }
        voice.onBarge={events.append("interrupt")}
        voice.onWords={ [weak voice] id,words in
            if words=="Stop" {#expect(voice?.acceptedDirective == .cancel)}
            events.append("\(id) \(words)")
        }
        // All six turns arrive before the decoder can publish a single result.
        var input=Data(),expected=[Int]()
        for turn in [request,request,request,stop,stop,request] {
            expected.append(input.count/2)
            input.append(turn)
        }
        voice.consumeSpeech(input,rate:16000,submit:{decoder.feed($0,rate:16000)},
                            finalize:{decoder.finalizePause(signalEnd:voice.activity.signalEnd)})
        try await stream.drain()
        await voice.waitForCaptions()
        #expect(starts==expected)
        #expect(events==["interrupt","1 Open Notes","interrupt","2 Open Notes","interrupt","3 Open Notes",
                         "interrupt","4 Stop","interrupt","5 Stop","interrupt","6 Open Notes"])
    }

    @Test func splitOnsetRetainsOnlyVoicedSamplesAcrossPacketBoundaries() {
        for factor in [1,3] {
            for packets in [[157,1,713,53],[32_000]] {
                let fixture=PacketFixture()
                let prefix=level(480*factor)+level(800*factor,0)
                let pause=level(LiveSpeechGate.pauseSamples*factor,0)
                let short=prefix+level(1280*factor)+pause // 110 ms voiced
                let whole=prefix+level(1440*factor)+pause // 120 ms voiced
                let data=short+whole+whole
                fixture.feed(data,rate:UInt32(16000*factor),packets:packets)
                let start=short.count/(2*factor), length=whole.count/(2*factor)
                #expect(fixture.starts==3)
                #expect(fixture.pauses==[start+length,start+2*length])
                #expect(fixture.voice.activity.latestStart==start+length)
                #expect(fixture.voice.activity.idle)
            }
        }
    }

    @Test func splitOnsetCannotReuseSamplesClaimedByALateFinal() {
        let fixture=PacketFixture()
        // Apple finalizes the first 40 ms while a new onset is still
        // unconfirmed. The new 80 ms cannot borrow those committed samples.
        fixture.feed(level(640)+level(640,0)+level(480))
        fixture.voice.receiveCaption("Open Notes",final:true,endingAt:640)
        fixture.feed(level(800)+level(LiveSpeechGate.pauseSamples,0))
        #expect(fixture.words==["Open Notes"])
        #expect(fixture.starts==1 && fixture.pauses.isEmpty)
        #expect(fixture.voice.activity.latestStart==1280)
    }

    @Test func splitOnsetCannotPoolTicksOrCrossARetiredTurn() {
        let attack=level(640),gap=level(640,0),pause=level(LiveSpeechGate.pauseSamples,0)
        let ticks=PacketFixture()
        for _ in 0..<10 {ticks.feed(attack+gap)}
        ticks.feed(pause)
        #expect(ticks.starts==0 && ticks.pauses.isEmpty)
        for boundary in ["expired","stop","switch"] {
            let fixture=PacketFixture()
            fixture.feed(attack+gap)
            if boundary=="expired" {fixture.feed(level(480,0))}
            if boundary=="stop" {fixture.voice.retirePendingSpeech()}
            if boundary=="switch" {fixture.voice.suspendInput();fixture.sent.removeAll()}
            let next=fixture.sent.count/2
            fixture.feed(level(1280)+pause)
            #expect(fixture.starts==1 && fixture.pauses.isEmpty)
            #expect(fixture.voice.activity.latestStart==next)
        }
    }

    @Test func packetNoiseCannotAccumulateAnOnsetOrSuppressValidWords() async {
        let isolated=level(320)+level(7680,0)
        var sparse=Data()
        for _ in 0..<6 {sparse+=level(320)+level(3200,0)}
        sparse+=level(4800,0)
        // 98/32768 is above the sustaining cutoff but below the initial
        // cutoff. One loud frame must not lower the threshold for the rest.
        let faint=level(160)+level(3200,98)+level(4800,0)
        for input in [isolated,sparse,faint] {
            for packets in [[320],[3200],[37,183,1600,11,409]] {
                let fixture=PacketFixture()
                fixture.feed(input,packets:packets)
                #expect(fixture.sent==input)
                #expect(fixture.starts==0 && fixture.pauses.isEmpty)
                #expect(fixture.voice.activity.idle)
                fixture.voice.receiveCaption("Stop",final:false)
                #expect(fixture.words.isEmpty)
                fixture.voice.receiveCaption("Stop",final:true,endingAt:input.count/2)
                #expect(fixture.words==["Stop"])
                await Task.yield()
            }
        }
    }
    @Test func packetFractionalRateSubmitsTheEntireTailOnTheDecoderClock() {
        let input=level(8820)+level(15457,0)
        var reference=VoiceResampler()
        let expected=reference.convert(input,rate:44100).withUnsafeBytes {Data($0)}
        for packets in [[441],[1,273,11025,43]] {
            let fixture=PacketFixture()
            fixture.feed(input,rate:44100,packets:packets)
            #expect(fixture.sent==expected)
            #expect(fixture.pauses==[7920])
            #expect(fixture.voice.activity.submitted==expected.count/2)
            #expect(fixture.voice.activity.ownsLatest(endingAt:expected.count/2))
        }
    }
    @Test func packetReplacementClearsCandidateAndBufferedPrefix() {
        let fixture=PacketFixture()
        fixture.feed(level(959))
        #expect(fixture.starts==0)
        fixture.voice.suspendInput()
        fixture.sent.removeAll()
        fixture.feed(level(1))
        #expect(fixture.starts==0 && fixture.voice.activity.submitted==1)
        fixture.feed(level(959))
        #expect(fixture.starts==1 && fixture.voice.activity.latestStart==0)
        fixture.feed(level(960)+level(4719,0))
        #expect(fixture.pauses.isEmpty)
        fixture.feed(level(1,0))
        #expect(fixture.pauses==[6640])
    }
    @Test func packetLongSpeechSurvivesOneSecondBreathInABacklog() {
        let fixture=PacketFixture()
        let data=level(40000)+level(16000,0)+level(3200)+level(20000,0)
        fixture.feed(data,packets:[data.count/2])
        #expect(fixture.sent == data)
        #expect(fixture.starts == 1)
        #expect(fixture.pauses == [79200])
    }
    @Test func packetRoomNoiseAfterLoudSpeechDoesNotJoinRepeatedRequests() async {
        // A steady room can sit above the original gate for the entire
        // pause. Include short ticks in the room and a real one-second breath.
        let voice=level(48000,6000)
        let room=level(1440,100)+level(160,210)
        var breath=Data()
        for _ in 0..<10 {breath+=room}
        let request=voice+breath+level(8000,5000)
        let gap=breath+breath+breath
        let data=request+gap+request+gap
        for packets in [[160],[157,1,713,53],[4000]] {
            let fixture=PacketFixture()
            fixture.feed(data,packets:packets)
            #expect(fixture.sent==data)
            #expect(fixture.starts==2)
            #expect(fixture.pauses==[92000,212000])
            #expect(fixture.voice.activity.idle)
            // Each packetization still delivers its entire backlog in one actor turn.
            await Task.yield()
        }
    }
    @Test func fluctuatingNearSilenceRearmsRepeatedSoftCommands() {
        var levels=SpeechLevels(),gate=LiveSpeechGate(),cursor=0
        var edges=[LiveSpeechGate.Edge]()
        func tick(_ rms:Double) {
            let count=gate.windowSamples
            let reading=levels.observe(rms,samples:count,activity:gate)
            if let edge=gate.hear(reading.signal,samples:cursor..<(cursor+count)) {
                edges.append(edge)
            }
            cursor+=count
        }
        // Learn a steady room, then alternate two sub-floor readings.
        // Their ratio defeats the normal stable-room test even though
        // both are below a quarter of the previous background.
        for _ in 0..<20 {tick(0.003)}
        for _ in 0..<30 {tick(0.0001);tick(0.0006)}
        #expect(edges.isEmpty)
        for turn in 1...4 {
            for _ in 0..<20 {tick(0.0035)}
            let end=cursor
            for _ in 0..<15 {tick(0.0001);tick(0.0006)}
            #expect(edges == [.began(turn),.quiet(turn,finalize:true)])
            #expect(cursor-end==LiveSpeechGate.pauseSamples && gate.idle)
            edges.removeAll()
        }
    }

    @Test func packetShortCommandRearmsAfterRaisedNoiseAndThenQuietSpeech() {
        let fixture=PacketFixture()
        // The fast cut ends on a 5 ms half-window. Align the next onset
        // with the detector's new 10 ms boundary.
        fixture.feed(level(8000,6000)+level(32080,130))
        #expect(fixture.starts==1 && fixture.pauses==[12720])
        fixture.feed(level(16000,0)+level(4800,128)+level(6400,0))
        #expect(fixture.starts==2)
        #expect(fixture.pauses==[12720,65600])
        #expect(fixture.voice.activity.idle)
    }
    @Test func packetDelayedFinalKeepsItsAcousticTurnAndTheNewPreview() async {
        let fixture=PacketFixture(),voice=fixture.voice
        voice.personalSpeech={_ in false}
        var holds=[Bool](),turns=[Int](),visible=""
        voice.holdChanged={holds.append($0)}
        voice.onWords={turn,_ in turns.append(turn)}
        voice.onDisplay={_,text,_ in visible=text}
        // Some cuts have no words. The first final is from onset four,
        // ending before the quiet padding, while seven is already speaking.
        for _ in 1...6 {fixture.feed(level(3200)+level(4720,0))}
        fixture.feed(level(3200))
        voice.enqueueCaption("Open",final:false,audio:nil,endingAt:voice.activity.submitted)
        await voice.waitForCaptions()
        voice.enqueueCaption("Scroll down",final:true,audio:nil,endingAt:3*7920+3200)
        await voice.waitForCaptions()
        #expect(voice.activity.confirmed && visible=="Open")
        #expect(holds==[true])
        fixture.feed(level(4720,0)+level(3200))
        voice.enqueueCaption("Open Notes",final:false,audio:nil,endingAt:voice.activity.submitted)
        voice.enqueueCaption("Scroll down",final:true,audio:nil,endingAt:5*7920)
        await voice.waitForCaptions()
        #expect(voice.activity.confirmed && visible=="Open Notes")
        #expect(holds==[true])
        fixture.feed(level(4720,0))
        voice.enqueueCaption("Open Notes",final:true,audio:nil,endingAt:8*7920)
        await voice.waitForCaptions()
        #expect(turns==[4,5,8])
        #expect(holds==[true,false] && visible.isEmpty)
        voice.stop()
    }
    @Test func packetBreathAndPauseBoundariesSurviveResamplingAndBacklog() async {
        // 100 ms speech, 180 ms breath, 60 ms speech and 295 ms quiet.
        // The next request begins inside the same input packet as the pause.
        let expected=level(1600)+level(2880,0)+level(960)+level(4720,0)+level(1920)+level(4720,0)
        for factor in [1,3] {
            let first=level(1600*factor)+level(2880*factor,0)+level(960*factor)
            let input=first+level(4720*factor,0)+level(1920*factor)+level(4720*factor,0)
            for packets in [[4000*factor],[157,1,713,53],[input.count/2]] {
                let fixture=PacketFixture()
                fixture.feed(input,rate:UInt32(16000*factor),packets:packets)
                #expect(fixture.sent==expected)
                #expect(fixture.starts==2)
                #expect(fixture.pauses==[10160,16800])
                #expect(fixture.voice.activity.idle)
                await Task.yield()
            }
        }
    }
    @Test func packetFinalInsideAnUnfinishedWindowPreservesLaterSamples() {
        let fixture=PacketFixture()
        fixture.feed(level(1920)+level(4720,0)+level(2040))
        let voice=fixture.voice
        #expect(fixture.pauses==[6640])
        #expect(voice.activity.submitted==8680)
        voice.receiveCaption("Open Notes",final:true,endingAt:6640)
        #expect(voice.activity.confirmed)
        // The last complete window ends at 8560. The final consumes the
        // first 40 of the 120 remaining samples, leaving 80 for next time.
        voice.receiveCaption("Scroll down",final:true,endingAt:8600)
        #expect(voice.activity.idle)
        #expect(fixture.words==["Open Notes","Scroll down"])
        fixture.feed(level(880))
        #expect(voice.activity.confirmed && voice.activity.latestStart==8600)
        fixture.feed(level(4720,0))
        #expect(fixture.starts==3 && fixture.pauses==[6640])
    }
    @Test func packetNoiseAllowsStalePartialRecoveryButSpeechKeepsTheHold() {
        let fixture=PacketFixture(),voice=fixture.voice
        var holds=[Bool]()
        voice.holdChanged={holds.append($0)}
        voice.receiveCaption("Close",final:false)
        for _ in 0..<12 {fixture.feed(level(320)+level(3200,0))}
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false])
        voice.receiveCaption("Close",final:false)
        fixture.feed(level(1920)+level(4640,0))
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false,true] && fixture.pauses.isEmpty)
        fixture.feed(level(80,0))
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false,true,false])
        #expect(fixture.pauses==[48880] && fixture.words.isEmpty)
    }
    @Test func aFinalDuringContinuousSoundCannotSwallowTheNextTurn() {
        var gate=LiveSpeechGate()
        #expect(gate.hear(true,samples:0..<2400) == .began(1))
        let first=gate.final(endingAt:2400)
        #expect(first == 1)
        #expect(gate.idle)
        #expect(gate.hear(true,samples:2400..<4000) == .began(2))
        let duplicate=gate.final(endingAt:2400)
        #expect(duplicate == nil)
        #expect(gate.hear(false,samples:4000..<6880) == nil)
        #expect(gate.hear(true,samples:6880..<7840) == nil)
        #expect(gate.hear(false,samples:7840..<12640) == .quiet(2,finalize:true))
        let alreadyQuiet=gate.final(endingAt:7840)
        #expect(alreadyQuiet == nil)
        #expect(gate.hear(true,samples:12640..<13120) == nil)
        #expect(gate.hear(false,samples:13120..<18720) == nil)
        #expect(gate.idle)
    }
    @Test func pausedFinalCannotConsumeResumedSpeech() {
        let range=CMTimeRange(start:.zero,duration:CMTime(value:450,timescale:1000))
        let end=CaptionAudio.sampleRange(range)?.upperBound
        #expect(end == 7200)
        #expect(CaptionAudio.sampleRange(.invalid) == nil)
        for delayed in [false,true] {
            var gate=LiveSpeechGate()
            #expect(gate.hear(true,samples:0..<2400) == .began(1))
            #expect(gate.hear(false,samples:2400..<7200) == .quiet(1,finalize:true))
            if !delayed { #expect(gate.final(endingAt:end) == nil) }
            #expect(gate.hear(true,samples:7200..<7520) == nil)
            #expect(!gate.ownsLatest(endingAt:end))
            #expect(gate.hear(true,samples:7520..<9600) == .began(2))
            if delayed { #expect(gate.final(endingAt:end) == nil) }
            #expect(!gate.ownsLatest(endingAt:end))
            #expect(gate.final(endingAt:nil) == nil)
            #expect(gate.final(endingAt:9601) == nil)
            #expect(gate.hear(false,samples:9600..<14400) == .quiet(2,finalize:true))
            #expect(gate.hear(false,samples:14400..<19200) == nil)
        }
    }
    @Test func clickWaitsForItsTargetAndStopDiscardsThePrefix() async {
        #expect(SpeechPhrase.unfinished("Cloudy click"))
        #expect(SpeechPhrase.unfinished("Actually, click on"))
        #expect(!SpeechPhrase.unfinished("Type click on"))
        #expect(!SpeechPhrase.unfinished("Click on Save"))
        await AgentLoopTests().usingStore {store in
            let session=ComposerSession(respond:{_,_,_ in
                Issue.record("A queued voice fixture must not start work")
                return nil
            })
            session.canRecord={true}
            // Keep the queue parked so the test observes exactly what would run.
            session.draft="Parked draft"
            let voice=VoiceSession()
            session.connectVoicePolicy(voice,store:store)
            voice.onWords={ [weak voice] turn,words in
                session.acceptLocalFinal(words,turn:turn,store:store,accepted:voice?.acceptedDirective)
            }
            voice.receiveCaption("Cloudy, click.",final:true)
            #expect(session.queuedSpeech.isEmpty && !session.liveText.isEmpty)
            voice.receiveCaption("Stop",final:true)
            #expect(session.liveText.isEmpty && session.queuedSpeech.isEmpty)
            session.draft="Parked draft"
            voice.receiveCaption("the blue button",final:true)
            #expect(session.queuedSpeech.isEmpty)
            voice.receiveCaption("Cloudy, click.",final:true)
            voice.receiveCaption("the red button",final:false)
            #expect(session.queuedSpeech.isEmpty)
            voice.receiveCaption("the blue button",final:true)
            #expect(session.queuedSpeech == ["Cloudy, click the blue button"])
            voice.receiveCaption("Click Save",final:true)
            #expect(session.queuedSpeech == ["Cloudy, click the blue button","Click Save"])
            voice.receiveCaption("Cloudy click on",final:true)
            #expect(session.queuedSpeech.count == 2)
            voice.receiveCaption("the first link",final:true)
            #expect(session.queuedSpeech == ["Cloudy, click the blue button","Click Save","Cloudy click on the first link"])
        }
    }
    @Test func preferEchoButAllowLocalSilentBuiltInToStartImmediately() {
        typealias Mode=VoiceRecorder.StartMode
        for clip in [true,false] {
            for hosted in [true,false] {
                for spoken in [true,false] {
                    let fast=ComposerSession.permitsDirectStart(clip:clip,hosted:hosted,spokenReplies:spoken)
                    #expect(fast == (!clip && !hosted && !spoken))
                    #expect(Mode.choose(live:true,prepared:true,builtIn:true,allowDirect:fast) == .reuse)
                    #expect(Mode.choose(live:true,prepared:false,builtIn:false,allowDirect:fast) == .echo)
                    #expect(Mode.choose(live:true,prepared:false,builtIn:true,allowDirect:fast) == (fast ? .direct : .echo))
                }
            }
        }
        #expect(Mode.choose(live:false,prepared:true,builtIn:true,allowDirect:false) == .direct)
    }

    @Test func builtInEchoSurvivesLongIdleUntilSleepOrRouteChange() {
        let slot=StoppedInputSlot<Int>(lifetime:VoiceRecorder.standbyTime)
        let key=VoiceRouteKey(input:8,uid:"fixture",systemInput:8,output:2)
        let newOutput=VoiceRouteKey(input:8,uid:"fixture",systemInput:8,output:4)
        let later=ContinuousClock.now.advanced(by:.seconds(2*60*60))
        #expect(slot.needsPreparation(for:key))
        #expect(slot.offerPrepared(1,for:key))
        slot.expire(at:later)
        #expect(!slot.needsPreparation(for:key,at:later))
        #expect(slot.take(key,at:later)==1)
        slot.put(2,for:key,untilSleep:true)
        #expect(!slot.offerPrepared(3,for:key))
        #expect(slot.take(key,at:later)==2)
        slot.put(4,for:key,untilSleep:true)
        #expect(slot.needsPreparation(for:newOutput))
        #expect(slot.offerPrepared(5,for:newOutput))
        #expect(slot.take(nil)==nil)
        #expect(slot.take(newOutput)==nil)
    }

    @Test func directInputDeliversFreshMonoFramesWithoutLeakingPastStop() throws {
        let mic=VoiceSample(rate:16000)
        let frame=Array(repeating:Float(0.25),count:320)
        func push() {frame.withUnsafeBufferPointer {mic.appendMono($0.baseAddress!,frames:$0.count)}}
        push()
        #expect(mic.beginListening()==20)
        #expect(mic.nextBlock()==nil)
        push()
        let packet=try #require(mic.nextBlock())
        #expect(packet.0.count==640)
        #expect(packet.1==16000)
        #expect(VoiceSession.rms(packet.0)>0.24)
        mic.finishInput(discard:true)
        push()
        #expect(mic.nextBlock()==nil)
        #expect(mic.level==0)
    }

    @Test func sleepDuringEchoPreparationCannotPublishAStaleEngine() async throws {
        let lane=AudioHardwareLane(),slot=StoppedInputSlot<Int>()
        let key=VoiceRouteKey(input:8,uid:"fixture",systemInput:8,output:2)
        let (events,signal)=AsyncStream<Void>.makeStream()
        let gate=DispatchSemaphore(value:0)
        let job=lane.run {
            signal.finish()
            _=gate.wait(timeout:.now()+4)
            return slot.offerPrepared(1,for:key)
        }
        for await _ in events {}
        job.cancel()
        _=slot.take(nil)
        gate.signal()
        let accepted=try await job.value
        #expect(!accepted)
        #expect(slot.offerPrepared(2,for:key))
        #expect(slot.take(key)==2)
    }

    @Test func startAndStopUseDifferentShortCues() {
        let start=LocalMedia.chime(starting:true)
        let stop=LocalMedia.chime(starting:false)
        #expect(start != stop)
        #expect(start.count==44+2*3840)
        #expect(stop.count==start.count)
    }

    @Test func externalPreparedInputSurvivesATypicalBreakAndExpiresWithoutMovingTheDeadline() {
        let slot=StoppedInputSlot<Int>(lifetime:VoiceRecorder.standbyTime)
        let now=ContinuousClock.now
        let key=VoiceRouteKey(input:8,uid:"fixture",systemInput:8,output:2)
        slot.put(1,for:key,at:now)
        slot.expire(at:now.advanced(by:.seconds(90)))
        #expect(slot.contains(key,at:now.advanced(by:.seconds(600))))
        #expect(slot.take(key,at:now.advanced(by:.seconds(900)))==nil)
        slot.put(2,for:key,at:now)
        #expect(slot.take(key,at:now.advanced(by:.seconds(180)))==2)
        #expect(!slot.contains(key))
    }
    @Test func stoppedInputIsSingleUseAndBoundToBothSidesOfTheAudioRoute() {
        let slot=StoppedInputSlot<Int>()
        let now=ContinuousClock.now
        let key=VoiceRouteKey(input:8,uid:"fixture",systemInput:8,output:2)
        let different=[
            VoiceRouteKey(input:9,uid:"fixture",systemInput:8,output:2),
            VoiceRouteKey(input:8,uid:"other",systemInput:8,output:2),
            VoiceRouteKey(input:8,uid:"fixture",systemInput:9,output:2),
            VoiceRouteKey(input:8,uid:"fixture",systemInput:8,output:3)
        ]
        for other in different {
            slot.put(1,for:key,at:now)
            #expect(slot.take(other,at:now)==nil)
            #expect(slot.take(key,at:now)==nil)
        }
        slot.put(2,for:key,at:now)
        #expect(slot.take(key,at:now.advanced(by:.seconds(90)))==nil)
        slot.put(3,for:key,at:now.advanced(by:.seconds(12)))
        slot.expire(at:now.advanced(by:.seconds(90)))
        #expect(slot.take(key,at:now.advanced(by:.seconds(91)))==3)
        #expect(slot.take(key,at:now.advanced(by:.seconds(92)))==nil)
        slot.put(4,for:key,at:now)
        #expect(slot.take(nil,at:now)==nil)
        #expect(slot.take(key,at:now)==nil)
    }
    @Test func switchingAudioDevicesCannotRaceShutdownOrOpenACancelledInput() async throws {
        let lane=AudioHardwareLane()
        let sequence=OSAllocatedUnfairLock(initialState:[Int]())
        let gate=DispatchSemaphore(value:0)
        let stopped=lane.run {
            sequence.withLock {$0.append(1)}
            guard gate.wait(timeout:.now()+3) == .success else {throw CancellationError()}
            sequence.withLock {$0.append(2)}
        }
        let obsolete=lane.run {sequence.withLock {$0.append(3)}}
        obsolete.cancel()
        let selected=lane.run {sequence.withLock {$0.append(4)}}
        gate.signal()
        try await stopped.value
        try await selected.value
        do {try await obsolete.value;Issue.record("Obsolete input opened after a device change")}
        catch is CancellationError {}
        #expect(sequence.withLock{$0} == [1,2,4])
    }
    @Test func avoidStartupSilenceWithoutTrimmingSpeech() {
        #expect(!VoiceSession.hasSignal(Data(count:4800)))
        #expect(VoiceSession.hasSignal(Data(repeating:4,count:4800)))
        #expect(!VoiceSession.hasSignal(Data()))
    }
    @Test func rtcUsesServerSpeechDetection() throws {
        let config = CredentialVault.callConfiguration()
        #expect(JSONSerialization.isValidJSONObject(config))
        #expect(config["type"] as? String == "transcription")
        let audio = try #require(config["audio"] as? [String:Any])
        let input = try #require(audio["input"] as? [String:Any])
        let vad = try #require(input["turn_detection"] as? [String:Any])
        #expect(vad["type"] as? String == "server_vad")
        #expect((vad["silence_duration_ms"] as? Int ?? 999) < 500)
        #expect(SettingsRegistry.rows["spokenStatus"]?.initial == "0")
    }
    @Test func onlyLocalFinalsDispatchOnceAndStopDisconnects() {
        let voice = VoiceSession()
        var turns:[Int] = [],tasks:[String] = []
        voice.onWords = { n,words in turns.append(n);tasks.append(words) }
        voice.receiveCaption("Open",final:false)
        voice.receiveCaption("Open Notes",final:false)
        #expect(tasks.isEmpty)
        voice.receiveCaption("Open Notes",final:true)
        voice.receiveCaption("Stop",final:true)
        voice.receiveCaption("Play chess",final:true)
        voice.stop()
        voice.receiveCaption("stale callback",final:true)
        #expect(turns == [1,2,3])
        #expect(tasks == ["Open Notes","Stop","Play chess"])
    }
    @Test func recognitionTimingOrderAndReconnect() {
        var order = RecognitionOrder()
        for event:RealtimePeer.Event in [.start("a"),.partial("a","open "),.partial("a","camera")] {
            #expect(order.consume(event).isEmpty)
        }
        #expect(order.hearing && order.draft == "open camera")
        for event:RealtimePeer.Event in [.end("a"),.start("b"),.end("b"),.final("b","second")] {
            #expect(order.consume(event).isEmpty)
        }
        #expect(!order.hearing && order.pending == 2)
        #expect(order.activeTurn(excluding:[]) == nil)
        #expect(order.activeTurn(excluding:[1]) == 2)
        let turns = order.consume(.final("a","first"))
        #expect(turns.map(\.0) == [1,2])
        #expect(turns.map(\.1) == ["first","second"])
        #expect(order.consume(.final("b","duplicate")).isEmpty)
        _ = order.consume(.start("lost"))
        let interrupted = order.clearInterrupted(); #expect(interrupted)
        #expect(order.consume(.final("lost","stale")).isEmpty)
        #expect(order.pending == 0 && order.next == 4)
    }
    @Test func naturalBreathsKeepIncompletePhrasesAndNames() {
        #expect(SpeechPhrase.unfinished("Open Notes and…"))
        #expect(SpeechPhrase.unfinished("Can you open"))
        #expect(!SpeechPhrase.unfinished("Open webcam"))
        let words = SpeechPhrase.join("Open Notes and.", "and write a shopping list.")
        #expect(words == "Open Notes and write a shopping list.")
        #expect(!SpeechPhrase.unfinished(words))
        #expect(VoiceIntent.check("Sonu",conversational:true,fragment:true) == .task("Sonu"))
        #expect(VoiceIntent.check("Stop",conversational:true,fragment:true) == .cancel)
        #expect(!SpeechPhrase.unfinished("Play chess and win"))
    }
    @Test func controlsIgnoreBackgroundAndAddressFilter() {
        #expect(VoiceIntent.check("Hey Cloudy, stop listening!") == .end)
        #expect(VoiceIntent.check("Cancel.",requireName:true) == .cancel)
        #expect(VoiceIntent.check("Stop everything") == .clear)
        #expect(VoiceIntent.check("Thanks for watching.") == .ignore)
        #expect(VoiceIntent.check("I saw a movie yesterday.") == .ignore)
        #expect(VoiceIntent.check("Open Notes",requireName:true) == .ignore)
        #expect(VoiceIntent.check("Cloudy, open Notes",requireName:true) == .task("Cloudy, open Notes"))
        #expect(VoiceIntent.check("Wait for thirty seconds.") == .task("Wait for thirty seconds."))
        #expect(VoiceIntent.check("Now close it.") == .task("Now close it."))
    }
    @Test func speechPausesDispatchAndCancellationWins() async throws {
        let suite = "cloudy.voice.barge."+UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let store = SettingsStore(defaults:defaults)
        let world = SimulatedDesktop()
        let loop = AgentLoop(world:world,store:store) { _,_,emit in emit("finish Done",1);return nil }
        loop.speechStarted()
        let call = Task { try await loop.run("Read the heading",spoken:true) }
        try await Task.sleep(for:.milliseconds(60))
        #expect(world.frames == 0)
        loop.stop()
        loop.speechEnded()
        do { _ = try await call.value;Issue.record("Ran after cancellation") } catch AgentFailure.cancelled { }
        #expect(world.frames == 0 && world.performed.isEmpty)
    }
    @Test func cancelOnePauseResumeTimeoutAndContinue() async throws {
        let key = "cloudy.queue."+UUID().uuidString
        let defaults = UserDefaults(suiteName:key)!
        defer {defaults.removePersistentDomain(forName:key)}
        let store = SettingsStore(defaults:defaults)
        _ = store.set("effectSound","0")
        var received:[Int] = []
        let session = ComposerSession(respond:{ _,input,emit in
            for i in 0..<16 where input.text.contains("Current user request \"Task \(i)\"") {
                received.append(i)
                if i == 3 {try await Task.sleep(for:.seconds(4))}
                if i == 14 {
                    #expect(input.text.contains("Task 13 → OK"))
                    #expect(!input.text.contains("Task 7 → OK"))
                }
            }
            emit("finish OK",1);return nil
        })
        session.canRecord = {true}
        session.injectedWorld = SimulatedDesktop()
        session.receiveSpokenTurn("Task 0",store:store)
        session.receiveSpokenTurn("Task 1",store:store)
        session.receiveSpokenTurn("stop",store:store)
        await session.waitForTask()
        #expect(received == [1])
        session.receiveSpokenTurn("Task 2",store:store)
        session.pauseControl()
        session.receiveSpokenTurn("Task 3",store:store)
        #expect(session.pausedRequest == "Task 2" && session.queuedSpeech == ["Task 3"])
        session.taskDuration = .milliseconds(350)
        session.receiveSpokenTurn("resume",store:store)
        for i in 4...14 {session.receiveSpokenTurn("Task \(i)",store:store)}
        await session.waitForTask()
        #expect(received == Array(1...14))
        #expect(session.queuedSpeech.isEmpty && !session.busy)
    }
    @Test func threeRequestsShareOneLocalCaptionStream() async {
        let suite = "cloudy.test.captions."+UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite)}
        let store = SettingsStore(defaults:defaults)
        _ = store.set("effectSound","0")
        let world = SimulatedDesktop()
        var launches:[InstantCommand] = []
        var goals:[String] = []
        let session = ComposerSession(respond:{_,input,emit in
            goals.append(String(input.text.split(separator:"\n")[0]))
            switch world.frames {
            case 1:emit("openApp Notes\n",0)
            case 2:emit("hold command\npress n\nrelease\n",0)
            case 3:emit("text Shopping list: rice, milk and fruit\n",0)
            case 4:emit("finish List created",0)
            case 5:emit("move 340,550\ndrag 340,390\n",0)
            case 6:emit("move 580,625\ndrag 500,465\n",0)
            default:emit("finish Match ended",0)
            }
            return nil
        })
        session.runInstant = { action in launches.append(action);return .init("Opened") }
        session.injectedWorld = world
        session.canRecord = {true}
        let captions = VoiceSession()
        captions.onWords = { n,words in session.acceptLocalFinal(words,turn:n,store:store) }
        captions.receiveCaption("Open",final:false)
        #expect(!session.busy && launches.isEmpty)
        captions.receiveCaption("Open webcam",final:true)
        captions.receiveCaption("Open Notes and",final:true)
        #expect(session.queuedSpeech.isEmpty)
        captions.receiveCaption("write a shopping list",final:true)
        captions.receiveCaption("Play chess and win",final:true)
        #expect(session.queuedSpeech == ["Open Notes and write a shopping list","Play chess and win"])
        await session.waitForTask()
        #expect(launches == [.open("Photo Booth")])
        #expect(goals.count == 7)
        #expect(goals.prefix(4).allSatisfy{$0.contains("Open Notes and write a shopping list")})
        #expect(goals.suffix(3).allSatisfy{$0.contains("Play chess and win")})
        #expect(world.performed.map(\.kind) == [.hotkey,.hold,.press,.release,.text,.move,.drag,.move,.drag])
        #expect(world.performed.first?.options["openApp"] == "Notes")
        #expect(world.performed.filter{$0.kind == .text}.map(\.text) == ["Shopping list: rice, milk and fruit"])
        #expect(session.queuedSpeech.isEmpty && !session.busy)
    }

    @Test @concurrent nonisolated func twoHoursOfMeterTicks() async {
        // Exactly 720 turns of ten seconds on the sample clock. No wall-clock wait.
        var commits = 0
        for i in 0..<720 {
            var detector = SpeechPause(pauseTicks:i.isMultiple(of:2) ? 10 : 12,warmup:2)
            for tick in 0..<200 {
                let voice = i.isMultiple(of:3) ? 0.041 : 0.31
                if detector.advance(level:(8...25).contains(tick) ? voice : 0.005) { commits += 1 }
            }
        }
        #expect(commits == 720)
    }

    @Test func microphoneStartupNeedsFramesEvenWhenStopWakesTheReader() async {
        let empty=VoiceSample(rate:16000)
        let timedOut=await empty.waitForFrames(timeout:.zero)
        #expect(!timedOut)
        let stopped=VoiceSample(rate:16000)
        let opening=Task {await stopped.waitForFrames()}
        await Task.yield()
        stopped.finishInput()
        let ready=await opening.value
        #expect(!ready)
    }

    @Test(arguments:[3,9])
    func discreteMicFollowsClearChangesButKeepsNearTies(_ count:Int) throws {
        let layout=try #require(AVAudioChannelLayout(layoutTag:kAudioChannelLayoutTag_DiscreteInOrder | UInt32(count)))
        let format=AVAudioFormat(standardFormatWithSampleRate:48000,channelLayout:layout)
        let block=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480))
        block.frameLength=480
        let channels=try #require(block.floatChannelData)
        for ch in 0..<count {channels[ch].update(repeating:0,count:480)}
        let sample=VoiceSample(rate:48000)
        func check(_ first:Float,_ last:Float,expected:Float) throws {
            channels[0].update(repeating:first,count:480)
            channels[count-1].update(repeating:last,count:480)
            sample.append(block)
            let packet=try #require(sample.nextBlock())
            #expect(packet.1==48000)
            #expect(packet.0==level(480,Int16(expected*32767)))
        }
        try check(0,-0.25,expected:-0.25)
        // Voice processing owns channel zero, even if another input is louder.
        let processed=VoiceSample(rate:48000,processed:true)
        processed.append(block)
        #expect(processed.nextBlock()?.0==level(480,0))
        try check(0.26,-0.25,expected:-0.25)
        try check(0.25,-0.26,expected:-0.26)
        try check(0.5,-0.25,expected:0.5)
        try check(0.25,-0.26,expected:0.25)
        try check(0,-0.25,expected:-0.25)
    }

    @Test(arguments:[44100,48000])
    func invalidTapBuffersCannotSignalReadinessOrPolluteValidPCM(_ rate:Int) async throws {
        func block(_ hz:Int,_ type:AVAudioCommonFormat = .pcmFormatFloat32,
                   interleaved:Bool=false) throws -> AVAudioPCMBuffer {
            let format=try #require(AVAudioFormat(commonFormat:type,sampleRate:Double(hz),
                channels:interleaved ? 2 : 1,interleaved:interleaved))
            let buffer=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:160))
            buffer.frameLength=160
            buffer.floatChannelData?[0].update(repeating:0.125,count:160*buffer.stride)
            buffer.int16ChannelData?[0].update(repeating:4095,count:160)
            return buffer
        }
        let sample=VoiceSample(rate:UInt32(rate))
        let wrongClock=try block(rate==48000 ? 44100 : 48000)
        let interleaved=try block(rate,interleaved:true)
        let integer=try block(rate,.pcmFormatInt16)
        for rejected in [wrongClock,interleaved,integer] {sample.append(rejected)}
        let ready=await sample.waitForFrames(timeout:.zero)
        #expect(!ready && sample.level==0 && sample.nextBlock()==nil)
        sample.append(try block(rate))
        sample.append(wrongClock)
        let packet=try #require(sample.nextBlock())
        #expect(packet.1==UInt32(rate) && packet.0==level(160,4095))
        #expect(sample.nextBlock()==nil && !sample.lostAudio)
    }

    @Test @concurrent nonisolated func silentFirstChannelAndContinuousInput() async throws {
        let sample = VoiceSample(rate:24000)
        sample.useRollingBuffer()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate:24000,channels:2))
        let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:1200))
        block.frameLength = 1200
        block.floatChannelData?[0].update(repeating:0,count:1200)
        var gate = SpeechSlicer(pause:10)
        var starts = 0, ends = 0
        for i in 0..<1200 {
            block.floatChannelData?[1].update(repeating:(4..<12).contains(i%24) ? 0.004 : 0,count:1200)
            sample.append(block)
            if i==0 {
                // Both channels are silent, but the device has delivered PCM.
                let ready=await sample.waitForFrames(timeout:.zero)
                #expect(ready && sample.level==0)
            }
            let pair = try #require(sample.nextBlock())
            for event in try gate.feed(pair.0,rate:pair.1) {
                if case .begin = event { starts += 1 }
                if case .end = event { ends += 1 }
            }
        }
        #expect(starts == 50 && ends == 50 && !sample.lostAudio)
    }
    @Test func slowHandsFreeStartupDoesNotOverflowOrReconnectAndHeldAudioSurvives() async throws {
        let format=try #require(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        let frame=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4000))
        frame.frameLength=4000
        let channel=try #require(frame.floatChannelData?[0])
        let sample=VoiceSample(rate:16000)
        channel.update(repeating:0.125,count:4000)
        // The device has started, but model setup hasn't reached the listening cue.
        for _ in 0..<32 {sample.append(frame)}
        let ready=await sample.waitForFrames()
        #expect(ready)
        #expect(sample.beginListening()==8000)
        let packets=VoicePacketBuffer(sample)
        defer {packets.stop()}
        #expect(packets.take()?.isEmpty==true && !sample.lostAudio)
        channel.update(repeating:0.5,count:4000)
        sample.append(frame)
        #expect(sample.beginListening()==0)
        #expect(packets.take()?.map{$0.0} == [level(4000,16383)])
        let held=VoiceSample(rate:16000)
        let opening=Task {await held.waitForFrames()}
        await Task.yield()
        held.append(frame)
        let heldReady=await opening.value
        #expect(heldReady)
        let buffered=VoicePacketBuffer(held)
        defer {buffered.stop()}
        #expect(held.beginListening()==0)
        #expect(buffered.take()?.map{$0.0} == [level(4000,16383)])
    }
    @Test func packetPrefetchSurvivesFourSecondsWithoutAMainActorPoll() throws {
        let sample=VoiceSample(rate:16000)
        let packets=VoicePacketBuffer(sample)
        defer {packets.stop()}
        let format=try #require(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        let frame=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4000))
        frame.frameLength=4000
        let channel=try #require(frame.floatChannelData?[0])
        var expected=Data()
        for i in 1...16 {
            let value=Float(i)/32
            channel.update(repeating:value,count:4000)
            sample.append(frame)
            expected+=level(4000,Int16(value*32767))
            // One quarter-second timer tick. The last block is still in
            // the sample when the consumer resumes or releases the key.
            if i<16 {packets.prefetch()}
        }
        sample.finishInput()
        let batch=try #require(packets.take())
        #expect(!sample.lostAudio && batch.allSatisfy{$0.1==16000})
        #expect(batch.reduce(into:Data()){$0.append($1.0)}==expected)
        #expect(packets.take()?.isEmpty==true)
    }
    @Test func manualStopCutsBothPrefetchAndUnreadDeviceAudio() throws {
        let sample=VoiceSample(rate:16000)
        let packets=VoicePacketBuffer(sample)
        let decoder=VoiceCaption(engine:.parakeet,injected:LocalCaptionStream(decode:{ _ in "" }))
        let session=VoiceSession()
        session.start(sample:sample,prepared:decoder,buffered:packets,permitted:{true})
        defer {session.stop()}
        let format=try #require(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        let frame=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:800))
        frame.frameLength=800
        let channel=try #require(frame.floatChannelData?[0])
        channel.update(repeating:0.125,count:800)
        sample.append(frame)
        packets.prefetch()
        sample.append(frame)
        // No pump tick yet. Even a zero decoder clock needs a clean cut.
        session.retirePendingSpeech()
        channel.update(repeating:0.5,count:800)
        sample.append(frame)
        let batch=try #require(packets.take())
        #expect(batch.map { $0.0 } == [level(800,16383)])
        #expect(!sample.lostAudio)
    }

    @Test func packetBacklogCannotDispatchTruncatedAudioOrCrossAnInputChange() throws {
        let format=try #require(AVAudioFormat(standardFormatWithSampleRate:16000,channels:1))
        let frame=try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4000))
        frame.frameLength=4000
        frame.floatChannelData?[0].update(repeating:0.1,count:4000)
        let sample=VoiceSample(rate:16000)
        let old=VoicePacketBuffer(sample)
        for _ in 0..<25 {sample.append(frame);old.prefetch()}
        #expect(old.take()==nil)
        old.stop()
        let next=VoicePacketBuffer(sample)
        defer {next.stop()}
        sample.append(frame)
        old.prefetch()
        #expect(old.take()==nil)
        #expect(next.take()?.count==1)
    }

    @Test func overlappingTranscriptsPreserveSpokenOrder() async throws {
        var received:[String] = []
        let input = HandsFreeInput { blocks,_ in
            var text = ""
            for await data in blocks { text += String(decoding:data,as:UTF8.self) }
            if text == "first" { try await Task.sleep(for:.milliseconds(80)) }
            return text
        }
        input.heard = { received.append($0) }
        for word in ["first","second","third"] {
            try input.accept(.begin,rate:24000)
            try input.accept(.pcm(Data(word.utf8)),rate:24000)
            try input.accept(.end,rate:24000)
        }
        for _ in 0..<100 where received.count < 3 { try await Task.sleep(for:.milliseconds(5)) }
        #expect(received == ["first","second","third"])
        input.stop()
        #expect(throws:CancellationError.self) { try input.accept(.begin,rate:24000) }
    }

    @Test func burstsOfVoiceRequestsUseOneDesktopAtATime() async {
        let suite = "cloudy.voice.queue."+UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let store = SettingsStore(defaults:defaults)
        _ = store.set("effectSound","0")
        var sent = [Int](),inFlight = 0,maxFlight = 0
        let world = SimulatedDesktop()
        let session = ComposerSession(respond:{ _,input,emit in
            inFlight += 1
            maxFlight = max(inFlight,maxFlight)
            defer { inFlight -= 1 }
            guard input.image != nil, input.text.contains("Current user request \"Order \(sent.count)\"") else {
                Issue.record("Missing screen or duplicate, dropped or reordered task")
                throw ComposerFailure.invalid
            }
            sent.append(sent.count)
            await Task.yield()
            emit("finish Checked",1)
            return nil
        })
        session.canRecord = { true }
        session.injectedWorld = world
        for burst in 0..<25 {
            for offset in 0..<8 { session.receiveSpokenTurn("Order \(burst*8+offset)",store:store) }
            await session.waitForTask()
        }
        #expect(sent.count == 200 && world.frames == 200 && maxFlight == 1)
        #expect(session.queuedSpeech.isEmpty && !session.agentActive)
        session.receiveSpokenTurn("Order 200",store:store)
        session.receiveSpokenTurn("Order 201",store:store)
        session.receiveSpokenTurn("stop everything",store:store)
        await session.waitForTask()
        #expect(session.queuedSpeech.isEmpty && sent.count == 200)
    }
}
#endif
