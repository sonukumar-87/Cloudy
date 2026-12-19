#if SWIFT_PACKAGE
import Foundation
import Observation
import os
import Testing
import AssistantControl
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

    @Test func localInputDescriptionDistinguishesMissingAndAutomatic() {
        let locale=Locale(identifier:"en-IN")
        #expect(QuickDestination.localSpeechName("parakeet",locale:locale,installed:false).contains("missing"))
        #expect(QuickDestination.localSpeechName("automatic",locale:locale,installed:false).contains("Apple Speech"))
        #expect(QuickDestination.localSpeechName("automatic",locale:locale,installed:true).contains("Parakeet"))
        #expect(QuickDestination.localSpeechName("apple",locale:locale,installed:true).contains("Apple Speech"))
    }

    @Test func menuReflectsLossAndRecoveryOfMicrophoneFrames() throws {
        let (controls,_)=try disclosureFixture()
        let input=VoiceSession()
        controls.session.bindLiveVoice(input,store:controls.store,checkAccess:{_ in nil})
        defer { controls.session.unbindLiveVoice(); controls.hub?.shutdown() }
        input.onDisplay("No mic signal","",false)
        #expect(controls.status == "No mic signal")
        input.onDisplay("Listening","",false)
        #expect(controls.status == "Listening")
        input.onDisplay("Transcribing","",false)
        #expect(controls.status == "Transcribing")
    }

    private func disclosureFixture(defaults: PlannerMemoryDefaults = PlannerMemoryDefaults()) throws -> (QuickDestination, AgentProfiles) {
        let store = SettingsStore(defaults: defaults)
        let profiles = AgentProfiles(owner: store.profile, defaults: defaults, credentials: DisclosureCredentials())
        let session = ComposerSession()
        let directory = try #require(URL(string: "memory://quick-disclosure"))
        session.hub = AgentHub(store: store, directory: directory, profiles: profiles)
        return (QuickDestination(store: store, session: session), profiles)
    }

    @Test(arguments: ["Realtime API", "OpenAI"])
    func staleReplyToggleCannotActivatePaidVoice(_ choice: String) throws {
        let defaults = PlannerMemoryDefaults()
        let (controls, _) = try disclosureFixture(defaults: defaults)
        let other = SettingsStore(defaults: defaults)
        try #require(other.set("speechReply", choice))
        #expect(controls.store.value("speechReply") == "On this Mac")
        controls.setSpokenReplies(true)
        #expect(!SettingsStore(defaults: defaults).enabled("spokenStatus"))
        #expect(controls.store.value("speechReply") == choice)

        // Welcome also needs a fresh decision even when the menu hasn't opened.
        try #require(controls.store.set("speechReply", "On this Mac"))
        try #require(other.set("speechReply", choice))
        #expect(ReplyActivation.choice(enabling: true, store: controls.store, session: controls.session) == .confirmPaid)
        #expect(!controls.store.enabled("spokenStatus"))
    }

    @Test func quickRepliesRecheckTheMicrophoneBeforeEnablingSystemVoice() throws {
        let (controls, _) = try disclosureFixture()
        controls.session.mode = .recording
        controls.setSpokenReplies(true)
        #expect(!controls.store.enabled("spokenStatus"))
        controls.session.mode = .draft
        controls.setSpokenReplies(true)
        #expect(controls.store.enabled("spokenStatus"))
        controls.session.mode = .recording
        controls.setSpokenReplies(false)
        #expect(!controls.store.enabled("spokenStatus"))
        controls.session.mode = .draft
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

    // These tests stay on the main actor and stop all jobs before yielding.
    // The fake surface also prevents a planner call if an observation slips through.
    @MainActor private final class PaceSurface:WindowSurface {
        func readWindow() async throws -> WindowSample {
            Issue.record("Unexpected observation")
            throw CancellationError()
        }
        func press(_ index:Int) async throws {Issue.record("Unexpected press")}
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected edit")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {}
    }

    private let ledger=WindowWorkspace.Choice(id:71,pid:801,name:"Ledger")
    private let counter=WindowWorkspace.Choice(id:72,pid:802,name:"Counter")

    private func paceFixture() throws -> (QuickDestination,AgentHub) {
        let defaults=PlannerMemoryDefaults()
        let store=SettingsStore(defaults:defaults)
        let profiles=AgentProfiles(owner:store.profile,defaults:defaults,credentials:DisclosureCredentials())
        let directory=try #require(URL(string:"memory://quick-pace"))
        let hub=AgentHub(store:store,directory:directory,profiles:profiles) { _ in PaceSurface() }
        let session=ComposerSession()
        session.hub=hub
        return (QuickDestination(store:store,session:session),hub)
    }

    @Test func generalResetCannotRetargetAnActiveOrNewlyStartedSession() async throws {
        let (controls, hub) = try paceFixture()
        try #require(controls.choose("Private"))
        hub.pinned = ledger
        try #require(controls.store.set("speechInput", "GPT Live"))
        controls.session.mode = .recording
        let blocked = await controls.resetGeneral {
            Issue.record("Active voice must block shortcut changes too")
            return true
        }
        #expect(blocked == .unavailable)
        controls.session.mode = .draft
        let interrupted = await controls.resetGeneral {
            controls.session.mode = .acting
            return true
        }
        #expect(interrupted == .unavailable)
        #expect(controls.store.value("workMode") == "Private" && hub.pinned == ledger)
        #expect(controls.store.value("speechInput") == "GPT Live")
        controls.session.mode = .draft
        let failed = await controls.resetGeneral { false }
        #expect(failed == .shortcutFailure)
        #expect(controls.store.value("workMode") == "Private" && hub.pinned == ledger)
        let restored = await controls.resetGeneral { true }
        #expect(restored == .completed)
        #expect(controls.store.value("workMode") == "Foreground" && hub.pinned == nil)
        #expect(controls.store.value("speechInput") == "On this Mac")
    }

    @Test func generalResetPreservesAReplacementPinWhileRestoringShortcuts() async throws {
        let (controls, hub) = try paceFixture()
        try #require(controls.choose("Private"))
        hub.pinned = ledger
        let result = await controls.resetGeneral {
            hub.pinned = counter
            return true
        }
        #expect(result == .unavailable)
        #expect(controls.store.value("workMode") == "Private" && hub.pinned == counter)
    }

    @Test func actionPaceChangesOnlyTheWindowAndKeepsTheSpeechHold() throws {
        let (controls,hub)=try paceFixture()
        let session=controls.session,voice=VoiceSession()
        session.bindLiveVoice(voice,store:controls.store,checkAccess:{_ in nil})
        defer {session.unbindLiveVoice();hub.shutdown()}
        session.mode = .recording
        #expect(controls.paceTarget == nil)
        let job=try hub.submitAutomatic("Read the total",to:ledger)
        let target=try #require(controls.paceTarget)
        let revision=controls.store.revision,provider=job.provider,profile=hub.profiles.selectedID
        voice.holdChanged(true)
        #expect(job.speechHeld && !controls.available)
        for value in [TaskPace.faster,.slower,.normal] {
            #expect(controls.setPace(value,for:target))
            #expect(job.pace==value && job.speechHeld && !job.paused)
            #expect(controls.paceTarget==target && job.request=="Read the total")
        }
        voice.holdChanged(false)
        #expect(!job.speechHeld)

        // The picker must also refresh when the existing spoken control wins.
        let changed=OSAllocatedUnfairLock(initialState:false)
        _=withObservationTracking {job.pace} onChange:{changed.withLock { $0=true }}
        session.canRecord={true}
        session.acceptLocalFinal("Go faster",turn:1,store:controls.store,accepted:.task("Go faster"))
        #expect(changed.withLock { $0 })
        #expect(job.pace == .faster && controls.paceTarget==target)
        #expect(session.autoAsk && session.mode == .recording && session.queuedSpeech.isEmpty)
        #expect(hub.running==1 && job.calls==0 && job.steps==0)
        #expect(controls.store.revision==revision && hub.profiles.selectedID==profile && job.provider==provider)
    }

    @Test func oldPaceChoicesCannotResumeRedirectOrRetargetWork() throws {
        let (controls,hub)=try paceFixture()
        defer {hub.shutdown()}
        let job=try hub.submitAutomatic("Read the total",to:ledger)
        let first=try #require(controls.paceTarget)
        job.setPaused(true)
        #expect(controls.paceTarget==nil && !controls.setPace(.faster,for:first))
        #expect(job.paused && job.pace == .normal)
        job.setPaused(false)
        #expect(!controls.setPace(.slower,for:first))
        let resumed=try #require(controls.paceTarget)
        try hub.redirect("Read the date",to:job)
        #expect(!controls.setPace(.faster,for:resumed))
        #expect(job.request=="Read the date" && job.pace == .normal)
        let redirected=try #require(controls.paceTarget)
        #expect(controls.setPace(.slower,for:redirected))
        job.stop()
        #expect(controls.paceTarget==nil)
        let next=try hub.submitAutomatic("Read the date",to:ledger)
        #expect(!controls.setPace(.faster,for:redirected))
        #expect(next.pace == .normal && job.pace == .slower)
        let current=try #require(controls.paceTarget)
        #expect(controls.setPace(.faster,for:current) && next.pace == .faster)
    }

    @Test func actionPaceRequiresOneOwnedWindowAndRechecksTheSession() throws {
        let (controls,hub)=try paceFixture()
        defer {hub.shutdown()}
        let job=try hub.submitAutomatic("Read the total",to:ledger)
        let target=try #require(controls.paceTarget)
        let sibling=try hub.submitAutomatic("Read the counter",to:counter)
        #expect(hub.controlledTask === sibling && controls.paceTarget==nil)
        sibling.setPaused(true)
        #expect(!controls.setPace(.faster,for:target))
        #expect(job.pace == .normal && sibling.pace == .normal)
        sibling.stop()
        #expect(controls.paceTarget==target)
        for mode in [ComposerSession.Mode.acting,.transcribing,.capturing,.recording,.waiting,.answering,.preview] {
            controls.session.mode=mode
            #expect(!controls.setPace(.faster,for:target))
        }
        controls.session.mode = .draft
        controls.session.checkingMicrophone=true
        #expect(!controls.setPace(.slower,for:target))
        controls.session.checkingMicrophone=false
        let other=QuickDestination(store:SettingsStore(defaults:PlannerMemoryDefaults()),session:controls.session)
        #expect(!other.setPace(.faster,for:target))
        try #require(controls.store.set("workMode","Guide"))
        #expect(!controls.setPace(.slower,for:target))
        try #require(controls.store.set("workMode","Private"))
        hub.pinned=counter
        #expect(!controls.setPace(.faster,for:target))
        hub.pinned=ledger
        let pinned=try #require(controls.paceTarget)
        #expect(controls.setPace(.slower,for:pinned))
        #expect(job.pace == .slower && hub.pinned==ledger)
    }

    @Test func mixedAndExternalWindowsHaveNoPaceControl() throws {
        let (controls,hub)=try paceFixture()
        let shared=WindowAgent(target:counter,surface:PaceSurface(),provider:"MCP",profileID:nil,external:true)
        defer {shared.stop();hub.shutdown()}
        let job=try hub.submit("Read the total",to:ledger,using:hub.profiles.selectedID)
        #expect(hub.controlledTask==nil && controls.paceTarget?.job==job.id)
        #expect(QuickDestination.paceJob(in:[shared])==nil)
        #expect(QuickDestination.paceJob(in:[job,shared])==nil)
        #expect(QuickDestination.paceJob(in:[shared,job])==nil)
        shared.stop()
        #expect(QuickDestination.paceJob(in:[shared,job]) === job)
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
