#if SWIFT_PACKAGE
import AssistantCore
import Foundation
import Testing
@testable import DesktopAssistant

/// Keep even the isolated suite's reads and writes in memory.
private final class ProfileDefaults: UserDefaults {
    var records: [String: Data] = [:]
    var writes = 0

    override func data(forKey defaultName: String) -> Data? { records[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) {
        writes += 1
        records[defaultName] = value as? Data
    }
}

private actor ProfileCredentials: AgentCredentialStore {
    private(set) var keys: [AgentCredentialID: String] = [:]
    private(set) var calls = 0
    private var locked = false

    func setLocked(_ value: Bool) { locked = value }

    private func check() throws {
        calls += 1
        if locked { throw CredentialIssue.locked }
    }

    func load(_ id: AgentCredentialID) throws -> String {
        try check()
        guard let key = keys[id] else { throw CredentialIssue.missing }
        return key
    }

    func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
        try check()
        if let previous { keys[previous] = nil }
        keys[id] = value
    }

    func remove(_ id: AgentCredentialID) throws {
        try check()
        keys[id] = nil
    }
}

@MainActor
struct AgentProfileTests {
    private let defaults = ProfileDefaults(suiteName: "local.desktopassistant.test.agents." + UUID().uuidString)!
    private let credentials = ProfileCredentials()
    private let owner = UUID()
    private let hosted = AgentProfile(name: "Hosted", baseURL: "https://provider.example/team/v1", model: "org/model:free")
    private let local = AgentProfile(name: "Local", baseURL: "http://127.0.0.1:11434/v1", model: "local:7b", vision: false)
    private let token = "synthetic-" + UUID().uuidString

    private func open(_ id: UUID? = nil) -> AgentProfiles {
        AgentProfiles(owner: id ?? owner, defaults: defaults, credentials: credentials)
    }

    private func bundled(_ settings: SettingsStore) -> AgentProfiles {
        let profiles = AgentProfiles(owner: settings.profile, defaults: defaults, credentials: credentials,
                                     includesLocalModel: true)
        profiles.speechSettings = settings
        return profiles
    }

    @Test func smartRouteKeepsTheSelectedPlannerForVisualWorkAndChecksLocalPolicy() async throws {
        let settings=SettingsStore(defaults:defaults)
        let profiles=bundled(settings)
        for entry in [AgentProfile.codex, nil] {
            try #require(profiles.choose(entry,localOnly:false))
            profiles.setSmartRouting(true)
            let route=AgentRoute(store:settings,profiles:profiles,custom:entry)
            #expect(route.smartHelper == .onDevice && route.localHelper==nil)
            try route.checkDispatch()
            let world=SimulatedDesktop()
            let loop=AgentLoop(world:world,store:settings,limit:3,route:route) {_,trial,emit in
                #expect(trial.model==route.model)
                #expect(trial.image != nil)
                #expect(trial.text.contains("Which item is highlighted"))
                emit("finish [answer] Indigo\n",0)
                return nil
            }
            let response=try await loop.run("Which item is highlighted?",spoken:false)
            #expect(response.answer=="Indigo" && response.calls==1 && world.performed.isEmpty)
            try #require(profiles.setLocalOnly(true))
            #expect(throws:WindowPlanError.self) {try route.checkDispatch()}
            #expect(profiles.smartHelper(owner:settings.profile,primary:entry)==nil)
        }
    }

