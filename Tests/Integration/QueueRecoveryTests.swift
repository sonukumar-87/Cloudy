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
    @Test(arguments:["unverified","throw","verified","cancelled"],[false,true])
    func deferredTabActionRequiresTheBrowserHandoff(_ outcome:String,_ scheduled:Bool) async throws {
        let store=options(),world=SimulatedDesktop()
        let session=ComposerSession()
        defer {session.stop()}
        session.injectedWorld=world
        session.canRecord={true}
        var actions=[InstantCommand]()
        let goal="Visit docs.example/Guide in Safari"
        let visit=InstantCommand.website(try #require(BrowserDestination.parse(goal)))
        session.runInstant={ command in
            actions.append(command)
            if command==visit {
                if outcome=="throw" {throw AgentFailure.inactive}
                return .init("Browser fixture",problem:outcome=="unverified")
            }
            return .init("Shortcut fixture")
        }
        session.receiveSpokenTurn(goal,store:store,turn:1)
        session.receiveSpokenTurn("After this, close this tab",store:store,turn:2)
        session.receiveSpokenTurn(scheduled ? "After this, Open a new tab":"Open a new tab",store:store,turn:3)
        try #require(session.queuedSpeech==["close this tab","Open a new tab"])
        if outcome=="cancelled" {session.receiveSpokenTurn("Stop",store:store,turn:4)}
        await session.waitForTask()
        let expected:[InstantCommand]=outcome=="cancelled" ? [.newTab] :
            outcome=="verified" ? [visit,.closeTab,.newTab]:[visit,.newTab]
        #expect(actions==expected)
        #expect(!session.busy && session.queuedSpeech.isEmpty && world.frames==0)
    }

    @Test(arguments:["unverified","throw","cancelled"],[false,true])
    func queuedVisitOwnsItsOwnRelativeShortcut(_ first:String,_ secondFails:Bool) async throws {
        let store=options(),world=SimulatedDesktop()
        let session=ComposerSession()
        defer {session.stop()}
        session.injectedWorld=world
        session.canRecord={true}
        let safari="Visit docs.example/First in Safari",chrome="Visit docs.example/Second in Chrome"
        let a=InstantCommand.website(try #require(BrowserDestination.parse(safari)))
        let b=InstantCommand.website(try #require(BrowserDestination.parse(chrome)))
        var actions=[InstantCommand]()
        session.runInstant={ command in
            actions.append(command)
            if command==a && first=="throw" {throw AgentFailure.inactive}
            return .init("Browser fixture",problem:command==a || (command==b && secondFails))
        }
        for (i,text) in [safari,"Then close this tab",chrome,"Then zoom in"].enumerated() {
            session.acceptLocalFinal(text,turn:i+1,store:store)
        }
        try #require(session.queuedSpeech==["close this tab",chrome,"zoom in"])
        if first=="cancelled" {session.receiveSpokenTurn("Stop",store:store,turn:5)}
        await session.waitForTask()
        var expected=first=="cancelled" ? [b]:[a,b]
        if !secondFails {expected.append(.shortcut(.zoomIn))}
        #expect(actions==expected)
        #expect(!session.busy && session.queuedSpeech.isEmpty && world.frames==0)
    }

    @Test(arguments:[false,true])
    func failedLocalSearchReleasesOnlyIndependentTurns(_ failed:Bool) async throws {
        let store=options(local:true),world=SimulatedDesktop()
        var actions=[InstantCommand](),searches=0
        let session=ComposerSession(run:{ request in
            #expect(request == .search("tulips"))
            searches+=1
            return .init("Search fixture",problem:failed)
        })
        defer {session.stop()}
        session.injectedWorld=world
        session.canRecord={true}
        session.runInstant={actions.append($0);return .init("Shortcut fixture")}
        session.receiveSpokenTurn("Search for tulips",store:store,turn:1)
        session.receiveSpokenTurn("Then go back",store:store,turn:2)
        session.receiveSpokenTurn("Open a new tab",store:store,turn:3)
        try #require(session.queuedSpeech==["go back","Open a new tab"])
        await session.waitForTask()
        #expect(searches==1 && actions==(failed ? [.newTab]:[.back,.newTab]))
        #expect(world.frames==0 && session.queuedSpeech.isEmpty && !session.busy)
    }

    @Test(arguments:["close this tab","scroll down","go back"])
    func backgroundTabCannotAuthorizeAForegroundShortcut(_ followUp:String) async throws {
        let store=options(),world=SimulatedDesktop()
        let profiles=AgentProfiles(owner:store.profile,defaults:PlannerMemoryDefaults(),credentials:Never())
        let hub=AgentHub(store:store,profiles:profiles)
        hub.foregroundPID={24}
        hub.runningApps={[(24,"Safari"),(42,"Google Chrome")]}
        var tabs=0,actions=[InstantCommand]()
        hub.openBackgroundTab={host,pid in
            #expect(host == .chrome && pid==42)
            tabs+=1
            return .init("Tab change verified")
        }
        let session=ComposerSession()
        defer {session.stop();hub.shutdown()}
        session.hub=hub
        session.injectedWorld=world
        session.canRecord={true}
        session.runInstant={actions.append($0);return .init("Foreground")}
        session.receiveSpokenTurn("Open a new tab in Chrome",store:store,turn:1)
        session.receiveSpokenTurn("After this, "+followUp,store:store,turn:2)
        session.receiveSpokenTurn("Open a new tab",store:store,turn:3)
        try #require(session.queuedSpeech==[followUp,"Open a new tab"])
        await session.waitForTask()
        #expect(tabs==1)
        #expect(actions==[.newTab])
        #expect(world.frames==0 && session.queuedSpeech.isEmpty && !session.busy)
    }

    @Test(arguments:[false,true])
    func queuedTabRequiresForegroundDeliveryForItsOwnFollowUp(_ activated:Bool) async throws {
        let store=options(),world=SimulatedDesktop()
        let profiles=AgentProfiles(owner:store.profile,defaults:PlannerMemoryDefaults(),credentials:Never())
        let hub=AgentHub(store:store,profiles:profiles)
        var front:pid_t=24,tabs=0,actions=[InstantCommand]()
        hub.foregroundPID={front}
        hub.runningApps={[(24,"Safari"),(42,"Google Chrome")]}
        hub.openBackgroundTab={host,pid in
            #expect(host == .chrome && pid==42)
            tabs+=1
            if activated {front=pid}
            return .init("Tab change verified",deliveredTo:activated ? FocusLease(pid:pid,window:7,bounds:nil,focus:2):nil)
        }
        let session=ComposerSession()
        defer {session.stop();hub.shutdown()}
        session.hub=hub
        session.injectedWorld=world
        session.canRecord={true}
        let goal="Visit docs.example/First in Safari"
        let visit=InstantCommand.website(try #require(BrowserDestination.parse(goal)))
        session.runInstant={actions.append($0);return .init("Fixture",problem:$0==visit)}
        for (i,text) in [goal,"After this, open a new tab in Chrome","Then go back"].enumerated() {
            session.receiveSpokenTurn(text,store:store,turn:i+1)
        }
        await session.waitForTask()
        #expect(tabs==1 && actions==(activated ? [visit,.back]:[visit]))
        #expect(!session.busy && session.queuedSpeech.isEmpty && world.frames==0)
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
