#if SWIFT_PACKAGE
import Foundation
import CoreMedia
import Speech
import Testing
import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct LiveGuidanceTests {
    private func setup(_ body:(SettingsStore, SimulatedDesktop) async throws -> Void) async rethrows {
        let id = "cloudy.tests.guidance."+UUID().uuidString
        let defaults = UserDefaults(suiteName:id)!
        defer {defaults.removePersistentDomain(forName:id)}
        let store = SettingsStore(defaults:defaults)
        _ = store.set("effectSound","0")
        _ = store.set("localFast","0")
        try await body(store,SimulatedDesktop())
    }
    @discardableResult private func connect(_ session:ComposerSession,_ store:SettingsStore,_ world:SimulatedDesktop,_ voice:VoiceSession = VoiceSession()) -> VoiceSession {
        session.canRecord = {true}
        session.injectedWorld = world
        session.connectVoicePolicy(voice,store:store)
        voice.onWords = { [weak session] n,text in session?.acceptLocalFinal(text,turn:n,store:store) }
        return voice
    }
    @Test func captionRangesKeepOnlyUncommittedAudioWithoutDroppingIntentionalRepeats() {
        func span(_ a:Int64,_ b:Int64) -> CMTimeRange {
            .init(start:.init(value:a,timescale:1000),end:.init(value:b,timescale:1000))
        }
        func timed(_ words:String,_ start:Int64,_ end:Int64)->AttributedString {
            var chunk=AttributedString(words)
            chunk.audioTimeRange=span(start,end)
            return chunk
        }
        var range=CaptionBoundary()
        let prior = timed("Play chess and win now. ",0,3000)
        let request = "Close it and open Chrome"
        let full = prior + timed(request,3200,5200)
        #expect(full.characters.count == 48)
        #expect(range.portion(prior,range:span(0,3000),final:true) == "Play chess and win now.")
        #expect(range.portion(prior,range:span(0,3000),final:false) == nil)
        #expect(range.portion(prior+timed("Close it",3200,4100),range:span(0,4100),final:false) == "Close it")
        #expect(range.portion(full,range:span(0,5200),final:true) == request)
        #expect(range.portion(full,range:span(0,5200),final:true) == nil)
        #expect(range.portion(timed(request,5400,8300),range:span(5400,8300),final:true) == request)
        #expect(range.portion(timed("Don't",8250,8800)+timed(" close it",8800,9800),range:span(8250,9800),final:true) == "Don't close it")
        #expect(range.portion("Stop",range:.invalid,final:true) == "Stop")
    }
    @Test func aNewVoiceRequestDoesNotRequireCancellingAPausedTaskFirst() async {
        for words in ["Close it and open Chrome","I need to stop playing. Close it and open Chrome",
                      "Change the current task. Close it and open Chrome","Show the other window"] {
            await setup {store,world in
                var requests=[String]()
                let session=ComposerSession(respond:{_,input,emit in
                    requests.append(input.text)
                    emit("finish Verified",0)
                    return nil
                })
                let voice=connect(session,store,world)
                voice.receiveCaption("Play chess and win",final:true)
                session.pauseControl()
                voice.receiveCaption("After this explain the screen",final:true)
                voice.receiveCaption(words,final:false)
                #expect(session.pausedRequest == "Play chess and win")
                #expect(session.queuedSpeech == ["explain the screen"])
                voice.receiveCaption(words,final:true)
                #expect(session.pausedRequest == nil,Comment(rawValue:words))
                await session.waitForTask()
                #expect(requests.count == 2)
                #expect(requests.first?.hasPrefix("Current user request \"\(words)\"") == true)
                #expect(requests.first?.contains("Play chess and win") == true)
                #expect(requests.last?.contains("explain the screen") == true)
                #expect(session.queuedSpeech.isEmpty && !session.agentActive)
            }
        }
    }
    @Test func aLongerInstructionHoldsAnOldClickAndDoesNotWaitBehindProgress() async {
        await setup {store,world in
            let voice=VoiceSession()
            var goals=[String]()
            let words="I need to stop playing. Close it and open Chrome"
            let session=ComposerSession(respond:{_,input,emit in
                goals.append(input.text)
                switch goals.count {
                case 1:emit("inspect\n",0)
                case 2:
                    voice.receiveCaption("I need to stop playing",final:false)
                    emit("click\n",0)
                    try? await Task.sleep(for:.milliseconds(30))
                    #expect(world.performed.isEmpty)
                    voice.receiveCaption(words,final:true)
                    emit("click\nfinish old",1)
                default:emit("finish Verified",0)
                }
                return nil
            })
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(goals.count == 3 && goals.last?.hasPrefix("Current user request \"\(words)\"") == true)
            #expect(world.performed.isEmpty && session.queuedSpeech.isEmpty)
        }
    }
    @Test func spokenWaitWithAConstraintUpdatesTheCurrentGoalDuringPlanning() async {
        await setup {store,world in
            let voice=VoiceSession()
            var goals=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                goals.append(input.text)
                if goals.count==1 {
                    voice.receiveCaption("Wait",final:false)
                    emit("click\n",0)
                    for _ in 0..<10 {await Task.yield()}
                    #expect(world.performed.isEmpty)
                    voice.receiveCaption("Wait, keep the title. Change only the second paragraph.",final:true)
                    emit("finish Old reply",0)
                } else {
                    emit("finish [answer] Revision noted",0)
                }
                return nil
            })
            connect(session,store,world,voice)
            voice.receiveCaption("Review my draft",final:true)
            await session.waitForTask()
            #expect(goals.count==2)
            #expect(goals.last?.hasPrefix("Current user request \"Review my draft Wait, keep the title.") == true)
            #expect(goals.last?.contains("Change only the second paragraph.") == true)
            #expect(world.performed.isEmpty && session.queuedSpeech.isEmpty)
            #expect(session.answer=="Revision noted")
            #expect(SpokenInstruction("Wait").plan == .pause)
            #expect(SpokenInstruction("Wait for the page to load").plan == .ordinary)
            #expect(SpokenInstruction("Wait, close it instead").plan == .replace)
        }
    }

    @Test func partialHoldSurvivesRevisionsAndExpiresOnlyOnAbandonment() {
        let voice=VoiceSession()
        var holds=[Bool]()
        voice.reception={text,_ in .init(accept:text != "noise",hold:text=="Close")}
        voice.holdChanged={holds.append($0)}
        voice.receiveCaption("Close",final:false)
        voice.receiveCaption("Could",final:false)
        voice.receiveCaption("noise",final:false)
        voice.abandonStalePreview(quiet:false,at:.now.advanced(by:.seconds(4)))
        #expect(holds == [true])
        voice.abandonStalePreview(quiet:true,at:.now.advanced(by:.seconds(4)))
        #expect(holds == [true,false])
        voice.receiveCaption("Close",final:false)
        voice.receiveCaption("noise",final:true)
        #expect(holds == [true,false,true,false])
    }
    @Test func revisedPartialThenPauseAndFinalCannotStrandTheNewGoal() async {
        await setup {store,world in
            let voice=VoiceSession()
            let next="I need to stop playing. Close it and open Chrome"
            var goals=[String]()
            var pause:(()->Void)?
            let session=ComposerSession(respond:{_,input,emit in
                goals.append(input.text)
                if goals.count==1 {
                    emit("move 23,45\n",0)
                    for _ in 0..<80 where world.performed.isEmpty {await Task.yield()}
                    #expect(world.performed.map(\.kind)==[.move])
                    voice.receiveCaption("I need to stop",final:false)
                    voice.receiveCaption("I",final:false)
                    emit("click\n",0)
                    try? await Task.sleep(for:.milliseconds(38))
                    #expect(world.performed.map(\.kind)==[.move])
                    pause?()
                    voice.receiveCaption(next,final:true)
                    emit("click\nfinish old",0)
                } else {emit("finish Switched",0)}
                return nil
            })
            pause={ [weak session] in session?.pauseControl() }
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(goals.count==2 && goals.last?.hasPrefix("Current user request \"\(next)\"")==true)
            #expect(goals.last?.contains("Example")==true)
            #expect(world.performed.map(\.kind)==[.move])
            #expect(session.pausedRequest==nil && session.queuedSpeech.isEmpty)
        }
    }
    @Test func cancelDuringPartialDoesNotPassTheHoldToAScheduledTask() async {
        await setup {store,world in
            let voice=VoiceSession()
            var cancel:(()->Void)?
            var requests=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                if requests.count == 1 {
                    voice.receiveCaption("After this explain the screen",final:true)
                    voice.receiveCaption("Close it",final:false)
                    cancel?()
                    emit("click\n",0)
                } else {emit("finish Explanation",0)}
                return nil
            })
            cancel={ [weak session] in session?.cancelOne(store) }
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess",final:true)
            for _ in 0..<100 where requests.count < 2 {try? await Task.sleep(for:.milliseconds(5))}
            #expect(requests.count == 2)
            voice.receiveCaption("He said close it",final:true)
            await session.waitForTask()
            #expect(requests.last?.hasPrefix("Current user request \"explain the screen\"")==true)
            #expect(world.performed.isEmpty && session.queuedSpeech.isEmpty)
        }
    }
    @Test func controlsBelongToTheCurrentTurn() {
        let pairs:[(String,SpokenInstruction.Plan)] = [
            ("Cloudy, you know what, close the app. I don't want to play anymore and open Chrome.",.replace),
            ("Can you close it?",.replace),("No, stop and switch to Notes",.replace),
            ("Stop playing.",.cancel), ("I don’t want to play anymore",.cancel),
            ("Actually open my calendar instead",.replace),("Go faster",.pace(.faster)),
            ("Cloudy, can you work a bit quicker please?",.pace(.faster)),("faster",.pace(.faster)),
            ("Speed it up",.pace(.faster)),("Go back to normal speed",.pace(.normal)),
            ("Slow down",.pace(.slower)),("Hold on",.pause),("Keep going",.resume),
            ("After this close it",.later("close it")),("When you're done, open Chrome.",.later("open Chrome.")),
            ("After you finish the match, write a list",.later("write a list")),
            ("After this",.later("")),("Don't close it",.clarify),
            ("Write the words stop and close it",.ordinary),("Search how to go faster",.ordinary)
        ]
        for (words,plan) in pairs {#expect(SpokenInstruction(words).plan == plan, Comment(rawValue:words))}
    }
    @Test func aWindowNameCanComeBeforeTheInstruction() {
        for words in ["In Chrome open a new tab","On the current display, underline the heading",
                      "Underline it","Could you underline the selection?","Circle this",
                      "Can you zoom in?", "Bold the selected text","Annotate the diagram",
                      "In the document can you please center this paragraph?"] {
            #expect(VoiceIntent.check(words,conversational:true) == .task(words),Comment(rawValue:words))
        }
        for words in ["In the office he said open Chrome","In the morning we open the store",
                      "On vacation I told them to go faster","They told me to underline it"] {
            #expect(VoiceIntent.check(words,conversational:true) == .ignore,Comment(rawValue:words))
        }
        #expect(SpokenInstruction("After this underline the heading").plan == .later("underline the heading"))
    }
    @Test func editingAndVisualUnderlinesTakeDifferentModelActionsWithoutMovingThePointer() async {
        await setup {store,world in
            var goals = [String]()
            let session = ComposerSession(respond:{_,input,emit in
                goals.append(String(input.text.prefix(100)))
                switch world.frames {
                case 1:emit("hold command\npress u\nrelease\n",0)
                case 2:emit("finish Underlined",0)
                default:emit("line 130,240,285,240 #FFE026 width 3\nfinish Marked",0)
                }
                return nil
            })
            let voice = connect(session,store,world)
            voice.receiveCaption("Underline the selected text",final:true)
            await session.waitForTask()
            voice.receiveCaption("Underline the heading on screen without editing",final:true)
            await session.waitForTask()
            #expect(goals.count == 3)
            #expect(goals.first?.contains("Underline the selected text") == true)
            #expect(goals.last?.contains("without editing") == true)
            #expect(world.performed.map(\.kind) == [.hold,.press,.release,.line])
        }
    }
    @Test func spokenTabAfterChessProgressUsesOneShortcutAndDiscardsStaleClicks() async {
        await setup {store,world in
            let voice=VoiceSession()
            var instant=[InstantCommand]()
            let session=ComposerSession(respond:{_,_,emit in
                switch world.frames {
                case 1:emit("inspect\n",0)
                case 2:
                    voice.receiveCaption("Open the new tab",final:true)
                    emit("click\nfinish Old",0)
                default:Issue.record("The standalone tab request should use the local keyboard path")
                }
                return nil
            })
            session.runInstant={action in instant.append(action);return .init("Opened")}
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(world.frames==2 && world.performed.isEmpty)
            #expect(instant == [.newTab] && !session.agentActive && session.queuedSpeech.isEmpty)
        }
    }
    @Test func shortcutFallbackRequiresProofThatNoInputWasSent() async {
        for (phrase,action) in [("Go back",InstantCommand.back),("Open the new tab",.newTab),
                                 ("Open a new tab in Chrome",.shortcut(.newTab,target:.chrome))] {
            for safeToRetry in [true,false] {
                await setup {store,world in
                    var requests=0,keys=0
                    let session=ComposerSession(respond:{_,input,emit in
                        requests+=1
                        #expect(input.image != nil && input.text.contains(phrase))
                        emit("finish Look at the browser",0)
                        return nil
                    })
                    session.runInstant={received in
                        #expect(received == action)
                        keys+=1
                        if safeToRetry {throw InstantCommand.Fallback.needsAgent}
                        throw AgentFailure.stale
                    }
                    let voice=connect(session,store,world)
                    voice.receiveCaption(phrase,final:true)
                    await session.waitForTask()
                    #expect(keys==1)
                    #expect(requests == (safeToRetry && action == .back ? 1:0) && world.frames==requests)
                    #expect(!session.agentActive && !session.busy && world.performed.isEmpty)
                }
            }
        }
    }
    @Test func switchingAppsAfterProgressDoesNotWaitBehindTheOldTask() async {
        await setup {store,world in
            let voice = VoiceSession()
            var opened = [InstantCommand]()
            let session = ComposerSession(respond:{_,input,emit in
                switch world.frames {
                case 1:emit("inspect\n",0)
                case 2:
                    voice.receiveCaption("After this",final:true)
                    voice.receiveCaption("open Calendar",final:true)
                    voice.receiveCaption("Open",final:false)
                    emit("click\n",0)
                    try? await Task.sleep(for:.milliseconds(25))
                    #expect(world.performed.isEmpty)
                    voice.receiveCaption("Open Notes",final:true)
                    emit("click\nfinish Old",0)
                default:Issue.record("Unexpected model call. A complete installed app request is local.")
                    emit("finish Finished",0)
                }
                return nil
            })
            session.runInstant = { item in opened.append(item);return .init("Activated") }
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(opened == [.open("Notes"),.open("Calendar")])
            #expect(world.frames == 2 && world.performed.isEmpty)
            #expect(session.queuedSpeech.isEmpty && !session.busy && session.pausedRequest == nil)
        }
    }
    @Test func noConversationalFloodAndAnExplicitAddressWins() {
        for words in ["I told him to close it","He said go faster","I saw a film yesterday","She asked me to stop",
                      "Thank you for watching","Are you coming home?","Tell him to open Chrome","Can you pass me the salt?",
                      "You should go faster","I was talking to someone else","What did he tell you?"] {
            #expect(VoiceIntent.check(words,conversational:true) == .ignore,Comment(rawValue:words))
        }
        #expect(VoiceIntent.check("Open Notes",conversational:true,background:true) == .ignore)
        #expect(VoiceIntent.check("Cloudy open Notes",conversational:true,background:true) == .task("Cloudy open Notes"))
        #expect(VoiceIntent.check("Stop",requireName:true,background:true) == .cancel)
        #expect(VoiceIntent.check("open Notes",requireName:true,conversational:true) == .ignore)
        #expect(VoiceIntent.check("go faster",conversational:true) == .task("go faster"))
    }
    @Test func commandReplacesInFlightTurnBeforeExplicitDeferredWork() async {
        await setup { store,world in
            var requests:[String] = []
            var local:[InstantCommand] = []
            let voice = VoiceSession()
            let session = ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                if requests.count == 1 {
                    voice.receiveCaption("after this",final:true)
                    voice.receiveCaption("open Notes",final:true)
                    voice.receiveCaption("He said open something else",final:true)
                    voice.receiveCaption("Cloudy, go faster",final:true)
                    voice.receiveCaption("Close it",final:false)
                    emit("click\n",1)
                    try? await Task.sleep(for:.milliseconds(25))
                    #expect(world.performed.isEmpty)
                    voice.receiveCaption("Close it and open Chrome",final:true)
                    // Even an uncooperative obsolete stream may never act again.
                    emit("move 33,44\nclick\nfinish stale",2)
                } else {emit("finish Switched",0)}
                return nil
            })
            session.runInstant = { c in local.append(c);return .init("Completed") }
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(requests.count == 2)
            #expect(requests.last?.contains("Current user request \"Close it and open Chrome\"") == true)
            #expect(requests.last?.contains("Example") == true)
            #expect(requests.last?.contains("Play chess and win") == true)
            #expect(world.performed.isEmpty)
            #expect(local == [.open("Notes")])
            #expect(session.queuedSpeech.isEmpty && !session.agentActive)
        }
    }
    @Test func longBoardTaskTakesPaceThenRedirectsAheadOfTwoQuietFollowUps() async {
        await setup {store,world in
            let voice=VoiceSession()
            var goals=[String]()
            var shortcuts=[InstantCommand]()
            let session=ComposerSession(respond:{ _,input,emit in
                let step=world.frames
                goals.append(String(input.text.prefix(110)))
                if step<=50 {
                    #expect(input.text.hasPrefix("Current user request \"Play chess and win\""))
                    if step == 8 {voice.receiveCaption("After this open Notes",final:true)}
                    if step == 14 {voice.receiveCaption("Go faster",final:true)}
                    if step > 14 {#expect(input.text.contains("faster execution"))}
                    if step == 30 {voice.receiveCaption("When you're done explain the diagram",final:true)}
                    if step == 41 {voice.receiveCaption("And then they went home",final:true)}
                    if step<50 {emit("inspect",0)}
                    else {
                        voice.receiveCaption("Close the app",final:false)
                        emit("click\n",0)
                        await Task.yield()
                        voice.receiveCaption("Close the app. I don't want to play anymore and open Chrome.",final:true)
                        emit("click\nfinish old",1)
                    }
                } else {
                    #expect(!input.text.contains("faster execution"))
                    emit("finish Verified",0)
                }
                return nil
            })
            session.runInstant = { command in shortcuts.append(command);return .init("Verified") }
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(goals.count == 52)
            #expect(goals.dropFirst(50).first?.contains("Close the app.") == true)
            #expect(shortcuts == [.open("Notes")])
            #expect(goals.last?.contains("explain the diagram") == true)
            #expect(!world.performed.contains(where:{$0.kind == .click}))
            #expect(session.queuedSpeech.isEmpty && !session.agentActive)
        }
    }
    @Test func speedDoesNotStartAnotherTaskAndNeverEditsThePaidTier() async {
        await setup {store,world in
            var requests:[String] = []
            let voice = VoiceSession()
            let initial = store.value("speed")
            let session = ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                if requests.count == 1 {
                    voice.receiveCaption("Go faster.",final:true)
                    emit("move 30,25\ninspect",0)
                } else {emit("finish Verified",0)}
                return nil
            })
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(requests.count == 2)
            #expect(requests.allSatisfy{$0.hasPrefix("Current user request \"Play chess and win\"")})
            #expect(requests.last?.contains("faster execution") == true)
            #expect(store.value("speed") == initial)
            #expect(session.queuedSpeech.isEmpty)
            #expect(world.performed.map(\.kind) == [.move])
        }
    }
    @Test func alreadyPausedCanBeReplacedOrResumedAndAmended() async {
        await setup {store,world in
            var requests:[String] = []
            let session = ComposerSession(respond:{_,input,emit in
                requests.append(input.text)
                emit("finish Completed",0)
                return nil
            })
            let voice = connect(session,store,world)
            voice.receiveCaption("Play chess",final:true)
            voice.receiveCaption("Hold on",final:true)
            #expect(session.pausedRequest == "Play chess")
            voice.receiveCaption("Go faster",final:true)
            voice.receiveCaption("and win the match",final:true)
            voice.receiveCaption("Resume",final:true)
            await session.waitForTask()
            #expect(requests.count == 1)
            #expect(requests.first?.contains("Play chess and win the match") == true)
            #expect(requests.first?.contains("faster execution") == true)
            voice.receiveCaption("Play chess",final:true)
            session.pauseControl()
            voice.receiveCaption("close it",final:true)
            await session.waitForTask()
            #expect(requests.count == 2 && requests.last?.contains("Current user request \"close it\"") == true)
            #expect(session.pausedRequest == nil)
        }
    }
    @Test func spokenRedirectAcrossFourBreathsNeverQueuesItsPreambleOrCancelsItself() async {
        await setup {store,world in
            var requests=[String]()
            let voice=VoiceSession()
            let session=ComposerSession(respond:{ _,input,emit in
                requests.append(input.text)
                if requests.count == 1 {
                    voice.receiveCaption("You know what",final:true)
                    voice.receiveCaption("Close it.",final:true)
                    voice.receiveCaption("I don't want to play anymore.",final:true)
                    voice.receiveCaption("and open Chrome",final:true)
                    emit("move 58,42\nclick\nfinish old",0)
                } else {emit("finish Verified",0)}
                return nil
            })
            connect(session,store,world,voice)
            voice.receiveCaption("Play chess and win",final:true)
            await session.waitForTask()
            #expect(requests.count == 2)
            #expect(requests.last?.contains("Close it and open Chrome") == true)
            #expect(requests.last?.contains("Play chess and win") == true)
            #expect(world.performed.isEmpty && session.queuedSpeech.isEmpty)
            #expect(session.pausedRequest == nil)
        }
    }
    @Test func danglingRedirectRetainsItsObjectAndExplicitStopAlwaysWins() async {
        await setup {store,world in
            var requests=[String]()
            let session=ComposerSession(respond:{ _,input,emit in
                requests.append(input.text)
                emit("finish Verified",0)
                return nil
            })
            let voice=connect(session,store,world)
            voice.receiveCaption("Play chess and win",final:true)
            voice.receiveCaption("Close the app and",final:true)
            voice.receiveCaption("and open",final:true)
            #expect(session.pausedRequest == "Play chess and win")
            voice.receiveCaption("Chrome",final:true)
            await session.waitForTask()
            #expect(requests.count == 1 && requests.first?.contains("Close the app and open Chrome") == true)
            voice.receiveCaption("Play chess and win",final:true)
            voice.receiveCaption("Close it",final:true)
            voice.receiveCaption("Stop",final:true)
            await session.waitForTask()
            #expect(!session.agentActive && session.queuedSpeech.isEmpty && requests.count == 1)
        }
    }
    @Test func deferredObjectDoesNotConsumeAConversationOrBlockImmediatePace() async {
        await setup {store,world in
            let session=ComposerSession(respond:{_,_,emit in emit("finish Verified",1);return nil})
            var instant=[InstantCommand]()
            session.runInstant = { item in instant.append(item);return .init("Ready") }
            let voice=connect(session,store,world)
            voice.receiveCaption("Play chess",final:true)
            voice.receiveCaption("After this open",final:true)
            voice.receiveCaption("and then he said go there",final:true)
            voice.receiveCaption("Notes",final:true)
            #expect(session.queuedSpeech == ["open Notes"])
            voice.receiveCaption("go faster",final:true)
            voice.receiveCaption("and then we all went home",final:true)
            #expect(session.queuedSpeech == ["open Notes"])
            await session.waitForTask()
            #expect(instant == [.open("Notes")])
        }
    }
    @Test(arguments:["Wait, keep the title.","Hold on, don't click Save."])
    func currentConstraintBypassesRecentDeferredSpeech(_ constraint:String) async {
        await setup {store,world in
            let voice=VoiceSession()
            var goals=[String](),shortcuts=[InstantCommand]()
            let session=ComposerSession(respond:{_,input,emit in
                goals.append(input.text)
                if goals.count==1 {
                    voice.receiveCaption("After this open a new tab",final:true)
                    voice.receiveCaption("Wait",final:false)
                    emit("click\n",0)
                    voice.receiveCaption(constraint,final:true)
                    emit("finish Old reply",1)
                } else {emit("finish [answer] Updated",0)}
                return nil
            })
            session.runInstant={shortcuts.append($0);return .init("Done")}
            connect(session,store,world,voice)
            voice.receiveCaption("Review my draft",final:true)
            await session.waitForTask()
            #expect(goals.count==2)
            let revised=String(reflecting:"Review my draft "+constraint)
            #expect(goals.last?.hasPrefix("Current user request "+revised)==true)
            #expect(world.performed.isEmpty && shortcuts == [.newTab] && session.queuedSpeech.isEmpty)
        }
    }

    @Test func ordinaryContinuationStillQualifiesTheQueuedRequest() async {
        await setup {store,world in
            let session=ComposerSession(respond:{_,_,emit in emit("finish Done",0);return nil})
            let voice=connect(session,store,world)
            voice.receiveCaption("Review my draft",final:true)
            voice.receiveCaption("Pause",final:true)
            voice.receiveCaption("After this explain the result",final:true)
            voice.receiveCaption("And keep it short",final:true)
            #expect(session.pausedRequest=="Review my draft")
            #expect(session.queuedSpeech==["explain the result And keep it short"])
            voice.receiveCaption("Cancel everything",final:true)
            await session.waitForTask()
            #expect(world.performed.isEmpty && session.queuedSpeech.isEmpty)
        }
    }

    @Test(arguments:["and write a shopping list.","And write a shopping list."])
    func splitRequestKeepsItsDestinationAfterForegroundProgress(_ continuation:String) async {
        await setup {store,world in
            let voice=VoiceSession()
            var goals=[String]()
            let session=ComposerSession(respond:{_,input,emit in
                goals.append(input.text)
                switch goals.count {
                case 1:emit("inspect\n",0)
                case 2:
                    voice.receiveCaption("Open Notes and.",final:true)
                    voice.receiveCaption(continuation,final:true)
                    emit("click\nfinish Old reply",0)
                default:emit("finish [answer] Updated",0)
                }
                return nil
            })
            connect(session,store,world,voice)
            voice.receiveCaption("Review my draft",final:true)
            await session.waitForTask()
            #expect(goals.count==3)
            #expect(goals.last?.hasPrefix("Current user request \"Open Notes and write a shopping list.\"")==true)
            #expect(session.pausedRequest==nil && session.queuedSpeech.isEmpty && world.performed.isEmpty)
        }
    }

    @Test func idleMicAndUnrelatedSpeechNeverInterruptOrScheduleWork() async {
        await setup {store,world in
            let session = ComposerSession(respond:{_,_,emit in emit("finish Done",0);return nil})
            let voice = connect(session,store,world)
            var barge = 0
            voice.onBarge = {barge += 1}
            voice.receiveCaption("He said to",final:false)
            voice.receiveCaption("He said to close the app",final:true)
            voice.receiveCaption("I saw a movie",final:true)
            #expect(world.frames == 0 && session.queuedSpeech.isEmpty && !session.busy && barge == 0)
            voice.receiveCaption("Explain the display",final:true)
            voice.receiveCaption("after this, draw a star",final:true)
            voice.receiveCaption("after that, open a new tab",final:true)
            #expect(session.queuedSpeech == ["draw a star","open a new tab"])
            #expect(!session.listeningStatus.contains("queued"))
            session.clearLater?()
            await session.waitForTask()
            #expect(session.queuedSpeech.isEmpty && world.frames == 1)
        }
    }
}
#endif
