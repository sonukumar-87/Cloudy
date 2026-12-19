#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct QuickControlsTests {
    private struct DisclosureCredentials: AgentCredentialStore {
        func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) {}
        func load(_ id: AgentCredentialID) throws -> String {
            Issue.record("Recipient disclosure must not read credentials")
            throw CredentialIssue.unavailable
        }
        func remove(_ id: AgentCredentialID) throws { throw CredentialIssue.unavailable }
    }

    private func disclosureFixture() throws -> (QuickDestination, AgentProfiles) {
        let defaults = PlannerMemoryDefaults()
        let store = SettingsStore(defaults: defaults)
        let profiles = AgentProfiles(owner: store.profile, defaults: defaults, credentials: DisclosureCredentials())
        let session = ComposerSession()
        let directory = try #require(URL(string: "memory://quick-disclosure"))
        session.hub = AgentHub(store: store, directory: directory, profiles: profiles)
        return (QuickDestination(store: store, session: session), profiles)
    }

    @Test(arguments: [CompatibleEndpoint.openRouterBaseURL, "https://openrouter.ai:443/api/v1",
                      "HTTPS://OPENROUTER.AI:443/api/v1/"])
    func disclosureNamesOpenRouterDespiteCustomNickname(_ base: String) async throws {
        let (controls, profiles) = try disclosureFixture()
        let profile = AgentProfile(name: "Desk helper", baseURL: base, model: "vendor/vision")
        try await profiles.save(profile, newKey: "fixture")
        try #require(profiles.choose(profile, localOnly: false))
        #expect(controls.disclosure == "Screen and app text may go to OpenRouter and its provider")
        try #require(controls.store.set("speechInput", "GPT Live"))
        #expect(controls.disclosure.hasSuffix("OpenRouter and its provider · Audio to OpenAI"))
    }

    @Test(arguments: ["https://openrouter.ai.invalid/api/v1", "https://api.openrouter.ai/api/v1",
                      "https://openrouter.ai:8443/api/v1", "https://openrouter.ai/custom/v1",
                      "https://openrouter.ai/API/v1"])
    func disclosureKeepsOtherCompatibleRecipients(_ base: String) async throws {
        let (controls, profiles) = try disclosureFixture()
        let profile = AgentProfile(name: "Desk helper", baseURL: base, model: "openrouter/example")
        try await profiles.save(profile, newKey: "fixture")
        try #require(profiles.choose(profile, localOnly: false))
        #expect(controls.disclosure == "Screen and app text may go to Desk helper")
    }

    @Test func disclosurePreservesTextOnlyAndLocalOnlyRestrictions() async throws {
        let (controls, profiles) = try disclosureFixture()
        let text = AgentProfile(name: "Desk helper", baseURL: "https://openrouter.ai:443/api/v1",
                                model: "vendor/text", vision: false)
        let local = AgentProfile(name: "Local helper", baseURL: "http://127.0.0.1:11434/v1", model: "local")
        try await profiles.save(text, newKey: "fixture")
        try await profiles.save(local, newKey: nil)
        #expect(!profiles.choose(text, localOnly: false))
        profiles.select(text.id)
        #expect(controls.disclosure == "App text may go to OpenRouter and its provider")
        try #require(profiles.setLocalOnly(true))
        #expect(controls.disclosure == "Local only · Local helper")
    }

    @Test func switchingFromMenuPersistsAndPreservesUnsubmittedText() {
        let defaults=PlannerMemoryDefaults()
        let store=SettingsStore(defaults:defaults)
        let session=ComposerSession()
        let controls=QuickDestination(store:store,session:session)
        session.draft="Open Calculator"
        for destination in ["Guide","Background","Foreground"] {
            #expect(controls.choose(destination))
            #expect(SettingsStore(defaults:defaults).value("workMode")==destination)
            #expect(session.draft=="Open Calculator")
            #expect(controls.canType)
            #expect(!controls.canToggle)
        }
        #expect(!controls.choose("Private"))
        #expect(!controls.choose("Unknown"))
        #expect(store.value("workMode")=="Foreground")
        session.draft=""
        #expect(controls.canToggle)
    }

    @Test func savedRequestsRequireReviewAndNeverReplaceEditsOrReplayWork() throws {
        let store=SettingsStore(defaults:PlannerMemoryDefaults()),session=ComposerSession()
        let controls=QuickDestination(store:store,session:session)
        let draft="Type May and June, 2026"
        session.draft=draft
        #expect(controls.pinDraft() == .saved)
        #expect(controls.pinDraft() == .alreadySaved)
        let item=try #require(controls.saved.first)
        #expect(controls.choose("Guide"))
        session.draft="A newer draft"
        #expect(!controls.recall(item.id))
        #expect(session.draft=="A newer draft")
        session.draft=""
        #expect(controls.recall(item.id))
        #expect(session.draft==draft && store.value("workMode")=="Guide")
        #expect(!session.busy && session.activity.entries.isEmpty)
        controls.unpin(item.id)
        #expect(session.draft==draft && controls.saved.isEmpty)
        session.draft=""
        #expect(!controls.recall(item.id))
    }

    @Test func savedRequestsAreBoundedPrivateToTheActivePlannerAndTransient() throws {
        var shelf=QuickDrafts()
        let profile=UUID(),another=UUID()
        for text in ["", "   ", "\0", "API key: example", String(repeating:"a",count:4097)] {
            #expect(shelf.add(text,for:profile) == .invalid)
        }
        for n in 0..<QuickDrafts.limit {
            #expect(shelf.add("Draft \(n)",for:profile) == .saved)
        }
        #expect(shelf.add("Draft 0",for:profile) == .alreadySaved)
        #expect(shelf.add("One more",for:profile) == .full)
        let first=try #require(shelf.entries(for:profile).first)
        #expect(first.text=="Draft 5")
        shelf.remove(first.id,for:another)
        #expect(shelf.entries(for:profile).count==6)
        #expect(shelf.entries(for:another).isEmpty)
        #expect(shelf.add("New provider",for:another) == .saved)
        #expect(shelf.entries(for:profile).isEmpty)
        #expect(QuickDrafts().entries(for:another).isEmpty)
    }

    @Test func pinningCannotAccessTheCurrentUtteranceOrInterruptWork() throws {
        let controls=QuickDestination(store:SettingsStore(defaults:PlannerMemoryDefaults()),session:ComposerSession())
        controls.session.draft="Type a draft"
        #expect(controls.pinDraft() == .saved)
        let first=try #require(controls.saved.first)
        controls.session.draft=""
        for mode in [ComposerSession.Mode.acting,.recording,.transcribing] {
            controls.session.mode=mode
            #expect(controls.saved.isEmpty)
            #expect(controls.pinDraft() == .unavailable)
            #expect(!controls.recall(first.id))
            controls.unpin(first.id)
        }
        controls.session.mode = .draft
        #expect(controls.recall(first.id))
    }

    @Test func activeTrafficCannotBeRetargeted() {
        let controls=QuickDestination(store:SettingsStore(defaults:PlannerMemoryDefaults()),session:ComposerSession())
        controls.session.checkingMicrophone=true
        #expect(!controls.choose("Guide"))
        #expect(!controls.canType && !controls.canToggle)
        controls.session.checkingMicrophone=false
        controls.session.mode = .acting
        #expect(!controls.choose("Background"))
        #expect(!controls.canType && !controls.canToggle)
        controls.session.mode = .recording
        #expect(controls.voiceOn && controls.dictating)
        #expect(!controls.canToggle)
        controls.session.mode = .draft
        #expect(controls.available)
    }

    @Test func previewUsesLocalCategoriesWithoutEchoingRequests() {
        #expect(QuickDestination.preview("Open Calculator",mode:"Foreground",pinned:true).contains("pinned"))
        let query="Explain the confidential report"
        for mode in ["Private","Foreground","Background","Guide"] {
            let hint=QuickDestination.preview(query,mode:mode)
            #expect(!hint.isEmpty && !hint.contains("confidential"))
        }
        #expect(QuickDestination.preview("Open Calculator",mode:"Foreground").contains("Calculator"))
        #expect(QuickDestination.preview(" ",mode:"Guide").contains("Type"))
    }

    @Test func panelIsCompactWhenEmptyAndBoundedOnSmallDisplays() {
        #expect(QuickControls.panelHeight(screen:850,recent:0,running:0,pinned:false)==400)
        #expect(QuickControls.panelHeight(screen:850,recent:10,running:0,pinned:false)==450)
        #expect(QuickControls.panelHeight(screen:850,recent:10,running:5,pinned:true)==532)
        #expect(QuickControls.panelHeight(screen:440,recent:2,running:1,pinned:false)==382)
    }

    @Test func recentAgeKeepsBoundariesAndClockSkewReadable() {
        let now=Date()
        for (seconds,label) in [(-7,"now"),(59,"now"),(60,"1m"),(3599,"59m"),(3600,"1h"),(86400,"1d")] {
            #expect(QuickControls.age(now.addingTimeInterval(-Double(seconds)),now:now)==label)
        }
    }
}
#endif
