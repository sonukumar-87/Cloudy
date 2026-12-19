#if SWIFT_PACKAGE
import AssistantCore
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct ProviderCheckTests {
    @Test func closingTheFirstPickerDoesNotLoseTheSharedCheck() async {
        for previouslyReady in [false, true] {
            let access = CodexAvailability()
            if previouslyReady { await access.check { .known(.ready) } }
            let started = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            var calls = 0
            let first = Task { @MainActor in
                await access.check {
                    calls += 1
                    started.continuation.yield(())
                    for await _ in release.stream { break }
                    if Task.isCancelled { return .known(.unknown) }
                    return .known(previouslyReady ? .signedOut : .ready)
                }
            }
            for await _ in started.stream { break }
            #expect(access.checking && !access.ready)
            await access.check { calls += 1; return .known(.apiKey) }
            first.cancel()
            release.continuation.yield(())
            await first.value
            #expect(calls == 1 && !access.checking)
            #expect(access.result == .known(previouslyReady ? .signedOut : .ready))
            #expect(access.revision == (previouslyReady ? 2 : 1))
        }
    }

    @Test func onlyTheCurrentHubAndLoginCanSupplyTheModelList() async {
        let access = CodexAvailability()
        let other = CodexAvailability()
        await access.check { .known(.ready) }
        await other.check { .known(.ready) }
        let original = access.catalogID
        #expect(original != nil && original != other.catalogID)
        await access.check(ifNeeded: true) { .known(.unknown) }
        #expect(access.catalogID == original)
        await access.check {
            #expect(access.catalogID == nil)
            return .known(.ready)
        }
        #expect(access.catalogID != original && access.ready)
        access.loginFailed(.signedOut)
        #expect(access.catalogID == nil)
        await access.check(ifNeeded: true) { .known(.ready) }
        #expect(access.ready && access.revision == 3)
    }

    // The fixture never reads or writes a preferences domain.
    private final class Memory: UserDefaults {
        private var snapshots = [String: Data]()
        override func data(forKey key: String) -> Data? { snapshots[key] }
        override func set(_ value: Any?, forKey key: String) { snapshots[key] = value as? Data }
    }

    private struct NoCredentials: AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }

    @Test func restoredRoleMismatchIsRejectedOnlyForBuiltInPlans() async throws {
        let memory=Memory(),key="desktop.settings.v1"
        _=SettingsStore(defaults:memory)
        let data=try #require(memory.data(forKey:key))
        var snapshot=try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
        snapshot["values"]=["agent":"gpt-realtime"]
        memory.set(try JSONSerialization.data(withJSONObject:snapshot),forKey:key)
        let store=SettingsStore(defaults:memory)
        let profiles=AgentProfiles(owner:store.profile,defaults:memory,credentials:NoCredentials())
        let invalid=AgentRoute(store:store,profiles:profiles,custom:nil)
        #expect(invalid.model=="gpt-realtime")
        #expect(throws:ComposerFailure.model) {try invalid.checkDispatch()}
        for id in ["gpt-6.1-terra","future-planner","ft:gpt-example:team:whisper"] {
            try #require(store.set("agent",id))
            let route=AgentRoute(store:store,profiles:profiles,custom:nil)
            try route.checkDispatch()
            #expect(route.model==id)
        }
        let custom=AgentProfile(name:"Fixture",baseURL:"http://127.0.0.1:9001/v1",model:"test-audio")
        try await profiles.save(custom,newKey:nil)
        try AgentRoute(store:store,profiles:profiles,custom:custom).checkDispatch()
        #expect(throws:ComposerFailure.model) {try invalid.checkDispatch()}
    }

    @Test func fallbackEffortIsBoundedAndScopedToTheCapturedRoute() async throws {
        let memory=Memory(),store=SettingsStore(defaults:memory)
        let profiles=AgentProfiles(owner:store.profile,defaults:memory,credentials:NoCredentials())
        try #require(store.set("agent","gpt-6.1-terra"))
        let route=AgentRoute(store:store,profiles:profiles,custom:nil)
        for success in [false,true] {
            #expect(route.windowEffort=="none")
            var choices=[String]()
            let world=SimulatedDesktop()
            let loop=AgentLoop(world:world,store:store,limit:1,route:route) {_,trial,emit in
                #expect(trial.model==route.model)
                choices.append(trial.effort ?? "")
                if !success || choices.count==1 {throw ComposerFailure.unsupported}
                emit("finish [answer] Clear\n",0)
                return nil
            }
            if success {_=try await loop.run("Describe the label",spoken:false)}
            else {
                await #expect(throws:ComposerFailure.unsupported) {
                    try await loop.run("Describe the label",spoken:false)
                }
            }
            #expect(choices==["none","low"] && world.frames==2 && world.performed.isEmpty)
        }
        #expect(route.windowEffort=="low")
        try #require(store.set("speed","Fast"))
        #expect(AgentRoute(store:store,profiles:profiles,custom:nil).windowEffort=="none")
        try #require(store.set("agent","future-planner"))
        #expect(AgentRoute(store:store,profiles:profiles,custom:nil).windowEffort=="none")
        try #require(store.set("agent",ModelDefaults.current.agent))
        try #require(store.set("effort","High"))
        #expect(AgentRoute(store:store,profiles:profiles,custom:nil).windowEffort=="high")
        #expect(AgentLoop.automaticEffort(profile:UUID(),model:route.model,speed:route.speed)=="none")
        #expect(route.windowEffort=="low" && route.model=="gpt-6.1-terra")
    }

    @Test func typedFailureDrainsOnlyIndependentSpeechAndRestoresText() async throws {
        let store=SettingsStore(defaults:Memory())
        for key in ["localFast","effectSound","spokenStatus"] {try #require(store.set(key,"0"))}
        for (broken,edit) in [(true,false),(false,false),(true,true)] {
            let world=SimulatedDesktop()
            var attempts=0,completed=[Bool]()
            let session=ComposerSession(respond:{ _,input,emit in
                attempts+=1
                if broken && attempts<=2 {emit("broken",0);return nil}
                if !broken && attempts==1 {throw CodexFailure.model}
                #expect(input.text.contains("Explain the total"))
                emit("finish [answer] Clear\n",0)
                return nil
            })
            session.injectedWorld=world
            session.canRecord={true}
            session.onTaskEnd={success,_,_ in completed.append(success)}
            session.draft="Describe the receipt"
            session.send(store)
            for (n,words) in ["After this open the report","Explain the total"].enumerated() {
                session.acceptLocalFinal(words,turn:n+1,store:store,accepted:.task(words))
            }
            #expect(session.queuedSpeech.count==2)
            if edit {session.draft="New draft"}
            await session.waitForTask()
            #expect(completed==[false,true] && attempts==(broken ? 3:2))
            #expect(session.answer=="Clear" && session.queuedSpeech.isEmpty)
            #expect(session.draft==(edit ? "New draft":"Describe the receipt"))
            #expect(!session.busy && !session.agentActive && world.performed.isEmpty)
        }
    }

    @Test func typedFailurePreservesOrderThroughAnotherFailureAndHonorsStop() async throws {
        let store=SettingsStore(defaults:Memory())
        for key in ["localFast","effectSound","spokenStatus"] {try #require(store.set(key,"0"))}
        for cancel in [false,true] {
            let world=SimulatedDesktop()
            var drafts=[String]()
            let session=ComposerSession(respond:{_,_,_ in throw CodexFailure.model})
            session.injectedWorld=world
            session.canRecord={true}
            session.onTaskEnd={ [weak session] _,_,_ in
                drafts.append(session?.draft ?? "")
                if cancel && drafts.count==1 {session?.stop()}
            }
            session.draft="Describe the receipt"
            session.send(store)
            session.receiveSpokenTurn("Explain the total",store:store,turn:1)
            session.receiveSpokenTurn("Summarize the footer",store:store,turn:2)
            await session.waitForTask()
            let expected=["Describe the receipt","Explain the total","Summarize the footer"]
            #expect(drafts==(cancel ? [expected[0]]:expected))
            #expect(session.draft==expected[0] && session.queuedSpeech.isEmpty)
            #expect(!session.busy && world.performed.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func typedFailureWaitsForADeclinedHoldAndKeepsNewerEdits() async throws {
        let store=SettingsStore(defaults:Memory())
        for key in ["localFast","effectSound","spokenStatus"] {try #require(store.set(key,"0"))}
        let world=SimulatedDesktop()
        let session=ComposerSession(respond:{_,_,emit in
            if world.frames==1 {throw ComposerFailure.model}
            emit("finish [answer] Clear\n",0)
            return nil
        })
        session.injectedWorld=world
        session.canRecord={true}
        session.onTaskEnd={ [weak session] ok,_,_ in
            guard let session,!ok else {return}
            // Let the parent install a child. Deny the child before voice startup.
            session.canRecord={ [weak session] in session?.followUpMic==nil }
            session.beginHeldSpeech(store)
            #expect(session.followUpMic?.preparingVoice==false)
            session.canRecord={true}
        }
        world.beforeObservation={ [weak session] desktop in
            if desktop.frames==2 {
                #expect(session?.followUpMic==nil)
                session?.draft="Later edit"
            }
        }
        session.draft="Describe the receipt"
        session.send(store)
        session.receiveSpokenTurn("Explain the total",store:store,turn:1)
        await session.waitForTask()
        while session.followUpMic != nil {try Task.checkCancellation();await Task.yield()}
        await session.waitForTask()
        #expect(session.draft=="Later edit" && session.answer=="Clear")
        #expect(world.frames==2 && session.queuedSpeech.isEmpty && world.performed.isEmpty)
    }

    // Install the real capture-only child, but deny it before recorder startup.
    private static func hold(_ session:ComposerSession,_ store:SettingsStore) {
        guard !session.canAsk else {Issue.record("Expected a typed draft");return}
        session.canRecord={ [weak session] in session?.followUpMic==nil }
        session.beginHeldSpeech(store)
        session.canRecord={true}
        #expect(session.followUpMic?.preparingVoice==false)
    }

    private func failedHeldTurn() async throws -> (ComposerSession,SettingsStore,SimulatedDesktop) {
        let store=SettingsStore(defaults:Memory())
        for key in ["localFast","effectSound","spokenStatus"] {try #require(store.set(key,"0"))}
        let world=SimulatedDesktop()
        let session=ComposerSession(respond:{_,_,emit in
            if world.frames==1 {throw ComposerFailure.model}
            emit("finish [answer] Clear\n",0)
            return nil
        })
        session.injectedWorld=world
        session.canRecord={true}
        session.onTaskEnd={ [weak session] ok,_,_ in
            guard let session,!ok else {return}
            Self.hold(session,store)
            // Deliver the first final at resumption, after failure has parked the
            // typed draft and before the declined child's watcher can run.
            session.canRecord={ [weak session] in
                guard let session,!session.busy,let mic=session.followUpMic else {return true}
                session.canRecord={true}
                session.finishFollowUp(mic,words:"Open the",store:store)
                return true
            }
        }
        session.draft="Describe the receipt"
        session.send(store)
        await session.waitForTask()
        try #require(session.notice.contains("Hold the shortcut again"))
        try #require(session.draft=="Describe the receipt" && session.followUpMic==nil)
        #expect(!session.canAsk && session.queuedSpeech.isEmpty && world.frames==1)
        return (session,store,world)
    }

    @Test func typedFailureContinuesHeldWordsOnceAndKeepsTheLatestDraft() async throws {
        let edits:[(String?,String?)]=[(nil,nil),("Edited",nil),("Edited","Updated draft"),("Edited","")]
        for (between,during) in edits {
            let (session,store,world)=try await failedHeldTurn()
            try #require(session.acceptingHold)
            if let between {session.draft=between}
            Self.hold(session,store)
            let mic=try #require(session.followUpMic)
            if let during {session.draft=during}
            session.finishFollowUp(mic,words:"report",store:store)
            session.finishFollowUp(mic,words:"duplicate",store:store)
            #expect(session.draft=="Open the report")
            await session.waitForTask()
            #expect(session.draft==(during ?? between ?? "Describe the receipt"))
            #expect(session.answer=="Clear" && session.queuedSpeech.isEmpty)
            #expect(session.acceptingHold==session.draft.isEmpty && !session.busy)
            #expect(world.frames==2 && world.performed.isEmpty)
        }
    }

    @Test func typedFailureCancelOrRetryRetiresTheFragmentAndProtectsEdits() async throws {
        for action in ["cancel","stop","retry","cancel hold","spoken cancel","stop work"] {
            let (session,store,world)=try await failedHeldTurn()
            session.draft="Explain the total"
            switch action {
            case "cancel":session.cancelOne(store)
            case "stop":session.stop()
            case "retry":session.send(store)
            default:
                try #require(session.acceptingHold)
                Self.hold(session,store)
                let mic=try #require(session.followUpMic)
                if action=="cancel hold" {session.cancelOne(store)}
                session.finishFollowUp(mic,words:action=="spoken cancel" ? "Cancel":"report",store:store)
                if action=="stop work" {
                    #expect(session.draft=="Open the report")
                    session.stop()
                }
            }
            await session.waitForTask()
            #expect(session.draft==(action=="retry" ? "":"Explain the total"),"\(action)")
            #expect(session.followUpMic==nil && session.liveText.isEmpty && session.queuedSpeech.isEmpty)
            #expect(session.acceptingHold==session.draft.isEmpty && !session.busy)
            #expect(world.frames==(action=="retry" ? 2:1) && world.performed.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func typedFailureSurvivesADeclinedContinuationAndAnEditDuringCancellation() async throws {
        for stopAll in [true,false] {
            let (session,store,world)=try await failedHeldTurn()
            Self.hold(session,store)
            let declined=try #require(session.followUpMic)
            while session.followUpMic != nil {try Task.checkCancellation();await Task.yield()}
            try #require(session.acceptingHold && session.draft=="Describe the receipt")
            Self.hold(session,store)
            let mic=try #require(session.followUpMic)
            session.finishFollowUp(declined,words:"stale",store:store)
            try #require(session.followUpMic===mic)
            session.finishFollowUp(mic,words:"report",store:store)
            try #require(session.draft=="Open the report")
            session.draft="Newer edit"
            if stopAll {session.stopAll()} else {session.cancelOne(store)}
            await session.waitForTask()
            #expect(session.draft=="Newer edit")
            #expect(world.frames==1 && world.performed.isEmpty && session.queuedSpeech.isEmpty)
        }
    }

    @Test func failedSpokenTaskReleasesOnlyItsOwnTranscript() async throws {
        let store = SettingsStore(defaults: Memory())
        try #require(store.set("localFast", "0"))
        try #require(store.set("effectSound", "0"))
        let request = "Describe the receipt"
        for (spoken, edit) in [(true, false), (false, false), (true, true)] {
            let world = SimulatedDesktop()
            var attempts = 0
            let session = ComposerSession(respond: { _, _, _ in
                attempts += 1
                throw CodexFailure.model
            })
            session.injectedWorld = world
            session.canRecord = { true }
            if edit { world.beforeObservation = { [weak session] _ in session?.draft = "New draft" } }
            if spoken { session.receiveSpokenTurn(request, store: store) }
            else { session.draft = request; session.send(store) }
            await session.waitForTask()
            #expect(attempts == 1 && world.performed.isEmpty)
            #expect(!session.busy && !session.agentActive && !session.notice.isEmpty)
            let expected = edit ? "New draft" : spoken ? "" : request
            #expect(session.draft == expected)
            #expect(session.acceptingHold == expected.isEmpty)
        }
    }
}
#endif