    @Test func smartRoutingRequiresOptInEvenWithAnExistingHelper() async throws {
        let settings = SettingsStore(defaults: defaults)
        let id = settings.profile
        let profiles = bundled(settings)
        let writes = defaults.writes
        profiles.setSmartRouting(true)
        #expect(!profiles.smartRouting && profiles.localOnly && profiles.selected == .onDevice)
        #expect(defaults.writes == writes)
        #expect(profiles.smartHelper(owner: id, primary: .onDevice) == nil)

        // Simulate a previous release with a hosted primary and a separate
        // request-only helper. No model server or credentials are needed.
        try #require(profiles.choose(.codex, localOnly: false))
        try await profiles.save(local, newKey: nil)
        profiles.selectLocalHelper(local.id)
        let key = "desktop.agent-profiles.v1." + id.uuidString
        let data = try #require(defaults.records[key])
        var record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        record.removeValue(forKey: "smartRouting")
        defaults.records[key] = try JSONSerialization.data(withJSONObject: record)

        let upgraded = bundled(settings)
        #expect(!upgraded.smartRouting && upgraded.selected == .codex && !upgraded.localOnly)
        #expect(upgraded.helper(owner: id, primary: .codex) == local)
        #expect(upgraded.smartHelper(owner: id, primary: .codex) == nil)
        upgraded.setSmartRouting(true)
        let restored = bundled(settings)
        #expect(restored.smartRouting && restored.selected == .codex && !restored.localOnly)
        #expect(restored.smartHelper(owner: id, primary: .codex) == .onDevice)
        #expect(restored.helper(owner: id, primary: .codex) == local)
        restored.selectLocalHelper(nil)
        #expect(upgraded.smartHelper(owner: id, primary: .codex) == .onDevice)
        #expect(upgraded.helper(owner: id, primary: .codex) == nil)
        #expect(await credentials.calls == 0)
    }

    @Test func firstMainRouteAfterAnotherPickerChangesUsesTheNewSelection() async throws {
        let settings = SettingsStore(defaults: defaults)
        let picker = bundled(settings)
        try #require(picker.choose(nil, localOnly: false))
        picker.setSmartRouting(true)
        let main = bundled(settings)
        try #require(main.selected == nil && !main.localOnly)

        try #require(picker.choose(.codex, localOnly: false))
        let cli = AgentRoute(store: settings, profiles: main)
        #expect(cli.custom == .codex && !cli.local)
        #expect(main.smartHelper(owner: settings.profile, primary: cli.custom) == .onDevice)
        try cli.checkDispatch()

        // Allowing hosted providers does not make Codex a fallback for Qwen.
        try #require(picker.choose(.onDevice, localOnly: false))
        let local = AgentRoute(store: settings, profiles: main)
        #expect(local.custom == .onDevice && local.local)
        #expect(main.smartHelper(owner: settings.profile, primary: local.custom) == nil)
        try local.checkDispatch()
        #expect(await credentials.calls == 0)
    }

    @Test(arguments: [false, true])
    func anotherPickerEnablingLocalOnlyBlocksACapturedHostedRoute(useCodex: Bool) async throws {
        let settings = SettingsStore(defaults: defaults)
        let picker = bundled(settings)
        let primary: AgentProfile? = useCodex ? .codex : nil
        try #require(picker.choose(primary, localOnly: false))
        let main = bundled(settings)
        let route = AgentRoute(store: settings, profiles: main, custom: primary)
        try route.checkDispatch()

        try #require(picker.setLocalOnly(true))
        #expect(throws: WindowPlanError.localOnly) { try route.checkDispatch() }
        #expect(route.custom == primary && main.selected == .onDevice)
        #expect(await credentials.calls == 0)
    }

