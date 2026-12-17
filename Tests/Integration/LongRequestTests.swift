#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantPermissions
@testable import AssistantCore
@testable import DesktopAssistant

/// These are typed fixtures at the local caption boundary, with no speech,
/// microphone access, user enrollment or network transport.
@MainActor struct LongRequestTests {
    @Test func cancellingMicStartupImmediatelyStopsOnlyThePreparingDecoder() {
        let session=ComposerSession()
        var closed=[Int]()
        func caption(_ n:Int)->VoiceCaption {
            let local=LocalCaptionStream(decode:{_ in ""},shutdown:{closed.append(n)})
            return VoiceCaption(engine:.parakeet,injected:local)
        }
        let first=caption(1),next=caption(2)
        session.prepareOpeningCaption(first)
        session.stop()
        #expect(closed == [1])
        session.prepareOpeningCaption(next)
        // A delayed driver completion from the cancelled request must
        // leave its replacement alone, including after attachment.
        session.releaseOpeningCaption(first)
        session.releaseOpeningCaption(next,attached:true)
        session.releaseOpeningCaption(next)
        session.stop()
        #expect(closed == [1])
        next.stop()
        #expect(closed == [1,2])
    }

    private func identity(_ index:Int)->VoiceVector {
        var vector=[Float](repeating:0,count:256)
        vector[index]=1
        return VoiceVector(vector)!
    }
    private func send(_ text:String,to voice:VoiceSession,speaker:Int=0) async {
        let person=identity(speaker)
        let features=VoiceFeatures(whole:person,leading:person,trailing:person,seconds:2)
        let personal=await SpeechAudience.shared.soundsPersonal(text)
        let contextual=await SpeechAudience.shared.requestedHelp(text)
        voice.receiveCaption(text,final:true,features:features,personal:personal,contextual:contextual)
    }
    private func prepare(_ session:ComposerSession,store:SettingsStore,world:SimulatedDesktop)->VoiceSession {
        _=store.set("spokenStatus","0")
        session.canRecord={true}
        session.mode = .recording
        session.injectedWorld=world
        let voice=VoiceSession()
        session.bindLiveVoice(voice,store:store,reference:VoiceReference(center:identity(0),enrolled:true))
        voice.onWords = { [weak voice,weak session] turn,words in
            session?.acceptLocalFinal(words,turn:turn,store:store,accepted:voice?.acceptedDirective)
        }
        voice.onBarge={}
        return voice
    }

    /// Drive the actual detector with level measurements. Each step follows
    /// the decoder's 16 kHz clock, including the five millisecond final hop.
    @Test(arguments:[0.0001,0.01])
    func repeatedRequestsEndInTheSameRoom(ambient:Double) {
        var levels=SpeechLevels(),gate=LiveSpeechGate(),cursor=0
        var edges=[LiveSpeechGate.Edge]()
        func feed(_ level:Double,until seconds:Int) {
            while cursor<seconds*16_000 {
                let end=min(seconds*16_000,cursor+gate.windowSamples)
                let observed=levels.observe(level,samples:end-cursor,activity:gate)
                if let edge=gate.hear(observed.signal,samples:cursor..<end) {edges.append(edge)}
                cursor=end
            }
        }
        feed(ambient,until:1)
        feed(0.02,until:2)
        feed(ambient,until:5)
        #expect(edges == [.began(1),.quiet(1,finalize:true)])
        #expect(gate.idle)
        feed(0.02,until:6)
        feed(ambient,until:10)
        #expect(edges == [.began(1),.quiet(1,finalize:true),.began(2),.quiet(2,finalize:true)])
        #expect(gate.idle)
    }

    @Test func softRequestsResumeAcrossChangingRoomSound() {
        var levels=SpeechLevels(),gate=LiveSpeechGate(),cursor=0
        var edges=[LiveSpeechGate.Edge]()
        func feed(_ seconds:Double,_ level:Double,variation:Double=0) {
            let stop=cursor+Int(seconds*16_000)
            while cursor<stop {
                let end=min(stop,cursor+gate.windowSamples)
                let rms=level+(cursor/1600%2==0 ? variation : -variation)
                let observed=levels.observe(rms,samples:end-cursor,activity:gate)
                if let edge=gate.hear(observed.signal,samples:cursor..<end) {edges.append(edge)}
                cursor=end
            }
        }
        feed(3,0.02)
        #expect(edges == [.began(1)] && gate.latestStart==0)
        feed(1,0.01,variation:0.001)
        #expect(edges == [.began(1)]) // A breath cannot split the request.
        feed(1,0.02)
        feed(3,0.01,variation:0.001)
        #expect(edges == [.began(1),.quiet(1,finalize:true)])
        feed(1,0.04)
        feed(3,0.01)
        feed(1,0.05)
        feed(3,0.008)
        feed(1,0.016)
        feed(3,0.008)
        feed(1,0.0001)
        feed(0.02,0.05)
        feed(1,0.0001)
        feed(0.4,0.003)
        feed(1,0.0001)
        let expected=(1...5).flatMap{[LiveSpeechGate.Edge.began($0),.quiet($0,finalize:true)]}
        #expect(edges == expected)
        #expect(gate.idle)
    }

    @Test func quieterRoomDoesNotRaiseTheThresholdAndHideTheNextSpeaker() {
        var levels=SpeechLevels(),gate=LiveSpeechGate(),cursor=0
        var starts=[Int](),cuts=[Int]()
        func feed(_ ms:Int,_ rms:Double,variation:Double=0) {
            let limit=cursor+ms*16
            while cursor<limit {
                let end=min(limit,cursor+gate.windowSamples)
                let input=rms+(cursor/1600%2==0 ? variation : -variation)
                let level=levels.observe(input,samples:end-cursor,activity:gate)
                switch gate.hear(level.signal,samples:cursor..<end) {
                case .began:starts.append(gate.latestStart ?? -1)
                case .quiet(_,true):cuts.append(end)
                default:break
                }
                cursor=end
            }
        }
        feed(1000,0.01)
        feed(1000,0.02)
        feed(2200,0.01)
        feed(800,0.006)
        for _ in 0..<3 {
            feed(1000,0.012)
            feed(3000,0.006)
        }
        #expect(starts == [0,80000,144000,208000])
        #expect(cuts.count==4 && gate.idle)
        feed(100,0.0001)
        feed(500,0.004)
        feed(1000,0.0001)
        #expect(cuts.count==5 && gate.idle)
        levels=SpeechLevels();gate=LiveSpeechGate();cursor=0
        starts=[];cuts=[]
        feed(1000,0.01,variation:0.0012)
        for _ in 0..<5 {
            feed(1000,0.02)
            feed(3000,0.01,variation:0.0012)
        }
        #expect(starts.count==5 && cuts.count==5 && gate.idle)
    }

