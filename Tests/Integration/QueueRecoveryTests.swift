#if SWIFT_PACKAGE
import Foundation
import AssistantCore
import AssistantControl
import AssistantScreenText
import Testing
@testable import DesktopAssistant

@MainActor struct QueueRecoveryTests {
    private struct Never:AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }
    private func options(local:Bool=false)->SettingsStore {
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        _=store.set("localFast",local ? "1":"0")
        _=store.set("effectSound","0")
        _=store.set("spokenStatus","0")
        return store
    }
    @Test func ordinaryTypedFailureRestoresDraftAndNeverRepeatsTheFailedGoal() async {
        let store=options(),world=SimulatedDesktop()
        var attempts=0
        let session=ComposerSession(respond:{ _,input,emit in
            attempts+=1
            if attempts<3 {emit("broken",0)}
            else {
                #expect(input.text.contains("Current user request \"Explain the total\""))
                emit("finish [answer] Clear\n",0)
            }
            return nil
        })
        session.injectedWorld=world;session.canRecord={true}
        session.draft="Describe the receipt"
        session.send(store)
        session.receiveSpokenTurn("Again",store:store,turn:1)
        session.receiveSpokenTurn("Explain the total",store:store,turn:2)
        await session.waitForTask()
        #expect(attempts==3 && session.answer=="Clear" && session.draft=="Describe the receipt")
        #expect(session.queuedSpeech.isEmpty && world.performed.isEmpty)
    }

    @Test func typedFailureShouldNotRefreshARecipientThatWillBeDiscarded() async {
        for queued in [false,true] {
            let store=options(),world=SimulatedDesktop()
            let profiles=AgentProfiles(owner:store.profile,defaults:PlannerMemoryDefaults(),credentials:Never())
            let hub=AgentHub(store:store,profiles:profiles)
            var afterFailure=false,lookups=0,calls=0
            hub.runningApps={[]}
            hub.foregroundPID={if afterFailure {lookups+=1};return 24}
            let session=ComposerSession(respond:{_,_,emit in
                calls+=1
                if calls==1 {afterFailure=true;throw ComposerFailure.model}
                emit("finish [answer] Clear\n",0)
                return nil
            })
            session.injectedWorld=world;session.canRecord={true};session.hub=hub
            session.onTaskEnd={_,_,_ in afterFailure=false}
            session.draft="Describe the receipt"
            session.send(store)
            if queued {session.receiveSpokenTurn("Explain the total",store:store,turn:1)}
            await session.waitForTask()
            #expect(calls==(queued ? 2:1) && session.draft=="Describe the receipt")
            #expect(lookups==0)
        }
    }

    @Test func typedSuccessMustRetainTheRightRepeatRecipient() async {
        for changed in [false,true] {
            let store=options(),world=SimulatedDesktop()
            let profiles=AgentProfiles(owner:store.profile,defaults:PlannerMemoryDefaults(),credentials:Never())
            let hub=AgentHub(store:store,profiles:profiles)
            hub.foregroundPID={24};hub.runningApps={[]}
            let session=ComposerSession(respond:{_,input,emit in
                #expect(input.text.contains("Current user request \"Describe the receipt\""))
                emit("finish [answer] Clear\n",0)
                return nil
            })
            session.injectedWorld=world;session.canRecord={true};session.hub=hub
            session.draft="Describe the receipt"
            session.send(store)
            await session.waitForTask()
            if changed {hub.foregroundPID={25}}
            session.receiveSpokenTurn("Again",store:store,turn:1)
            await session.waitForTask()
            #expect(world.frames==(changed ? 1:2) && world.performed.isEmpty && session.queuedSpeech.isEmpty)
        }
    }

    @Test func fastLocalFailureMustNotStrandWork() async {
        for kind in ["read","drawing","throw","problem"] {
            let store=options(local:true),world=SimulatedDesktop()
            var localAttempts=0,plannerAttempts=0
            let session=ComposerSession(run:{_ in
                localAttempts+=1
                if kind=="throw" {throw AgentFailure.inactive}
                return .init("Unavailable",problem:true)
            },respond:{ _,_,emit in
                plannerAttempts+=1
                emit("finish [answer] Clear\n",0)
                return nil
            })
            session.injectedWorld=world;session.canRecord={true}
            session.screenID={_ in 1}
            session.capture={_ in localAttempts+=1;throw AgentFailure.noImage}
            session.runInstant={_ in Issue.record("Unexpected shortcut");throw AgentFailure.inactive}
            let typed=kind=="read" ? "Can you see my screen?" : kind=="drawing" ? "Draw me a crown on my face" : "Search for tulips"
            session.draft=typed
            session.send(store)
            session.acceptLocalFinal("Explain the total",turn:1,store:store,accepted:.task("Explain the total"))
            await session.waitForTask()
            #expect(localAttempts==1 && session.draft==typed && !session.busy)
            #expect(plannerAttempts==1 && session.queuedSpeech.isEmpty)
        }
    }

    @Test func failedLocalFollowUpMustReleaseParkedDraft() async {
        for tail in [false,true] {
            let store=options(local:true),world=SimulatedDesktop()
            var local=0,calls=0
            let session=ComposerSession(respond:{_,_,emit in
                calls+=1
                if calls<=2 {emit("broken",0)}
                else {emit("finish [answer] Clear\n",0)}
                return nil
            })
            session.injectedWorld=world;session.canRecord={true}
            session.screenID={_ in 1}
            session.capture={_ in local+=1;throw AgentFailure.noImage}
            let typed="Describe the receipt"
            session.draft=typed
            session.send(store)
            session.receiveSpokenTurn("Can you see my screen?",store:store,turn:1)
            if tail {session.receiveSpokenTurn("Explain the total",store:store,turn:2)}
            await session.waitForTask()
            #expect(local==1 && !session.busy && world.performed.isEmpty)
            #expect(session.draft==typed)
            #expect(calls==(tail ? 3:2) && session.queuedSpeech.isEmpty)
        }
    }
}
#endif
