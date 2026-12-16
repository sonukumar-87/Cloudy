#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

/// These are typed fixtures at the local caption boundary, with no speech,
/// microphone access, user enrollment or network transport.
@MainActor struct LongRequestTests {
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
