#if SWIFT_PACKAGE
import Testing
import Foundation
import CoreMedia
import os
import AVFoundation
import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct VoiceContinuityTests {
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
        #expect(VoiceIntent.check("River",conversational:true,fragment:true) == .task("River"))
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

    @Test func twoHoursOfMeterTicks() {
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

    @Test func silentFirstChannelAndContinuousInput() throws {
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
            let pair = try #require(sample.nextBlock())
            for event in try gate.feed(pair.0,rate:pair.1) {
                if case .begin = event { starts += 1 }
                if case .end = event { ends += 1 }
            }
        }
        #expect(starts == 50 && ends == 50 && !sample.lostAudio)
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