    @Test func steadyFanCannotSwallowTheFirstRequestAfterAMinute() {
        var levels=SpeechLevels(),gate=LiveSpeechGate(),cursor=0
        var starts=[Int](),cuts=[Int]()
        func feed(_ rms:Double,until limit:Int) {
            while cursor<limit {
                let end=min(limit,cursor+gate.windowSamples)
                let level=levels.observe(rms,samples:end-cursor,activity:gate)
                switch gate.hear(level.signal,samples:cursor..<end) {
                case .began:starts.append(gate.latestStart ?? -1)
                case .quiet(_,true):cuts.append(end)
                default:break
                }
                cursor=end
            }
        }
        // Empty provisional transcripts are explicit results from the
        // worker, not missing callbacks. No audio is manufactured here.
        for end in [6400,12800,19200,25600] {
            feed(0.01,until:end)
            gate.emptyPreview(endingAt:end)
        }
        #expect(gate.repeatedEmpty)
        feed(0.01,until:60*16000)
        #expect(gate.idle && cuts.count==1 && !gate.repeatedEmpty)
        feed(0.02,until:61*16000)
        gate.emptyPreview(endingAt:25600)
        #expect(!gate.repeatedEmpty)
        gate.noteCaption("Open Notes",endingAt:61*16000)
        feed(0.01,until:62*16000)
        #expect(starts == [0,60*16000])
        #expect(cuts.count==2 && cuts.last==61*16000+LiveSpeechGate.pauseSamples && gate.idle)
    }

    @Test(arguments:[0.018,0.020])
    func elevatedRoomEndsBeforeFirstSplitAndKeepsSoftOnset(ambient:Double) {
        var levels=SpeechLevels(),gate=LiveSpeechGate(),cursor=0
        var cuts=[Int]()
        func feed(_ rms:Double,until limit:Int) {
            while cursor<limit {
                let end=min(limit,cursor+gate.windowSamples)
                let level=levels.observe(rms,samples:end-cursor,activity:gate)
                if case .quiet(_,true)=gate.hear(level.signal,samples:cursor..<end) {cuts.append(end)}
                cursor=end
            }
        }
        // A blank first part at 10.5 s would poison the entire final.
        for end in stride(from:8_800,through:158_400,by:8_800) {
            feed(ambient,until:end)
            if gate.confirmed {gate.emptyPreview(endingAt:end)}
        }
        feed(ambient,until:168_000)
        #expect(gate.idle && cuts.count==1 && (cuts.first ?? 168_000)<168_000)
        feed(0.025,until:179_200) // 700 ms, longer than decoder pre-roll.
        #expect(gate.latestStart==168_000 && gate.speaking==2)
        feed(0.050,until:216_000)
        gate.noteCaption("Open Notes",endingAt:cursor)
        gate.offerFinish(true,for:2)
        #expect(gate.finishOption != nil)
        feed(ambient,until:240_000)
        #expect(cuts.count==2 && cuts.last==216_000+LiveSpeechGate.pauseSamples && gate.idle)
    }

    @Test func emptyGuessesCannotEraseAnEarlierChangeInLevel() {
        var levels=SpeechLevels(),gate=LiveSpeechGate()
        for start in stride(from:0,to:168_000,by:160) {
            // A quiet prefix followed by a steady band could still be speech.
            let rms=start<8_000 ? 0.012:0.020
            let level=levels.observe(rms,samples:160,activity:gate)
            _=gate.hear(level.signal,samples:start..<(start+160))
            if (start+160).isMultiple(of:8_800) {gate.emptyPreview(endingAt:start+160)}
        }
        #expect(gate.repeatedEmpty && gate.speaking==1 && gate.latestStart==0 && gate.signalEnd==168_000)
    }

