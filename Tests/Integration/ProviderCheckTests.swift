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
}
#endif
