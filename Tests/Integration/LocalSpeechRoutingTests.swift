#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
import AssistantControl
import AssistantScreenText
@testable import DesktopAssistant

@MainActor struct LocalSpeechRoutingTests {
    private func routed(_ finals:[String],requireName:Bool=false,typed:String?=nil) async -> [InstantCommand] {
        var actions=[InstantCommand]()
        await AgentLoopTests().usingStore {store in
            _=store.set("spokenStatus","0")
            _=store.set("addressVoice",requireName ? "1":"0")
            let world=SimulatedDesktop()
            let session=ComposerSession(respond:{_,_,emit in
                Issue.record("A standalone local command reached the planner")
                emit("finish [blocked] Unexpected request",0)
                return nil
            })
            session.injectedWorld=world
            session.canRecord={true}
            session.runInstant={action in actions.append(action);return .init("Done")}
            defer {session.stop()}
            for (turn,text) in finals.enumerated() {
                session.acceptLocalFinal(text,turn:turn+1,store:store)
                await session.waitForTask()
            }
            if let typed {
                session.draft=typed
                session.send(store)
                await session.waitForTask()
            }
            #expect(world.frames==0)
        }
        return actions
    }

    @Test func restartedFinalRunsOnce() async {
        let chess=await routed(["Open","Open Chess"])
        let tab=await routed(["Open","Open a new tab"])
        #expect(chess == [.open("Chess")])
        #expect(tab == [.shortcut(.newTab)])
    }

    @Test func wakePreferenceAndRepeatedAddress() async {
        let ignored=await routed(["Open","Open a new tab"],requireName:true)
        let addressed=await routed(["Cloudy, open","Cloudy, open a new tab"],requireName:true)
        let restarted=await routed(["Cloudy, open","Open a new tab"],requireName:true)
        let split=await routed(["Cloudy, open","a new tab"],requireName:true)
        #expect(ignored.isEmpty)
        #expect(addressed == [.shortcut(.newTab)])
        #expect(restarted == [.shortcut(.newTab)])
        #expect(split == [.shortcut(.newTab)])
    }

    @Test func literalAndCompoundPrefixesCannotRestart() {
        for prefix in ["Type","Cloudy, dictate","Write","Search for","Open the report and open"] {
            #expect(!ComposerSession.repeatsOpening(prefix,with:"Open Chess"))
        }
        #expect(!ComposerSession.repeatsOpening("Open",with:"Open a new tab and search"))
        #expect(!ComposerSession.repeatsOpening("Open",with:"Open \"Chess\""))
    }

    @Test func pendingWindowQuestionOnlyOwnsTheChoice() {
        #expect(ComposerSession.answersWindowQuestion("In Chrome"))
        #expect(ComposerSession.answersWindowQuestion("the second one"))
        #expect(!ComposerSession.answersWindowQuestion("In Chrome, open a new tab"))
        #expect(!ComposerSession.answersWindowQuestion("On Safari, open a new tab\n"))
    }

    @Test func acceptedPoliteTurnsUseTheSameLocalRouteAsTyping() async {
        let actions=await routed(["Um, could you please open a new tab?", "Just open Chess, thanks.",
                                  "Okay, now open a new tab in Chrome.", "Open, open Notes."])
        #expect(actions == [.newTab,.open("Chess"),.shortcut(.newTab,target:.chrome),.open("Notes")])
        for other in ["I told him to open Notes.", "Just type open Notes.", "Don't open Notes.",
                      "Open a new tab and read it", "Now open a new tab in the background",
                      "Open “Notes”", "Just quit Chess.", "Just open a new tab\nand wait"] {
            #expect(ComposerSession.spokenLaunch(other) == nil)
        }
    }

    @Test func handledAudioCannotRepeatATaskOrSuppressAnotherRealTurn() async {
        let input=VoiceSession()
        input.personalSpeech={_ in false}
        var turns=[String]()
        input.onWords={_,value in turns.append(value)}
        input.enqueueCaption("Open Notes",final:true,audio:nil,endingAt:12000)
        input.enqueueCaption("Open Notes",final:true,audio:nil,endingAt:12000)
        input.enqueueCaption("Open Chess",final:true,audio:nil,endingAt:24000)
        input.enqueueCaption("Stop",final:false,audio:nil,endingAt:16000)
        input.enqueueCaption("Stop",final:true,audio:nil,endingAt:16000)
        input.enqueueCaption("Open Notes",final:true,audio:nil,endingAt:36000)
        await input.waitForCaptions()
        #expect(turns==["Open Notes","Open Chess","Open Notes"])
    }

    @Test func typedTrailingWhitespaceKeepsInstantRouting() async {
        let tab=await routed([],typed:"Open a new tab \r\n")
        let chess=await routed([],typed:"Open Chess\t\n")
        #expect(tab == [.shortcut(.newTab)])
        #expect(chess == [.open("Chess")])
    }
}
#endif