    @Test func smartRoutingFollowsTheChosenHostedPrimaryAndLeavesSpeechAlone() async throws {
        let settings = SettingsStore(defaults: defaults)
        let id = settings.profile
        let profiles = bundled(settings)
        try #require(profiles.choose(nil, localOnly: false))
        try #require(settings.set("speechInput", "GPT Live"))
        try #require(settings.set("speechReply", "OpenAI"))
        let revision = settings.revision
        profiles.setSmartRouting(true)
        let writes = defaults.writes
        profiles.setSmartRouting(true)
        #expect(defaults.writes == writes)
        #expect(profiles.selected == nil && !profiles.localOnly && profiles.localHelperID == nil)
        #expect(profiles.smartHelper(owner: id, primary: nil) == .onDevice)
        #expect(profiles.smartHelper(owner: UUID(), primary: nil) == nil)
        #expect(profiles.smartHelper(owner: id, primary: .codex) == nil)
        let otherOwner = AgentProfiles(owner: UUID(), defaults: defaults, credentials: credentials,
                                       includesLocalModel: true)
        #expect(!otherOwner.smartRouting && otherOwner.localOnly)
        let withoutQwen = open(id)
        withoutQwen.setSmartRouting(true)
        #expect(!withoutQwen.smartRouting && withoutQwen.smartHelper(owner: id, primary: nil) == nil)
        #expect(defaults.writes == writes)

        let other = bundled(settings)
        try #require(other.choose(.codex, localOnly: false))
        #expect(profiles.smartHelper(owner: id, primary: nil) == nil)
        #expect(profiles.smartHelper(owner: id, primary: .codex) == .onDevice)
        other.setSmartRouting(false)
        #expect(profiles.smartHelper(owner: id, primary: .codex) == nil)
        #expect(!bundled(settings).smartRouting && profiles.selected == .codex)
        #expect(settings.revision == revision)
        #expect(settings.value("speechInput") == "GPT Live" && settings.value("speechReply") == "OpenAI")
        #expect(await credentials.calls == 0)
    }

    @Test func smartRoutingRejectsStaleLocalAndTextOnlyDestinations() async throws {
        let settings = SettingsStore(defaults: defaults)
        let id = settings.profile
        let profiles = bundled(settings)
        try #require(profiles.choose(.codex, localOnly: false))
        let stale = bundled(settings)
        try #require(profiles.choose(nil, localOnly: false))
        stale.setSmartRouting(true)
        #expect(!stale.smartRouting && stale.selected == nil)

        profiles.setSmartRouting(true)
        try #require(profiles.choose(.onDevice, localOnly: false))
        #expect(profiles.smartHelper(owner: id, primary: .onDevice) == nil)
        #expect(profiles.smartHelper(owner: id, primary: nil) == nil)
        try #require(profiles.setLocalOnly(true))
        let locked = bundled(settings)
        #expect(locked.localOnly && locked.selected == .onDevice)
        #expect(locked.smartHelper(owner: id, primary: .codex) == nil)
        locked.setSmartRouting(false)
        #expect(locked.localOnly && locked.selected == .onDevice && !locked.smartRouting)

        // Seed hosted metadata directly so these policy tests never need keys.
        struct Saved: Encodable {
            let entries: [AgentProfile]
            let selectedID: UUID
            let smartRouting = true
            let localOnly = false
        }
        let key = "desktop.agent-profiles.v1." + id.uuidString
        func restore(_ entry: AgentProfile, selected: UUID) throws -> AgentProfiles {
            defaults.records[key] = try JSONEncoder().encode(Saved(entries: [entry], selectedID: selected))
            return bundled(settings)
        }
        let custom = try restore(hosted, selected: hosted.id)
        #expect(custom.smartHelper(owner: id, primary: hosted) == .onDevice)
        var edited = hosted
        edited.model = "new-model"
        #expect(custom.smartHelper(owner: id, primary: edited) == nil)
        edited.vision = false
        let textOnly = try restore(edited, selected: edited.id)
        #expect(textOnly.smartHelper(owner: id, primary: edited) == nil)
        let missing = try restore(hosted, selected: UUID())
        #expect(!missing.smartRouting && missing.smartHelper(owner: id, primary: nil) == nil)
        #expect(await credentials.calls == 0)
    }

