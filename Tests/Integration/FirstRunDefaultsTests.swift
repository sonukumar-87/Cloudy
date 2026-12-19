#if SWIFT_PACKAGE
import AssistantCore
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct FirstRunDefaultsTests {
    private struct NoCredentials: AgentCredentialStore {
        private func unexpected() throws -> Never {
            Issue.record("Setup choices must not access credentials")
            throw CredentialIssue.unavailable
        }
        func load(_ id: AgentCredentialID) throws -> String { try unexpected() }
        func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
            try unexpected()
        }
        func remove(_ id: AgentCredentialID) throws { try unexpected() }
    }

    private let defaults = PlannerMemoryDefaults()

    private func profiles(for store: SettingsStore) -> AgentProfiles {
        let profiles = AgentProfiles(owner: store.profile, defaults: defaults,
                                     credentials: NoCredentials(), includesLocalModel: true)
        profiles.speechSettings = store
        return profiles
    }

    private func saveHostedSnapshot(_ store: SettingsStore, selectedID: UUID?, smartRouting: Bool? = nil) throws {
        struct Saved: Encodable {
            let entries: [AgentProfile] = []
            let localOnly = false
            let selectedID: UUID?
            let smartRouting: Bool?
        }
        let key = "desktop.agent-profiles.v1." + store.profile.uuidString
        let snapshot = Saved(selectedID: selectedID, smartRouting: smartRouting)
        defaults.set(try JSONEncoder().encode(snapshot), forKey: key)
    }

    @Test func skippingSetupNeedsNoProviderOrSpeechSelectionToStayLocal() throws {
        // Skip opens the composer without writing a model or voice choice.
        let first = SettingsStore(defaults: defaults)
        for store in [first, SettingsStore(defaults: defaults)] {
            let models = profiles(for: store)
            #expect(store.profile == first.profile)
            #expect(models.localOnly && models.selected == .onDevice)
            #expect(!models.smartRouting && models.localHelperID == nil)
            #expect(store.value("speechInput") == "On this Mac")
            #expect(store.value("speechReply") == "On this Mac")
            #expect(!store.enabled("spokenStatus") && !store.enabled("voiceStart"))
            let hosted = AgentRoute(store: store, profiles: models, custom: nil)
            #expect(throws: WindowPlanError.localOnly) { try hosted.checkDispatch() }
        }
    }

    @Test(arguments: [false, true])
    func fullyLocalFromGPTDoesNotPromoteAnUnselectedServer(useCodex: Bool) async throws {
        let store = SettingsStore(defaults: defaults)
        let models = profiles(for: store)
        let server = AgentProfile(name: "Other local model", baseURL: "http://127.0.0.1:11434/v1",
                                  model: "local-vision")
        try await models.save(server, newKey: nil)
        let primary: AgentProfile? = useCodex ? .codex : nil
        try #require(models.choose(primary, localOnly: false))

        // On relaunch custom entries precede the built-ins. The Fully local
        // card changes policy without the user choosing a particular server.
        let reopened = profiles(for: store)
        try #require(!reopened.localOnly && reopened.selected == primary)
        try #require(reopened.setLocalOnly(true))
        #expect(reopened.localOnly && reopened.selected == .onDevice)
        let saved = profiles(for: store)
        #expect(saved.localOnly && saved.selected == .onDevice)

        // Preserve a local server that was already selected explicitly.
        try #require(reopened.choose(server, localOnly: false))
        try #require(reopened.setLocalOnly(true))
        #expect(profiles(for: store).selected == server)
    }

    @Test func explicitFullyLocalSelectionSurvivesReloadAndCanStillBeChanged() async throws {
        let store = SettingsStore(defaults: defaults)
        let models = profiles(for: store)
        let custom = AgentProfile(name: "Local server", baseURL: "http://127.0.0.1:1234/v1", model: "vision")
        try await models.save(custom, newKey: nil)
        try #require(models.choose(custom, localOnly: true))
        let restored = profiles(for: store)
        #expect(restored.localOnly && restored.selected == custom)
        try #require(restored.choose(.onDevice, localOnly: true))
        #expect(profiles(for: store).selected == .onDevice)
        restored.select(custom.id)
        #expect(profiles(for: store).selected == custom)
    }

    @Test func previousOpenAIOptInSurvivesUpgradeWithoutASelectionID() throws {
        let store = SettingsStore(defaults: defaults)
        try #require(store.set("speechInput", "OpenAI"))
        try #require(store.set("speechReply", "OpenAI"))
        let revision = store.revision
        // The original encoder omitted nil IDs. This snapshot predates smart routing.
        try saveHostedSnapshot(store, selectedID: nil)
        let restored = profiles(for: store)
        #expect(!restored.localOnly && restored.selectedID == nil && !restored.smartRouting)
        try AgentRoute(store: store, profiles: restored, custom: restored.selected).checkDispatch()
        #expect(store.revision == revision)
    }

    @Test func missingSavedPlannerCannotBecomeImplicitOpenAI() throws {
        let store = SettingsStore(defaults: defaults)
        try saveHostedSnapshot(store, selectedID: UUID(), smartRouting: true)
        let restored = profiles(for: store)
        #expect(restored.localOnly && restored.selected == .onDevice)
        #expect(!restored.smartRouting)
        let hosted = AgentRoute(store: store, profiles: restored, custom: nil)
        #expect(throws: WindowPlanError.localOnly) { try hosted.checkDispatch() }

        // A deliberately saved nil ID still means the built-in OpenAI planner.
        try #require(restored.choose(nil, localOnly: false))
        let explicit = profiles(for: store)
        #expect(!explicit.localOnly && explicit.selectedID == nil)
    }

    @Test func missingPlannerWithoutBuiltInsStaysLockedAfterSavingAHelper() async throws {
        let store = SettingsStore(defaults: defaults)
        try saveHostedSnapshot(store, selectedID: UUID())
        func reopen() -> AgentProfiles {
            AgentProfiles(owner: store.profile, defaults: defaults, credentials: NoCredentials())
        }
        let models = reopen()
        try #require(models.localOnly && models.selected == nil)
        let helper = AgentProfile(name: "Text", baseURL: "http://127.0.0.1:1234/v1", model: "text", vision: false)
        try await models.save(helper, newKey: nil)
        let restored = reopen()
        #expect(restored.localOnly && restored.selected == nil)
        #expect(restored.entries == [helper])
    }

    @Test(arguments: ["OpenAI", "GPT Live"], ["OpenAI", "Realtime API"])
    func leavingCodexDoesNotReactivateInactiveSpeech(input: String, reply: String) throws {
        let store = SettingsStore(defaults: defaults)
        let models = profiles(for: store)
        try #require(models.choose(nil, localOnly: false))
        try #require(store.set("spokenStatus", "1"))
        try #require(store.set("speechInput", input))
        try #require(store.set("speechReply", reply))
        try #require(models.choose(.codex, localOnly: false))

        let directory = try #require(URL(string: "memory://first-run"))
        let hub = AgentHub(store: store, directory: directory, profiles: models)
        defer { hub.shutdown() }
        let session = ComposerSession()
        session.hub = hub
        #expect(!session.usesHostedVoice(store))
        #expect(session.usesLiveAPI(store) == (input == "GPT Live"))
        #expect(session.usesReplyAPI(store) == (reply == "Realtime API"))

        // Only the planner changes. Keep active paid choices. The inactive
        // clip and legacy reply each need a fresh choice in Voice.
        try #require(models.choose(nil, localOnly: false))
        let saved = SettingsStore(defaults: defaults)
        #expect(saved.enabled("spokenStatus"))
        #expect(saved.value("speechInput") == (input == "OpenAI" ? "On this Mac" : input))
        #expect(saved.value("speechReply") == (reply == "OpenAI" ? "On this Mac" : reply))
        #expect(!session.usesHostedVoice(saved))
        #expect(session.usesLiveAPI(saved) == (input == "GPT Live"))
        #expect(session.usesReplyAPI(saved) == (reply == "Realtime API"))
    }

    @Test func codexExitFromModelPickerChecksOwnerAndLatestSpeechChoices() throws {
        let store = SettingsStore(defaults: defaults)
        let models = profiles(for: store)
        try #require(models.choose(.codex, localOnly: false))
        let other = SettingsStore(defaults: PlannerMemoryDefaults())
        try #require(other.set("speechInput", "OpenAI"))
        models.speechSettings = other
        #expect(!models.choose(nil, localOnly: false))
        #expect(models.selected == .codex && other.value("speechInput") == "OpenAI")

        let latest = SettingsStore(defaults: defaults)
        try #require(latest.set("speechInput", "OpenAI"))
        try #require(latest.set("speechReply", "Realtime API"))
        models.speechSettings = store
        models.select(AgentProfile.onDevice.id)
        #expect(models.selected == .onDevice && !models.localOnly)
        #expect(store.value("speechInput") == "On this Mac")
        #expect(store.value("speechReply") == "Realtime API")
    }
}
#endif
