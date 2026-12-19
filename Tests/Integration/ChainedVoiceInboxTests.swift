#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct ChainedVoiceInboxTests {
    private struct NoCredentials: AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }

    // Hold the first observation until cancellation so the game never reaches a planner.
    @MainActor private final class PendingGame: WindowSurface {
        func readWindow() async throws -> WindowSample {
            try await Task.sleep(for:.seconds(60))
            throw CancellationError()
        }
        func press(_ index:Int) async throws {Issue.record("Unexpected press")}
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected edit")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {}
    }

    @Test func fourthTurnOpensInactiveChromeAndFailuresDoNotStrandLaterSpeech() async throws {
        let memory=PlannerMemoryDefaults(), world=SimulatedDesktop()
        let store=SettingsStore(defaults:memory)
        try #require(store.set("effectSound","0") && store.set("spokenStatus","0"))
        try #require(store.value("workMode")=="Foreground") // Automatic
        let profiles=AgentProfiles(owner:store.profile,defaults:memory,credentials:NoCredentials())
        let hub=AgentHub(store:store,profiles:profiles){_ in PendingGame()}
        let chess=WindowWorkspace.Choice(id:7,pid:41,name:"Chess")
        let goal="Play a game in Chess while I work", tab="Open a new tab in Chrome"
        var lookups=0, tabCalls=0, shortcuts=[InstantCommand]()
        hub.foregroundPID={89}
        hub.runningApps={[(89,"Safari"),(41,"Chess"),(42,"Google Chrome")]}
        hub.findTarget={ request in
            lookups+=1
            #expect(request.terms==SpokenInstruction(goal).body)
            return try request.choose([chess])
        }
        hub.openBackgroundTab={ host,pid in
            #expect(host == .chrome && pid==42)
            tabCalls+=1
            switch tabCalls {
            case 2:throw WindowWorkspace.Failure.stale
            case 3:return .init("Tab unverified",problem:true)
            default:return .init("Opened in Chrome")
            }
        }
        var prompts=[String](), turns=[Int]()
        let session=ComposerSession(respond:{ _,input,emit in
            prompts.append(String(input.text.prefix(while:{!$0.isNewline})))
            if prompts.count==1 {throw ComposerFailure.model}
            emit("finish [answer] Recovered\n",0)
            return nil
        })
        session.hub=hub
        session.injectedWorld=world
        session.runInstant={ action in shortcuts.append(action);return .init("Foreground") }
        session.capture={_ in Issue.record("Unexpected capture");throw CancellationError()}
        session.readScreen={_ in Issue.record("Unexpected screen read");throw CancellationError()}
        session.canRecord={true}
        let voice=VoiceSession()
        session.bindLiveVoice(voice,store:store,checkAccess:{_ in nil})
        voice.onWords={ [weak voice,weak session] turn,text in
            turns.append(turn)
            session?.acceptLocalFinal(text,turn:turn,store:store,accepted:voice?.acceptedDirective)
        }
        defer {session.unbindLiveVoice();hub.shutdown()}
        @MainActor func say(_ text:String) {voice.receiveCaption(text,final:true)}
        @MainActor func drain() async {
            await session.waitForTask()
            #expect(session.autoAsk && session.mode == .recording && !session.agentActive)
            #expect(session.draft.isEmpty && session.queuedSpeech.isEmpty)
        }

        for text in ["Open a new tab","Go to the previous tab"] {say(text);await drain()}
        say(goal)
        say(tab) // Fourth final arrives before the game lookup can finish.
        #expect(session.queuedSpeech == [tab])
        await drain()
        let game=try #require(hub.controlledTask)
        #expect(game.target==chess && game.request==goal && hub.pinned==nil)
        #expect(tabCalls==1 && lookups==1 && session.answer=="Opened in Chrome", "Turn 4 must use hub.openBackgroundTab")
        #expect(shortcuts == [.newTab,.previousTab] && prompts.isEmpty && world.frames==0)

        say("Go faster")
        #expect(game.pace == .faster)
        say(tab)
        say("Go to the next tab")
        #expect(session.queuedSpeech == ["Go to the next tab"])
        await drain()
        #expect(hub.activity.entries.contains {$0.state == .failed && $0.issue == .workspace(.stale)})
        #expect(tabCalls==2 && shortcuts.last == .nextTab)
        say(tab);await drain()
        #expect(hub.activity.entries.first?.state == .unverified && tabCalls==3)
        say(tab);await drain()
        #expect(tabCalls==4 && session.answer=="Opened in Chrome")
        #expect(shortcuts == [.newTab,.previousTab,.nextTab])
        #expect(hub.controlledTask === game && !game.paused && game.calls==0)
        #expect(lookups==1 && prompts.isEmpty && world.frames==0)
        say("Cancel")
        #expect(!game.active && hub.running==0)

        let questions=["Describe the receipt","Explain the total"]
        for question in questions {say(question)}
        await drain()
        #expect(prompts == questions.map {"Current user request \(String(reflecting:$0))"})
        #expect(session.answer=="Recovered" && world.performed.isEmpty)
        #expect(turns == Array(1...12))
    }
}
#endif