    @Test func noKeyInstallAndLegacyHostedSelectionStayOnDevice() async throws {
        let settings = SettingsStore(defaults: defaults)
        func launch()->AgentProfiles {
            let profiles = AgentProfiles(owner:settings.profile,defaults:defaults,credentials:credentials,includesLocalModel:true)
            profiles.speechSettings = settings
            return profiles
        }
        let fresh=launch()
        #expect(fresh.localOnly && fresh.selected == .onDevice)
        #expect(try await fresh.key(for:.onDevice) == nil)
        #expect(await credentials.calls==0)
        let legacy=open(settings.profile)
        try await legacy.save(hosted,newKey:token)
        legacy.select(hosted.id)
        let imported=launch()
        #expect(imported.selected == .onDevice && imported.available.first == .onDevice && imported.available.allSatisfy(\.runsLocally))
        #expect(!imported.smartRouting && imported.smartHelper(owner: settings.profile, primary: hosted) == nil)
        imported.select(nil)
        imported.select(hosted.id)
        #expect(imported.selected == .onDevice)
        #expect(imported.setLocalOnly(false))
        #expect(launch().selected == .onDevice)
        #expect(imported.choose(hosted, localOnly: false))
        #expect(launch().selected == hosted)
        imported.setLocalOnly(true)
        #expect(launch().selected == .onDevice)
        #expect(launch().entries.filter{$0.id==AgentProfile.onDevice.id}.count==1)
        var custom=local
        custom.vision=true
        try await imported.save(custom,newKey:nil)
        imported.select(custom.id)
        #expect(launch().selected == custom)
        #expect(imported.setLocalOnly(false))
        #expect(imported.setLocalOnly(true))
        #expect(launch().selected == custom)
        await #expect(throws: (any Error).self) { try await imported.remove(custom.id) }
        imported.select(AgentProfile.onDevice.id)
        try await imported.remove(custom.id)
        #expect(launch().selected == .onDevice)
        #expect(await credentials.calls==1)
    }