    @Test(arguments:[false,true])
    func quietWordsAndSlowDecodersNeverCountAsEmpty(didSpeak:Bool) {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<6400)
        gate.emptyPreview(endingAt:6400)
        _=gate.hear(true,samples:6400..<16000)
        if didSpeak {gate.noteCaption("Write a letter",endingAt:16000)}
        _=gate.hear(true,samples:16000..<48000)
        gate.emptyPreview(endingAt:18000) // delayed, regardless of caption
        if didSpeak {gate.emptyPreview(endingAt:48000)}
        #expect(!gate.repeatedEmpty && gate.confirmed)
    }

    @Test func aSlowDecoderCannotCombineTwoUnrelatedEmptyGuesses() {
        var gate=LiveSpeechGate()
        _=gate.hear(true,samples:0..<6400)
        gate.emptyPreview(endingAt:6400)
        _=gate.hear(true,samples:6400..<48000)
        gate.emptyPreview(endingAt:48000)
        #expect(!gate.repeatedEmpty)
        _=gate.hear(true,samples:48000..<57600)
        gate.emptyPreview(endingAt:57600)
        _=gate.hear(true,samples:57600..<67200)
        gate.emptyPreview(endingAt:67200)
        #expect(gate.repeatedEmpty)
        gate.noteCaption("Write a letter",endingAt:67200)
        #expect(!gate.repeatedEmpty)
    }

    @Test func distinctFinalsKeepTitlesAndLiteralRepeats() async {
        let cases=[
            ["Search for","For All Mankind"],
            ["Type “very","very good”"],
            ["Type “Hello,","world.”"],
            ["Type “First sentence.","Second sentence.”"],
            ["Search for “ready,","set, go”"],
            ["Write ‘ice","cream’"],
            ["Find the typo 'copy and","and paste' in this draft"],
            ["Compare OR and","AND gates"],
            ["Compare The ABC Murders and","And Then There Were None"],
            ["Find the phrase “red and","and blue” in the document"],
            ["Explain when to use or and","and in Python"],
            ["Search for","“For Sale” signs"],
            ["Type the","the","the","the","answer"],
            ["Type","Type your name here"],
            ["Write the title of","Of Mice and Men"],
            ["Write","Write once, run anywhere."]
        ]
        for text in ["Type “the”.","Type \"the\".","Type the word the","Type ‘I’m ready’",
                     "Search for “and”","Find every occurrence of “and”","Open today's agenda"] {
            #expect(!SpeechPhrase.unfinished(text),Comment(rawValue:text))
        }
        #expect(!SpeechPhrase.unfinished("Search for '90s music"))
        #expect(SpeechPhrase.unfinished("Search for “ice"))
        #expect(SpeechPhrase.unfinished("Write 'I'm"))
        #expect(SpeechPhrase.unfinished("Type the"))
        #expect(SpeechPhrase.join("Type and","and another")=="Type and and another")
        #expect(SpeechPhrase.join("Open Notes and.", "and write milk")=="Open Notes and write milk")
        for parts in cases {
            await AgentLoopTests().usingStore {store in
                let world=SimulatedDesktop()
                var requests=[String]()
                let session=ComposerSession(respond:{_,input,emit in
                    requests.append(input.text)
                    emit("finish Ready",0)
                    return nil
                })
                let voice=prepare(session,store:store,world:world)
                defer {session.unbindLiveVoice()}
                for part in parts {await send(part,to:voice)}
                await session.waitForTask()
                #expect(requests.count==1)
                #expect(requests.first?.hasPrefix("Current user request "+String(reflecting:parts.joined(separator:" ")))==true,Comment(rawValue:parts.first ?? ""))
            }
        }
    }

    @Test func requestCanAppearInsideLongSetupAndNeverLosesItsLastConstraint() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let setup=String(repeating:"There is a lot of reference material on display and another panel that I still need to see. ",count:9)
            let end=String(repeating:"Leave the adjacent document and all other apps unchanged. ",count:22)
            let goal=setup+"Could you please make the Chrome tab take the left half of the screen? "+end+"Keep the other tab open."
            var requests=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                emit(world.frames==1 ? "window left\n" : "finish Resized",0)
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            await send(goal,to:voice)
            await session.waitForTask()
            #expect(requests.count==2)
            #expect(requests.allSatisfy{$0.contains(goal)})
            #expect(world.performed.map{$0.options["window"]} == ["left"])
            #expect(!voice.requestInContext && voice.acceptedDirective==nil)
        }
    }
    @Test func oneMinutePauseCanCompleteAClauseAndAnswerAQuestion() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var time=ContinuousClock.now
            var requests=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                emit(world.frames==1 ? "finish Which side?" : "finish Verified",0)
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            session.conversationNow={time}
            await send("Make the Chrome window take half of the",to:voice)
            #expect(requests.isEmpty && !session.liveText.isEmpty)
            time=time.advanced(by:.seconds(70))
            await send("screen",to:voice)
            await session.waitForTask()
            #expect(requests.count==1 && requests.first?.contains("half of the screen")==true)
            time=time.advanced(by:.seconds(71))
            await send("The right side please",to:voice)
            await session.waitForTask()
            #expect(requests.count==2 && requests.last?.contains("The right side please")==true)
            #expect(requests.last?.contains("half of the screen")==true)
        }
    }
    @Test(arguments:["Click the button on the","Move the window to the"])
    func splitDirectionLeavesTheNextRequestIndependent(_ prefix:String) async {
        await AgentLoopTests().usingStore {store in
            let session=ComposerSession()
            let voice=prepare(session,store:store,world:SimulatedDesktop())
            defer {session.unbindLiveVoice()}
            // Park the editor so we can inspect both accepted requests
            // without dispatching either of them.
            session.draft="Parked draft"
            var clock=ContinuousClock.now
            session.conversationNow={clock}
            let owner=identity(0)
            let features=VoiceFeatures(whole:owner,leading:owner,trailing:owner,seconds:2)
            voice.receiveCaption(prefix,final:true,features:features)
            clock=clock.advanced(by:.milliseconds(1300))
            voice.receiveCaption("Yeah",final:true,features:features)
            voice.receiveCaption("Right",final:false,features:features)
            #expect(session.queuedSpeech.isEmpty && session.controlHint=="Go on…")
            voice.receiveCaption("Right",final:true,features:features)
            voice.receiveCaption("Open a new tab",final:true,features:features)
            #expect(session.queuedSpeech==[prefix+" Right","Open a new tab"])
            #expect(session.liveText.isEmpty && session.draft=="Parked draft")
        }
    }

    @Test(arguments:["stale","other speaker","dictation","ambiguous"])
    func bareDirectionCannotAuthorizeAnUnrelatedAction(_ reason:String) async {
        await AgentLoopTests().usingStore {store in
            let session=ComposerSession()
            let voice=prepare(session,store:store,world:SimulatedDesktop())
            defer {session.unbindLiveVoice()}
            session.draft="Parked draft"
            var clock=ContinuousClock.now
            session.conversationNow={clock}
            let prefix=reason=="dictation" ? "Type the button on the" :
                reason=="ambiguous" ? "Open the" : "Click the button on the"
            let owner=identity(0),speaker=identity(reason=="other speaker" ? 1:0)
            voice.receiveCaption(prefix,final:true,features:.init(whole:owner,leading:owner,trailing:owner,seconds:2))
            #expect(session.controlHint=="Go on…")
            clock=clock.advanced(by:reason=="stale" ? .seconds(13):.seconds(2))
            voice.receiveCaption("Right",final:true,features:.init(whole:speaker,leading:speaker,trailing:speaker,seconds:2))
            #expect(session.queuedSpeech.isEmpty)
            if reason=="other speaker" {#expect(session.controlHint=="Missed part. Repeat the request.")}
        }
    }

    @Test func shortAnswersOnlyCompleteAPendingQuestionFromTheSameSpeaker() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var clock=ContinuousClock.now
            let goal="Please arrange the two open document windows"
            var requests=[String]()
            let session=ComposerSession(respond:{_,request,emit in
                requests.append(request.text)
                emit(requests.count % 2 == 1 ? "finish [ask] Which side should I use" : "finish [already] Right side selected",0)
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            session.conversationNow={clock}
            await send("Right",to:voice)
            await session.waitForTask()
            #expect(requests.isEmpty)
            await send(goal,to:voice)
            await session.waitForTask()
            session.clearTray()
            await send("Right",to:voice,speaker:1)
            await session.waitForTask()
            #expect(requests.count==1)
            #expect(session.controlHint == "Voice didn’t match")
            clock=clock.advanced(by:.seconds(63))
            await send("Right",to:voice)
            await session.waitForTask()
            #expect(requests.count==2)
            #expect(requests.last?.contains(goal)==true && requests.last?.contains("Right")==true)
            #expect(session.controlHint != "Voice didn’t match")
            await send("Yeah",to:voice)
            await session.waitForTask()
            #expect(requests.count==2)
            let choice="I meant the one on the right side of the display"
            await send(choice,to:voice)
            await session.waitForTask()
            #expect(requests.count==2)
            await send(goal,to:voice)
            await session.waitForTask()
            await send(choice,to:voice,speaker:1)
            await session.waitForTask()
            #expect(requests.count==3)
            await send(choice,to:voice)
            await session.waitForTask()
            #expect(requests.count==4)
            #expect(requests.last?.contains(goal)==true && requests.last?.contains("right side")==true)
            await send(goal,to:voice)
            await session.waitForTask()
            clock=clock.advanced(by:.seconds(181))
            await send("Yes",to:voice)
            await session.waitForTask()
            #expect(requests.count==5)
            #expect(world.performed.isEmpty)
        }
    }

    @Test func voiceMissWhileWorkingIsVisibleWithoutDroppingTheTask() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let session=ComposerSession(respond:{_,_,emit in emit("finish Complete",0);return nil})
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            session.mode = .acting
            await send("Open a new tab",to:voice,speaker:1)
            #expect(session.controlHint == "Voice didn’t match")
            voice.onEmptyResult()
            #expect(session.controlHint == "Voice didn’t match")
            #expect(session.mode == .acting && session.queuedSpeech.isEmpty && world.frames==0)
            session.mode = .recording
            await send("Can you please make the active window take half of the",to:voice)
            #expect(session.controlHint == "Go on…")
            await send("screen",to:voice)
            await session.waitForTask()
            #expect(session.controlHint != "Go on…" && world.frames==1)
        }
    }

    @Test func typedRequestsKeepTheirQuestionAcrossMicrophoneStartup() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var calls=[String]()
            let session=ComposerSession(respond:{_,request,emit in
                calls.append(request.text)
                emit(calls.count == 1 ? "finish [ask] Which day" : "finish [already] Friday is free",0)
                return nil
            })
            let goal="Check my calendar for an hour at six"
            session.canRecord={true}
            session.injectedWorld=world
            session.draft=goal
            session.send(store)
            await session.waitForTask()
            session.clearTray()
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            await send("Friday",to:voice)
            await session.waitForTask()
            #expect(calls.count==2)
            #expect(calls.last?.contains(goal)==true && calls.last?.contains("Friday")==true)
            await send("Sunday",to:voice)
            await session.waitForTask()
            #expect(calls.count==2)
        }
    }

    /// At key-up the input stops immediately, but its transcript can arrive
    /// late or even ignore cancellation. No audio source or recognizer runs.
    @MainActor private final class Holds {
        var presses=[UUID](),releases=[UUID](),decodes=[UUID](),deadlines=[UUID]()
        var pending=[UUID:CheckedContinuation<ComposerSession.HeldUtterance,Error>]()
        var timers=[UUID:AsyncStream<Bool>.Continuation]()
        var prompts=[String]()
        let world=SimulatedDesktop()
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        lazy var session=makeSession()
        private func makeSession() -> ComposerSession {
            let s=ComposerSession(respond:{ [weak self] _,request,emit in
                self?.prompts.append(request.text)
                emit("finish [answer] Clear",0)
                return nil
            })
            s.canRecord={true}
            s.injectedWorld=world
            s.heldInput = .init(begin:{ [weak self] in self?.presses.append($0) },
                freeze:{ [weak self] in self?.releases.append($0) },
                finish:{ [weak self] id in
                    guard let self else {throw CancellationError()}
                    decodes.append(id)
                    return try await withCheckedThrowingContinuation {pending[id]=$0}
                },timeout:{ [weak self] id in
                    guard let self else {return false}
                    deadlines.append(id)
                    let timer=AsyncStream<Bool>.makeStream()
                    timers[id]=timer.continuation
                    var iterator=timer.stream.makeAsyncIterator()
                    return await iterator.next() == true
                })
            return s
        }
        init() {
            for key in ["spokenStatus","effectSound","localFast"] {_=store.set(key,"0")}
        }
        func press() throws -> UUID {
            let token=session.beginHeldSpeech(store)
            let id=try #require(token)
            #expect(session.heldSpeechID==id)
            return id
        }
        func up(_ id:UUID) {
            guard session.heldSpeechID==id else {return}
            session.endHeldSpeech(store)
            #expect(session.heldSpeechID==nil)
        }
        func awaitDecode(_ id:UUID) async throws {
            while pending[id] == nil || timers[id] == nil {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        func deadlineEnded(_ id:UUID) -> Bool {
            // A fresh watchdog must not leave its predecessor sleeping.
            guard let timer=timers[id],case .terminated=timer.yield(true) else {return false}
            return true
        }
        func deliver(_ id:UUID,_ words:String) {
            var result=ComposerSession.HeldUtterance()
            result.append(words)
            pending.removeValue(forKey:id)?.resume(returning:result)
        }
        func close() {
            session.stop()
            for value in pending.values {value.resume(throwing:CancellationError())}
            pending.removeAll()
            for timer in timers.values {timer.finish()}
        }
        var goals:[String] {prompts.compactMap{$0.split(separator:"\n").first.map(String.init)}}
    }

    @Test(.timeLimit(.minutes(1)),arguments:[false,true])
    func failedFollowUpBeforeKeyUpReleasesOnlyItsOwnHold(revoked:Bool) async throws {
        let f=Holds()
        defer {f.close()}
        f.session.mode = .acting
        f.session.draft="Current task"
        f.session.notice="Working on the original"
        let first=try f.press()
        let child=try #require(f.session.followUpMic)
        let input=VoiceSession()
        child.unbindLiveVoice()
        child.bindLiveVoice(input,store:f.store,reference:nil,checkAccess:{_ in revoked ? .microphone:nil})
        try #require(child.mode == .recording && f.session.heldSpeechID==first)

        // The shortcut no longer owns a key-up once the decoder has stopped.
        input.onDecoderFailure?("Local recognition stopped")
        try #require(f.session.followUpMic==nil && f.session.acceptingHold)
        #expect(f.session.controlHint==(revoked ? "Allow Microphone to start voice.":"Local recognition stopped"))
        #expect(f.session.mode == .acting && f.session.notice=="Working on the original")
        #expect(f.session.draft=="Current task" && f.session.queuedSpeech.isEmpty)

        let retry=try f.press()
        let replacement=try #require(f.session.followUpMic)
        input.onDecoderFailure?("Stale failure")
        f.up(first)
        f.session.cancelHeldSpeech(first,store:f.store)
        #expect(f.session.followUpMic===replacement && f.session.heldSpeechID==retry)
        f.up(retry)
        try await f.awaitDecode(retry)
        f.deliver(retry,"Explain the total")
        await replacement.waitForTask()
        #expect(f.decodes==[retry] && f.deadlines==[retry] && f.releases==[retry])
        #expect(f.session.followUpMic==nil && f.session.queuedSpeech==["Explain the total"])
        #expect(f.session.mode == .acting && f.session.draft=="Current task" && f.prompts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)),arguments:[true,false])
    func rapidHoldsKeepDistinctInputAndOneDecoder(releaseEarly:Bool) async throws {
        let f=Holds()
        defer {f.close()}
        let first=try f.press()
        f.up(first)
        let second=try f.press()
        let child=try #require(f.session.followUpMic)
        #expect(first != second && f.presses==[first,second] && f.releases==[first])
        f.up(first)
        f.session.cancelHeldSpeech(first,store:f.store)
        #expect(f.session.heldSpeechID==second)
        if releaseEarly {f.up(second)}
        try await f.awaitDecode(first)
        #expect(f.decodes==[first] && f.deadlines==[first])
        #expect(f.prompts.isEmpty)
        if releaseEarly {
            var hints=[String?]()
            f.session.showHint={hints.append($0)}
            let retry=f.session.beginHeldSpeech(f.store)
            #expect(retry==nil && f.session.controlHint=="Finishing. Hold again.")
            #expect(hints==["Finishing. Hold again."])
            f.session.expireControlHint()
            #expect(hints==["Finishing. Hold again.",nil])
            #expect(f.presses==[first,second])
        }
        f.deliver(first,"Describe the header")
        await f.session.waitForTask()
        #expect(f.goals==["Current user request \"Describe the header\""])
        if !releaseEarly {f.up(second)}
        try await f.awaitDecode(second)
        #expect(f.decodes==[first,second] && f.deadlines==[first,second])
        #expect(f.deadlineEnded(first))
        #expect(f.releases==[first,second])
        f.deliver(second,"Explain the total")
        await child.waitForTask()
        await f.session.waitForTask()
        #expect(f.goals==["Current user request \"Describe the header\"","Current user request \"Explain the total\""])
        #expect(f.deadlineEnded(second))
        #expect(f.session.followUpMic==nil && f.session.acceptingHold && f.world.performed.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func separatedHoldsCanRepeatIdenticalWords() async throws {
        let f=Holds()
        defer {f.close()}
        for _ in 0..<5 {
            let id=try f.press()
            f.up(id)
            try await f.awaitDecode(id)
            f.deliver(id,"Describe the header")
            await f.session.waitForTask()
            #expect(f.session.acceptingHold && f.session.followUpMic==nil)
        }
        #expect(Set(f.presses).count==5 && f.presses==f.releases && f.releases==f.decodes)
        #expect(f.goals==Array(repeating:"Current user request \"Describe the header\"",count:5))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledHoldDoesNotCancelItsPredecessorOrSubmitALateResult() async throws {
        let f=Holds()
        defer {f.close()}
        let first=try f.press()
        f.up(first)
        let cancelled=try f.press()
        f.session.cancelHeldSpeech(cancelled,store:f.store)
        f.up(cancelled)
        let second=try f.press()
        f.up(second)
        try await f.awaitDecode(first)
        f.deliver(first,"Describe the header")
        await f.session.waitForTask()
        try await f.awaitDecode(second)
        let owner=try #require(f.session.followUpMic)
        f.session.stop()
        let third=try f.press()
        f.deliver(second,"Ignored late words")
        await owner.waitForTask()
        #expect(f.session.heldSpeechID==third && f.prompts.count==1)
        f.up(third)
        try await f.awaitDecode(third)
        f.deliver(third,"Explain the total")
        await f.session.waitForTask()
        #expect(f.decodes==[first,second,third] && f.prompts.count==2)
        #expect(!f.prompts.joined().contains("Ignored late words"))
    }

    @Test(.timeLimit(.minutes(1)),arguments:[false,true])
    func heldTimeoutAdmitsNextPressEvenIfTheDecoderIgnoresCancellation(childFirst:Bool) async throws {
        let f=Holds()
        defer {f.close()}
        if childFirst {f.session.mode = .acting}
        let first=try f.press()
        f.up(first)
        let next=try f.press()
        f.up(next)
        let owner=try #require(f.session.followUpMic)
        if childFirst {f.session.mode = .draft}
        try await f.awaitDecode(first)
        f.timers[first]?.yield(true)
        try await f.awaitDecode(next)
        #expect(f.decodes==[first,next] && f.deadlines==[first,next])
        f.deliver(first,"Ignore this late result")
        f.deliver(next,"Explain the total")
        await owner.waitForTask()
        await f.session.waitForTask()
        #expect(f.goals==["Current user request \"Explain the total\""])
        #expect(f.session.followUpMic==nil && f.session.acceptingHold)
    }

    @Test(.timeLimit(.minutes(1)))
    func queuedHoldStopsBothDrainsAndCannotReviveWhenTheFirstReturns() async throws {
        let f=Holds()
        defer {f.close()}
        for _ in 0..<24 {
            let first=try f.press()
            f.up(first)
            try await f.awaitDecode(first)
            let next=try f.press()
            f.up(next)
            let child=try #require(f.session.followUpMic)
            f.session.stop()
            #expect(f.deadlineEnded(first))
            f.deliver(first,"Discarded after stop")
            await child.waitForTask()
            #expect(f.session.acceptingHold && f.session.followUpMic==nil)
            #expect(!f.decodes.contains(next) && !f.deadlines.contains(next))
        }
        #expect(f.prompts.isEmpty && f.session.queuedSpeech.isEmpty && f.world.frames==0)
    }

    @Test(.timeLimit(.minutes(1)))
    func queuedHoldLosesRecordingAuthorityBeforeTheFirstFinal() async throws {
        let f=Holds()
        defer {f.close()}
        let first=try f.press()
        f.up(first)
        try await f.awaitDecode(first)
        let second=try f.press()
        f.up(second)
        let child=try #require(f.session.followUpMic)
        f.session.canRecord={false}
        f.deliver(first,"Describe the header")
        await f.session.waitForTask()
        await child.waitForTask()
        #expect(f.decodes==[first] && f.deadlines==[first] && f.deadlineEnded(first))
        #expect(f.session.followUpMic==nil && f.prompts.isEmpty && f.world.frames==0)
        f.session.canRecord={true}
        let retry=try f.press()
        f.up(second)
        #expect(f.session.heldSpeechID==retry)
    }

    @Test(.timeLimit(.minutes(1)))
    func queuedHoldDoesNotReplaceAnActiveTaskWithItsError() async throws {
        let f=Holds()
        defer {f.close()}
        f.session.mode = .acting
        f.session.draft="Current task"
        f.session.notice="Working on the original"
        let first=try f.press()
        f.up(first)
        let second=try f.press()
        f.up(second)
        try await f.awaitDecode(first)
        f.pending.removeValue(forKey:first)?.resume(throwing:CancellationError())
        try await f.awaitDecode(second)
        #expect(f.session.mode == .acting && f.session.notice=="Working on the original")
        #expect(f.session.draft=="Current task" && f.session.queuedSpeech.isEmpty)
        let owner=try #require(f.session.followUpMic)
        f.deliver(second,"Explain the total")
        await owner.waitForTask()
        #expect(f.session.followUpMic==nil && f.session.queuedSpeech==["Explain the total"])
        #expect(f.session.notice=="Working on the original" && f.prompts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func queuedHoldCannotSurviveAnEarlierStopEverything() async throws {
        let f=Holds()
        defer {f.close()}
        let first=try f.press()
        f.up(first)
        let next=try f.press()
        try await f.awaitDecode(first)
        f.deliver(first,"Stop everything")
        await f.session.waitForTask()
        #expect(f.session.followUpMic==nil && f.session.heldSpeechID==nil)
        #expect(f.session.acceptingHold && f.releases==[first])
        f.up(next)
        #expect(f.prompts.isEmpty && f.session.queuedSpeech.isEmpty)
    }

    @Test func holdRepeatDuringClipTranscriptionGivesFeedbackWithoutReplacingTheRequest() throws {
        let f=Holds()
        defer {f.close()}
        _=f.session.beginClipTranscription(ask:true)
        f.session.notice="Transcribing"
        for _ in 0..<3 {
            let rejected=f.session.beginHeldSpeech(f.store)
            #expect(rejected==nil && f.session.controlHint=="Finishing. Hold again.")
            #expect(f.session.mode == .transcribing && f.session.notice=="Transcribing")
        }
        #expect(f.presses.isEmpty && f.deadlines.isEmpty)
        f.session.stop()
        let retry=try f.press()
        #expect(f.session.controlHint==nil && f.presses==[retry])
        f.session.cancelHeldSpeech(retry,store:f.store)
    }

    @Test func repeatedHeldQuestionsKeepTheImmediatelyPrecedingTurn() async {
        await AgentLoopTests().usingStore {store in
            _=store.set("spokenStatus","0")
            _=store.set("localFast","0")
            let world=SimulatedDesktop()
            var prompts=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                prompts.append(input.text)
                emit("finish [answer] Clear",0)
                return nil
            })
            session.canRecord={true}
            session.injectedWorld=world
            // Key release detaches its input before submitting each accepted final.
            let first="Describe the header",next="Explain the total"
            for (turn,words) in [first,next,next].enumerated() {
                session.acceptLocalFinal(words,turn:turn+1,store:store,accepted:.task(words))
                await session.waitForTask()
                #expect(session.acceptingHold && session.queuedSpeech.isEmpty)
            }
            let previous=prompts.map { prompt in
                prompt.split(separator:"\n").first { $0.hasPrefix("Previous request (context only)") }.map(String.init)
            }
            let label="Previous request (context only) "
            #expect(previous == [nil,label+String(reflecting:first),label+String(reflecting:next)])
            #expect(world.frames==3 && world.performed.isEmpty)
        }
    }

    @Test func completingTaskCannotTalkOverAHeldFollowUp() async {
        await AgentLoopTests().usingStore {store in
            _=store.set("spokenStatus","0")
            _=store.set("localFast","0")
            let world=SimulatedDesktop()
            let session=ComposerSession(respond:{_,_,emit in
                emit("finish [answer] Clear",0)
                return nil
            })
            session.injectedWorld=world
            session.canRecord={true}
            session.onTaskEnd={ [weak session] ok,_,_ in
                guard let session,world.frames==1 else {return}
                guard ok,session.mode == .acting,session.voiceTask else {
                    Issue.record("Expected a completing voice task")
                    return
                }
                // Install the capture-only child but deny it before recorder startup.
                session.canRecord={ [weak session] in session?.followUpMic==nil }
                session.beginHeldSpeech(store)
                session.canRecord={true}
                guard let mic=session.followUpMic,!mic.preparingVoice else {
                    Issue.record("Expected a follow-up without a recorder")
                    return
                }
                #expect(!session.speaking && session.queuedSpeech.isEmpty)
                #expect(!session.canSpeakVoiceReply)
                session.finishFollowUp(mic,words:"Explain the total",store:store)
                #expect(session.followUpMic==nil && session.queuedSpeech==["Explain the total"])
                #expect(!session.canSpeakVoiceReply)
            }
            session.acceptLocalFinal("Describe the header",turn:1,store:store,accepted:.task("Describe the header"))
            await session.waitForTask()
            #expect(world.frames==2 && world.performed.isEmpty)
            #expect(session.canSpeakVoiceReply && session.acceptingHold && session.queuedSpeech.isEmpty)
        }
    }

    @Test func heldTurnsNeverExecuteOneSurvivingHalfOrLoseTheRejection() {
        var first=ComposerSession.HeldUtterance()
        first.append("  Open Notes  ")
        first.append("and type a shopping list")
        #expect(first.words=="Open Notes and type a shopping list")
        first.reject("Voices overlapped")
        first.append("tomorrow")
        first.reject("Didn’t catch that")
        #expect(first.words.isEmpty && first.issue=="Voices overlapped")
        var second=ComposerSession.HeldUtterance()
        second.reject("Voice didn’t match")
        #expect(second.issue=="Voice didn’t match" && second.words.isEmpty)
    }

    @Test func shortcutStaysAvailableDuringActionsAndLeavesAnExistingMicOpen() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let session=ComposerSession()
            session.mode = .acting
            #expect(session.acceptingHold)
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            var interruptions=0
            voice.onBarge={interruptions+=1}
            session.mode = .acting
            session.canRecord={false}
            session.beginHeldSpeech(store)
            #expect(interruptions==0)
            session.canRecord={true}
            session.beginHeldSpeech(store)
            #expect(session.followUpMic==nil && session.heldSpeechID==nil && session.controlHint=="Listening")
            session.endHeldSpeech(store)
            #expect(interruptions==1)
            #expect(session.autoAsk && session.mode == .acting)
            await send("Stop listening",to:voice)
            #expect(!session.autoAsk && session.mode == .draft)
        }
    }

    @Test func multilineDraftNeedsAnObservedEmptyEditorAndIsRecheckedAtDelivery() throws {
        typealias Control=WindowWorkspacePolicy.Control
        let input=#"{"actions":[{"type":"set","index":4,"value":"Friday at six?\nReady for a rematch?"}]}"#
        let editor=Control(role:"AXTextArea",title:"Note body",bounds:.zero,writable:true,value:"")
        let plan=try WindowPlan.generated(input,rows:editor.row(4))
        let draft="Friday at six?\nReady for a rematch?"
        #expect(plan.actions == [.set(4,draft)])
        try editor.authorize(.set(draft))
        #expect(throws:WindowPlanError.invalid) {try WindowPlan.parse(input)}
        var filled=editor
        filled.value="Existing text"
        let field=Control(role:"AXTextField",title:"Title",bounds:.zero,writable:true,value:"")
        for other in [field,filled] {
            #expect(throws:WindowPlanError.invalid) {try WindowPlan.generated(input,rows:other.row(4))}
            #expect(throws:WindowWorkspace.Failure.blocked) {try other.authorize(.set(draft))}
        }
        #expect(throws:WindowPlanError.invalid) {try WindowPlan.generated(input,rows:editor.row(3))}
        for bad in ["Hello\n123456","Friday\r\nAnother line","Hello\n\u{0}","Friday\n\tTitle"] {
            #expect(throws:WindowWorkspace.Failure.blocked) {try editor.authorize(.set(bad))}
        }
    }

    @Test func sheetPricesStayNumericWithoutReinterpretingWholeCodes() throws {
        typealias Control=WindowWorkspacePolicy.Control
        let cell=Control(role:"AXTextField",title:"B2",bounds:.zero,writable:true,value:"")
        let other=Control(role:"AXTextField",title:"Total",bounds:.zero,writable:true,value:"")
        for price in ["24.00","10.50","$40.20","₹150.50"] {
            try cell.authorize(.set(price))
            #expect(throws:WindowWorkspace.Failure.blocked) {try other.authorize(.set(price))}
        }
        for code in ["123456","12-34","12.1234","987654321012","pin 12.00"] {
            #expect(throws:WindowWorkspace.Failure.blocked) {try cell.authorize(.set(code))}
        }
    }

    @Test func followUpDuringTypedWorkRunsAfterItWithoutReopeningTheMicrophone() async {
        await AgentLoopTests().usingStore {store in
            for request in ["Explain the total","After this explain the total"] {
                let world=SimulatedDesktop()
                var calls=[String]()
                let session=ComposerSession(respond:{_,input,emit in
                    calls.append(input.text)
                    emit("finish [answer] Clear",0)
                    return nil
                })
                session.canRecord={true}
                session.injectedWorld=world
                session.draft="Describe the receipt"
                session.send(store)
                #expect(session.agentActive && session.acceptingHold)
                session.acceptLocalFinal(request,turn:1,store:store,accepted:.task(request))
                await session.waitForTask()
                #expect(calls.count==2 && session.queuedSpeech.isEmpty)
                #expect(!session.autoAsk && session.mode == .draft)
            }
        }
    }

    @Test func explicitCancellationClearsQuestionsAndNeverTypesACommandFragment() async {
        await AgentLoopTests().usingStore {store in
            for (stop,next) in [("Cancel","Friday"),("Stop everything","Yes")] {
                let world=SimulatedDesktop()
                var calls=0
                let session=ComposerSession(respond:{_,_,emit in calls+=1;emit("finish [ask] Which day?",0);return nil})
                let voice=prepare(session,store:store,world:world)
                defer {session.unbindLiveVoice()}
                await send("Check my calendar",to:voice)
                await session.waitForTask()
                await send(stop,to:voice)
                await send(next,to:voice)
                await session.waitForTask()
                #expect(calls==1)
                session.acceptLocalFinal("Write the",turn:4,store:store,accepted:.task("Write the"))
                session.acceptLocalFinal("Cancel",turn:5,store:store,accepted:.task("Cancel"))
                await session.waitForTask()
                #expect(calls==1 && session.liveText.isEmpty && session.queuedSpeech.isEmpty)
            }
        }
    }

    @Test func againNeverReplaysAnOlderTabWhileAwaitingClarification() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let session=ComposerSession(respond:{_,_,emit in emit("finish [ask] Which day?",0);return nil})
            var shortcuts=[InstantCommand]()
            session.runInstant={c in shortcuts.append(c);return .init("Done")}
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            for text in ["Open a new tab","Check my calendar","Again"] {
                await send(text,to:voice)
                await session.waitForTask()
            }
            #expect(shortcuts==[.newTab])
        }
    }

    @Test func selfDirectedScheduleQuestionsStayDistinctFromTalkingToAColleague() async {
        let classifier=SpeechAudience.shared
        for phrase in ["Am I free Friday at six?","Check Friday at six. Do I have an hour?",
                       "Do I have a free hour on Thursday?","Am I available on Monday at eleven?"] {
            #expect(!(await classifier.soundsPersonal(phrase)),Comment(rawValue:phrase))
            #expect(SpokenInstruction(phrase).direct)
        }
        for phrase in ["Are you free Friday at six?","Are we meeting for coffee tomorrow?",
                       "What time are we meeting?","I told her I would be free at six"] {
            #expect(await classifier.soundsPersonal(phrase),Comment(rawValue:phrase))
        }
    }

    @Test func newAddressReplacesOnlyTheDanglingClause() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var calls=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                calls.append(input.text)
                emit("finish [answer] Ready",0)
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            await send("Write the",to:voice)
            await send("Cloudy, explain this receipt",to:voice)
            await session.waitForTask()
            #expect(calls.count==1)
            #expect(calls.first?.contains("Write the Cloudy")==false)
            #expect(calls.first?.contains("explain this receipt")==true)
        }
    }

    @Test func aMissedMiddleNeverJoinsTheTwoSurvivingEnds() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var requests=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                emit("finish [answer] Ready",0)
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            await send("Draft the",to:voice)
            #expect(!session.liveText.isEmpty)
            await send("invite for",to:voice,speaker:1)
            #expect(session.controlHint=="Missed part. Repeat the request.")
            await send("Friday",to:voice)
            await session.waitForTask()
            #expect(requests.isEmpty && session.liveText.isEmpty)
            await send("Draft the invitation for Friday",to:voice)
            await session.waitForTask()
            #expect(requests.count==1 && requests.first?.contains("Draft the invitation for Friday")==true)
        }
    }

    @Test func standaloneActionSuffixAfterAMissWaitsForAFreshTurn() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var shortcuts=[InstantCommand]()
            let session=ComposerSession(respond:{_,_,emit in emit("finish Ready",0);return nil})
            session.runInstant={c in shortcuts.append(c);return .init("Done")}
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            var now=ContinuousClock.now
            session.conversationNow={now}
            for retry in ["Cloudy, open a new tab","Open a new tab","new tab"] {
                let n=shortcuts.count
                await send("Open",to:voice)
                await send("the report in a",to:voice,speaker:1)
                await send("new tab",to:voice)
                await session.waitForTask()
                #expect(shortcuts.count==n && world.frames==0)
                if retry=="new tab" {now=now.advanced(by:.seconds(3))}
                await send(retry,to:voice)
                await session.waitForTask()
                #expect(shortcuts.count==n+1)
            }
        }
    }

    @Test func missedWordsAfterAnAddressDoNotBecomeAnIndependentShortcut() async {
        await AgentLoopTests().usingStore {store in
            for prefix in ["Cloudy","Can you","Could you","Cloudy, could you","Cloudy, open"] {
                let world=SimulatedDesktop()
                var presses=[InstantCommand]()
                let session=ComposerSession(respond:{_,_,emit in emit("finish Done",0);return nil})
                session.runInstant={command in presses.append(command);return .init("Done")}
                let voice=prepare(session,store:store,world:world)
                defer {session.unbindLiveVoice()}
                var now=ContinuousClock.now
                session.conversationNow={now}
                await send(prefix,to:voice)
                await send(prefix.hasSuffix("open") ? "the report in a" : "open the report in a",to:voice,speaker:1)
                now=now.advanced(by:.milliseconds(250))
                await send("new tab",to:voice)
                await session.waitForTask()
                #expect(presses.isEmpty && world.frames==0,Comment(rawValue:prefix))
                await send(prefix.hasSuffix("open") ? prefix+" a new tab" : prefix+" open a new tab",to:voice)
                await session.waitForTask()
                #expect(presses.count==1 && world.frames==0,Comment(rawValue:prefix))
            }
        }
    }

    @Test func matchingSpeakerStillCannotQuoteOthersIntoAnAction() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var calls=0
            let session=ComposerSession(respond:{_,_,emit in calls+=1;emit("finish Ready",0);return nil})
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            for sentence in ["In the office he said open Chrome","They told me to underline it",
                             "I usually open a new browser tab to look at the report",
                             "We just talked about a window that was too small",
                             "Can you pass me the salt?", "She asked me to open Notes",
                             "Please bring me a glass of water", "He said can you open the browser",
                             "We had a long conversation and my friend told me to click the button on the screen"] {
                await send(sentence,to:voice)
                await session.waitForTask()
                #expect(calls==0,Comment(rawValue:sentence))
            }
            let request="I am trying to compare these documents, could you make the browser half the screen?"
            await send(request,to:voice,speaker:1)
            await session.waitForTask()
            #expect(calls==0)
            _=store.set("addressVoice","1")
            await send(request,to:voice)
            await session.waitForTask()
            #expect(calls==0)
            await send("Cloudy, "+request,to:voice)
            await session.waitForTask()
            #expect(calls==1)
        }
    }
    @Test func unfamiliarOperationsAndCorrectionsCanPassWithoutANewVerbTable() async {
        let examples=["Could you duplicate this layer?", "Trim the selected clip", "Can you snap these objects to the grid?",
                      "I asked you to make the Chrome window half the screen, please fix it",
                      "I am trying to compare two pages. Please tile the browser on the right.",
                      "The window is still too big, could you please fix it?",
                      "I have a short request. Convert the selected paragraph to plain text.",
                      "Please group the current selection","Ripple delete the selected clip",
                      "I think the layout is wrong. Can you put the browser on the other side of my screen?"]
        for s in examples {
            let contextual=await SpeechAudience.shared.requestedHelp(s)
            let personal=await SpeechAudience.shared.soundsPersonal(s)
            #expect(!personal && VoiceIntent.check(s,requestInContext:contextual) == .task(s),Comment(rawValue:s))
        }
    }
    @Test func repeatedRepairKeepsTheMiddleOfTheUnfinishedGoalAndALateAnswer() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var time=ContinuousClock.now
            let qualifier="Use the existing project and leave the original on the left."
            let goal="Please arrange my windows. "+String(repeating:"I will need a lot of space for the second visual. ",count:22)
                + qualifier + String(repeating:" Leave my other apps open. ",count:45)
            var requests=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                switch requests.count {
                case 1,2:emit("finish [blocked] Window wasn’t ready",0)
                case 3:emit("finish [ask] Which side should I use",0)
                default:emit("finish [already] Current window is on the right",0)
                }
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            session.conversationNow={time}
            for text in [goal,"Please fix it","Try that again"] {
                await send(text,to:voice)
                await session.waitForTask()
            }
            session.clearTray()
            time=time.advanced(by:.seconds(74))
            await send("The right side",to:voice)
            await session.waitForTask()
            #expect(requests.count==4)
            #expect(requests.allSatisfy{$0.contains(qualifier)})
            #expect(requests.last?.contains("The right side")==true)
        }
    }

    @Test func keylessLocalTurnRunsAfterARequestNeedingAProvider() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            var attempts=0,actions=[InstantCommand]()
            let session=ComposerSession(respond:{_,_,_ in
                attempts+=1
                throw CredentialIssue.missing
            })
            session.runInstant={ command in actions.append(command);return .init("Confirmed") }
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            await send("What is on this screen?",to:voice)
            await session.waitForTask()
            #expect(attempts==1 && world.frames==1 && session.mode == .recording)
            await send("Open a new tab",to:voice)
            await session.waitForTask()
            #expect(actions==[.newTab] && attempts==1 && session.mode == .recording)
        }
    }

    @Test func repairKeepsThePreviousGoalAndStartsWithANewObservation() async {
        await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let goal="Make the Chrome tab half of the screen"
            var bodies=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                bodies.append(input.text)
                if world.frames==1 {emit("finish Unable to fit this window.",0)}
                else if world.frames==2 {emit("window left\nclick\nfinish Not yet verified",0)}
                else {emit("finish Half screen verified",0)}
                return nil
            })
            let voice=prepare(session,store:store,world:world)
            defer {session.unbindLiveVoice()}
            await send(goal,to:voice)
            await session.waitForTask()
            await send("Please fix it",to:voice)
            await session.waitForTask()
            #expect(world.frames==3 && world.performed.count==1)
            #expect(world.performed.first?.options["window"]=="left")
            #expect(bodies.last?.contains(goal)==true && bodies.last?.contains("Please fix it")==true)
        }
    }
}
#endif