    @Test func missingInstallDoesNotTryAnyExternalModel() async {
        let server=LocalModelServer(bundle:URL(fileURLWithPath:"/no-install/Build/Cloudy.app"))
        do {try await server.ready(); Issue.record("Started without weights")}
        catch {#expect(error is LocalModelServer.Issue)}
        #expect(!server.available && !server.starting)
        #expect(server.status=="Setup needed")
    }

    @Test func readyLocalModelNeedsNoInitialSleep() async throws {
        let model = AgentProfile.onDevice.model
        let ready = try await LocalModelServer.waitForModel(model, isCurrent: { true }, wait: { _ in
            Issue.record("A ready server should not incur a polling delay")
        }) { return [model] }
        #expect(ready)
    }

    @Test func localModelRetriesBackOffUntilTheExpectedIDAppears() async throws {
        let start = ContinuousClock.now
        var time = start
        var probes: [Duration] = []
        let ready = try await LocalModelServer.waitForModel(
            AgentProfile.onDevice.model, isCurrent: { true },
            now: { time }, wait: { time = time.advanced(by: $0) }
        ) {
            probes.append(start.duration(to: time))
            switch probes.count {
            case 1: throw URLError(.cannotConnectToHost)
            case 2...5: return [AgentProfile.community.model]
            default: return [AgentProfile.onDevice.model]
            }
        }
        #expect(ready)
        #expect(probes == [.zero, .milliseconds(20), .milliseconds(60), .milliseconds(140),
                           .milliseconds(300), .milliseconds(460)])
    }

    @Test(arguments: [false, true])
    func localModelStartupCountsProbeTimeAgainstOneDeadline(matchingAtDeadline: Bool) async throws {
        let start = ContinuousClock.now
        var time = start
        var probes = 0
        let ready = try await LocalModelServer.waitForModel(
            AgentProfile.onDevice.model, isCurrent: { true },
            now: { time }, wait: { time = time.advanced(by: $0) }
        ) {
            probes += 1
            // A miss leaves 5 ms for the final wait. A match at expiry is too late.
            time = time.advanced(by: matchingAtDeadline ? .seconds(45) : .milliseconds(44_995))
            return matchingAtDeadline ? [AgentProfile.onDevice.model] : []
        }
        #expect(!ready && probes == 1)
        #expect(start.duration(to: time) == .seconds(45))
    }

    @Test func stoppedLocalServerCannotPublishAnInFlightResult() async throws {
        var current = true
        let ready = try await LocalModelServer.waitForModel(AgentProfile.onDevice.model, isCurrent: { current },
            wait: { _ in Issue.record("Retried a stopped server") }) {
            current = false
            return [AgentProfile.onDevice.model]
        }
        #expect(!ready)
    }

    @Test func cancelledLocalStartupDiscardsAMatchingCatalog() async {
        let task = Task { @MainActor in
            try await LocalModelServer.waitForModel(AgentProfile.onDevice.model, isCurrent: { true },
                wait: { _ in Issue.record("Retried after cancellation") }) {
                withUnsafeCurrentTask { $0?.cancel() }
                return [AgentProfile.onDevice.model]
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func localOnlyRejectsBuiltInHostedAndExplicitCloudModels() throws {
        var cloud = local
        cloud.model = "example:32b-cloud"
        #expect(cloud.isLocal && !cloud.runsLocally)
        for profile: AgentProfile? in [nil, hosted, cloud] {
            #expect(throws: WindowPlanError.localOnly) {
                try AgentRoute.requireProvider(profile, localOnly: true)
            }
            try AgentRoute.requireProvider(profile, localOnly: false)
        }
        try AgentRoute.requireProvider(local, localOnly: true)
    }

    @Test func removedProfileStopsCapturedAndNewWindowRoutesBeforeAttachment() async throws {
        let settings = SettingsStore(defaults: defaults)
        let profiles = open(settings.profile)
        try await profiles.save(local, newKey: nil)
        profiles.select(local.id)
        let hub = AgentHub(store: settings, profiles: profiles) { _ in
            Issue.record("An unavailable profile acquired a window")
            return BackgroundDriveTests.Surface()
        }
        defer { hub.shutdown() }
        let route = try hub.checkedRoute(using: local.id)
        #expect(route.local)
        profiles.select(nil)
        try await profiles.remove(local.id)
        #expect(throws: WindowPlanError.missing) { try route.checkDispatch() }
        let target = WindowWorkspace.Choice(id: 42, pid: 43, name: "Fixture")
        #expect(throws: WindowPlanError.missing) {
            try hub.submit("Read the value", to: target, using: local.id)
        }
        #expect(hub.tasks.isEmpty)
        #expect(await credentials.calls == 0)
    }

    @Test func editingTheDestinationDoesNotReuseAnotherServicesConversation() {
        let settings=SettingsStore(defaults:defaults)
        let profiles=open()
        func route(_ entry:AgentProfile?) -> AgentRoute {
            AgentRoute(store:settings,profiles:profiles,custom:entry)
        }
        #expect(route(nil).context==settings.profile)
        let key=route(hosted).context
        var revised=hosted
        revised.name="Renamed only"
        #expect(route(revised).context==key)
        revised.baseURL=local.baseURL
        #expect(route(revised).context != key && route(revised).local)
        let localKey=route(revised).context
        revised.model="example:32b-cloud"
        #expect(!route(revised).local && revised.cloudTag && revised.isLocal)
        #expect(route(revised).context != localKey)
    }

    @Test func switchingAndRestartKeepOnlyMetadataInDefaults() async throws {
        let store = open()
        #expect(store.entries.isEmpty && store.selected == nil)
        store.select(UUID())
        #expect(defaults.writes == 0)
        try await store.save(hosted, newKey: token)
        try await store.save(local, newKey: nil)
        #expect(store.selectedID == nil)
        store.select(hosted.id)
        let writes = defaults.writes
        store.select(UUID())
        #expect(defaults.writes == writes)
        #expect(store.selected == hosted)
        let restored = open()
        #expect(restored.entries == [hosted, local])
        #expect(restored.selected == hosted && hosted.vision && !local.vision)
        #expect(try await restored.key(for: hosted) == token)
        restored.select(local.id)
        #expect(open().selected == local)
        restored.select(nil)
        #expect(open().selectedID == nil)
        #expect(defaults.records.count == 1)
        let data = try #require(defaults.records.values.first)
        #expect(data.range(of: Data(token.utf8)) == nil)
        #expect(defaults.records.keys.first?.contains(owner.uuidString) == true)
    }

    @Test func distinctOwnersAndAgentsNeverShareKeys() async throws {
        let first = open()
        try await first.save(hosted, newKey: token)
        first.select(hosted.id)
        var another = hosted
        another.id = UUID()
        another.name = "Second"
        await #expect(throws: CredentialIssue.missing) { try await first.save(another, newKey: nil) }
        try await first.save(another, newKey: "second-fixture")
        let otherOwner = UUID()
        let second = open(otherOwner)
        #expect(second.entries.isEmpty && second.selectedID == nil)
        await #expect(throws: CredentialIssue.missing) { try await second.key(for: hosted) }
        try await second.save(hosted, newKey: "other-owner-fixture")
        #expect(try await first.key(for: hosted) == token)
        #expect(try await first.key(for: another) == "second-fixture")
        #expect(try await open(otherOwner).key(for: hosted) == "other-owner-fixture")
        try await first.remove(another.id)
        #expect(open().selected == hosted)
        let calls = await credentials.calls
        let writes = defaults.writes
        await #expect(throws: (any Error).self) { try await first.remove(hosted.id) }
        #expect(await credentials.calls == calls)
        #expect(defaults.writes == writes && open().selected == hosted)
        first.select(nil)
        try await first.remove(hosted.id)
        #expect(open().selectedID == nil && open().entries.isEmpty)
        #expect(await credentials.keys.count == 1)
        #expect(try await second.key(for: hosted) == "other-owner-fixture")
    }

    @Test func settingsIdentityIsPreservedAndMissingKeysAreNotReused() async throws {
        let settings = SettingsStore(defaults: defaults)
        let original = defaults.records
        let store = open(settings.profile)
        try await store.save(hosted, newKey: token)
        store.select(hosted.id)
        try await store.save(hosted, newKey: "rotated-fixture")
        let owner = SettingsStore(defaults: defaults).profile
        #expect(owner == settings.profile)
        #expect(original.allSatisfy { defaults.records[$0.key] == $0.value })
        #expect(try await open(owner).key(for: hosted) == "rotated-fixture")

        let missing = AgentProfiles(owner: owner, defaults: defaults, credentials: ProfileCredentials())
        let writes = defaults.writes
        await #expect(throws: CredentialIssue.missing) { try await missing.save(hosted, newKey: nil) }
        await #expect(throws: CredentialIssue.missing) { try await missing.key(for: hosted) }
        #expect(missing.selected == hosted && defaults.writes == writes)
    }

    @Test func invalidStoredEndpointsAndDanglingSelectionsAreDropped() async throws {
        let store = open()
        try await store.save(local, newKey: nil)
        let key = try #require(defaults.records.keys.first)
        let data = try #require(defaults.records[key])
        var record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let invalid = ["id": hosted.id.uuidString, "baseURL": "http://example.org/v1",
                       "name": "Invalid", "model": "model", "vision": true] as [String: Any]
        let valid = try #require(record["entries"] as? [[String: Any]])
        record["entries"] = valid + [invalid] + valid
        record["selectedID"] = hosted.id.uuidString
        defaults.records[key] = try JSONSerialization.data(withJSONObject: record)
        let restored = open()
        #expect(restored.entries == [local] && restored.selectedID == nil)
        let writes = defaults.writes
        restored.select(hosted.id)
        #expect(defaults.writes == writes)
        #expect(await credentials.calls == 0)
    }

    @Test func staleSelectionCannotResurrectARemovedAgent() async throws {
        let first = open()
        try await first.save(local, newKey: nil)
        let second = open()
        try await first.remove(local.id)
        let writes = defaults.writes
        second.select(local.id)
        #expect(defaults.writes == writes)
        #expect(second.entries.isEmpty && second.selectedID == nil)
        #expect(open().entries.isEmpty)
    }

    @Test func editedOriginPortOrPathRequiresANewKey() async throws {
        let store = open()
        try await store.save(hosted, newKey: token)
        store.select(hosted.id)
        var edited = hosted
        edited.name = "Renamed"
        edited.model = "other/model"
        edited.vision = false
        try await store.save(edited, newKey: nil)
        #expect(try await store.key(for: edited) == token)
        let calls = await credentials.calls
        for url in ["https://other.example/team/v1", "https://provider.example:9443/team/v1",
                    "https://provider.example/Team/v1", "https://provider.example/other/v1"] {
            var draft = edited
            draft.baseURL = url
            await #expect(throws: CredentialIssue.missing) { try await store.key(for: draft) }
            await #expect(throws: CredentialIssue.missing) { try await store.save(draft, newKey: nil) }
            #expect(open().selected == edited)
        }
        #expect(await credentials.calls == calls)
        var changed = edited
        changed.baseURL = "https://provider.example/other/v1"
        try await store.save(changed, newKey: "replacement-fixture")
        #expect(open().selected == changed)
        #expect(await credentials.keys.count == 1)
        await #expect(throws: CredentialIssue.missing) { try await store.key(for: edited) }
        #expect(try await open().key(for: changed) == "replacement-fixture")
    }

    @Test func loopbackNeverStoresOrReturnsAKey() async throws {
        let store = open()
        #expect(local.isLocal && !hosted.isLocal)
        try await store.save(local, newKey: token)
        #expect(try await store.key(for: local) == nil)
        try await store.remove(local.id)
        #expect(await credentials.calls == 0)
        try await store.save(hosted, newKey: token)
        var changed = hosted
        changed.baseURL = local.baseURL
        #expect(try await store.key(for: changed) == nil)
        try await store.save(changed, newKey: nil)
        #expect(await credentials.keys.isEmpty)
        await #expect(throws: CredentialIssue.missing) { try await store.save(hosted, newKey: nil) }
        #expect(try await open().key(for: changed) == nil)
    }

    @Test func rejectsInvalidDraftsBeforeStorage() async {
        let store = open()
        for url in ["http://provider.example/v1", "http://localhost:11434/v1", "http://127.0.0.1.example/v1",
                    "https://user:pass@provider.example/v1", "https://provider.example/v1?token=value",
                    "https://provider.example/v1#fragment", "https://provider.example/\(token)/v1", "file:///tmp/v1"] {
            var draft = hosted
            draft.baseURL = url
            await #expect(throws: (any Error).self) { try await store.save(draft, newKey: token) }
        }
        for (name, model) in [("  ", "model"), ("Alias", ""), ("sk-fixture", "model"), ("Alias", "sk-fixture"),
                              (token, "model"), ("Alias", token), ("Alias", String(repeating: "m", count: 513))] {
            var draft = hosted
            draft.name = name
            draft.model = model
            await #expect(throws: (any Error).self) { try await store.save(draft, newKey: token) }
        }
        await #expect(throws: CredentialIssue.invalidFormat) { try await store.save(hosted, newKey: "Bearer fixture") }
        #expect(store.entries.isEmpty && defaults.writes == 0)
        #expect(await credentials.calls == 0)
    }

    @Test func failedCredentialChangesLeaveSelectionAndDataIntact() async throws {
        let store = open()
        try await store.save(hosted, newKey: token)
        store.select(hosted.id)
        let writes = defaults.writes
        await credentials.setLocked(true)
        var edited = hosted
        edited.baseURL = "https://different.example/team/v1"
        await #expect(throws: CredentialIssue.locked) { try await store.save(edited, newKey: "new-fixture") }
        await #expect(throws: CredentialIssue.locked) { try await store.save(hosted, newKey: nil) }
        #expect(defaults.writes == writes && store.selected == hosted)
        store.select(nil)
        let beforeRemoval = defaults.writes
        await #expect(throws: CredentialIssue.locked) { try await store.remove(hosted.id) }
        #expect(defaults.writes == beforeRemoval && store.entries.contains(hosted))
        await credentials.setLocked(false)
        #expect(try await open().key(for: hosted) == token)
    }
}
#endif
