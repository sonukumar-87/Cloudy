import AssistantCore
import Foundation
import Observation

struct AgentProfile: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var baseURL: String
    var model: String
    var vision: Bool

    init(id: UUID = UUID(), name: String, baseURL: String, model: String, vision: Bool = true) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.vision = vision
    }

    var isLocal: Bool { (try? CompatibleEndpoint(baseURL: baseURL).isLocal) == true }
    var cloudTag: Bool {isLocal && CompatibleEndpoint.isExplicitOllamaCloudModel(model)}
    var runsLocally: Bool {isLocal && !cloudTag}
    static let onDevice = AgentProfile(id:UUID(uuidString:"3DB7441C-FDD1-4F36-B13F-EF1198B52158")!,
        name:"Qwen3.5 0.8B · On this Mac",baseURL:"http://127.0.0.1:18473/v1",model:"cloudy-qwen")

    static let community=AgentProfile(id:UUID(uuidString:"72839FD5-914B-4510-AC02-B188BF6E6B56")!,
        name:"Qwen3.5 0.8B · Uncensored",baseURL:"http://127.0.0.1:18474/v1",model:"cloudy-community")
    // This is a first-party CLI destination. Never pass it to the HTTP
    // adapter or create a per-provider key for a subscription login.
    static let codex=AgentProfile(id:UUID(uuidString:"E4689A98-AE6F-432D-A2DB-AF9805178673")!,
        name:"Codex · ChatGPT",baseURL:"codex://chatgpt",model:"codex-default")
    static var qwenIDs:Set<UUID> {[onDevice.id,community.id]}
    static var reservedIDs:Set<UUID> {qwenIDs.union([codex.id])}
    var managedQwen:Bool {self == .onDevice || self == .community}
    @MainActor var runtime:LocalModelServer? {
        if self == .onDevice {return .shared}
        if self == .community {return .variant}
        return nil
    }

    fileprivate func validated() throws -> Self {
        _ = try CompatibleEndpoint(baseURL: baseURL)
        var entry = self
        entry.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = #"(?i)\b(?:sk-|bearer\s+|(?:authorization|api[_-]?key)\s*[:=])"#
        guard !entry.name.isEmpty, entry.name.rangeOfCharacter(from: .controlCharacters) == nil,
              (1...512).contains(entry.model.utf8.count), entry.model.utf8.allSatisfy({ (33...126).contains($0) }),
              [entry.name, entry.model, baseURL].allSatisfy({
                  $0.range(of: secret, options: .regularExpression) == nil
              }) else { throw AgentProfileIssue.invalidDetails }
        return entry
    }

    /// Also catch a pasted provider token with no recognizable prefix.
    fileprivate func checkMetadata(against key: String) throws {
        guard name != key, model != key, !baseURL.split(separator: "/").contains(Substring(key)) else {
            throw AgentProfileIssue.invalidDetails
        }
    }
}

private enum AgentProfileIssue: LocalizedError {
    case invalidDetails, busy, selected

    var errorDescription: String? {
        switch self {
        case .invalidDetails: "Enter an agent name and model ID. Keep the API key in the key field."
        case .selected: "Choose another main bar model before removing this one."
        case .busy: "This agent is being updated. Try again in a moment."
        }
    }
}

@MainActor @Observable
final class AgentProfiles {
    private struct Snapshot: Codable {
        var entries: [AgentProfile]
        var selectedID: UUID?
        var localHelperID: UUID?
        var localOnly: Bool?
        var smartRouting: Bool?
    }

    private let owner: UUID
    private let defaults: UserDefaults
    private let storageKey: String
    private let includesLocalModel: Bool
    private let installed:[AgentProfile]
    // The hub supplies the same live preferences used by Voice and request dispatch.
    @ObservationIgnored var speechSettings: SettingsStore?
    private(set) var localOnly: Bool
    private let credentials: any AgentCredentialStore
    @ObservationIgnored private var lastRead: Data?
    @ObservationIgnored private var updating: Set<UUID> = []

    private(set) var entries: [AgentProfile] = []
    private(set) var selectedID: UUID?
    var selected: AgentProfile? { entries.first { $0.id == selectedID } }
    private(set) var localHelperID: UUID?
    private(set) var smartRouting: Bool = false
    var localHelpers: [AgentProfile] { entries.filter(\.runsLocally) }
    var available: [AgentProfile] {localOnly ? localHelpers : entries}
    @ObservationIgnored private var unavailable: (entry: AgentProfile, until: ContinuousClock.Instant)?

    convenience init(owner: UUID, includesLocalModel:Bool = false) {
        self.init(owner: owner, defaults: .standard, credentials: AgentVault(),includesLocalModel:includesLocalModel)
    }

    init(owner: UUID, defaults: UserDefaults, credentials: any AgentCredentialStore,includesLocalModel:Bool=false) {
        self.owner = owner
        self.includesLocalModel=includesLocalModel
        installed=includesLocalModel ? (LocalModelServer.variant.installed ? [.onDevice,.community,.codex]:[.onDevice,.codex]) : []
        localOnly=includesLocalModel
        self.defaults = defaults
        self.credentials = credentials
        storageKey = "desktop.agent-profiles.v1." + owner.uuidString
        if includesLocalModel {entries=installed;selectedID=AgentProfile.onDevice.id}
        reloadIfChanged()
    }

    /// Policy-only changes keep the current planner whenever it is eligible.
    /// A nil main-bar ID means OpenAI, so never infer it from a missing model.
    @discardableResult
    func setLocalOnly(_ enabled: Bool) -> Bool {
        reloadIfChanged()
        guard enabled != localOnly else { return true }
        guard enabled || selected != nil else { return false }
        return commitSelection(selectedID, localOnly: enabled)
    }

    /// Resolve an explicit setup choice against the latest exact profile before
    /// changing either policy or speech. Nil here explicitly selects OpenAI.
    func choose(_ model: AgentProfile?, localOnly enabled: Bool) -> Bool {
        reloadIfChanged()
        if let model {
            guard entries.contains(model), model.vision, !updating.contains(model.id),
                  !enabled || model.runsLocally else { return false }
        } else if enabled { return false }
        return commitSelection(model?.id, localOnly: enabled)
    }

    private func commitSelection(_ id: UUID?, localOnly enabled: Bool) -> Bool {
        guard localOnly != enabled || selectedID != id else { return true }
        if !enabled && (localOnly || selectedID == AgentProfile.codex.id) {
            // Clear inactive speech choices before opening their gate. Local only
            // blocks all paid speech. Codex blocks only clips and legacy replies.
            guard let settings = speechSettings else { return false }
            settings.reload()
            guard settings.profile == owner else { return false }
            for key in ["speechInput", "speechReply"] where localOnly || settings.value(key) == "OpenAI" {
                guard settings.set(key, "On this Mac") else { return false }
            }
        }
        selectedID = id
        localOnly = enabled
        persist()
        return true
    }

    private func selectOnDevice() {
        if let selected, selected.runsLocally && selected.vision { return }
        // Prefer built-in Qwen over a custom server that merely came first on reload.
        selectedID = includesLocalModel ? AgentProfile.onDevice.id : localHelpers.first(where: \.vision)?.id
    }

    // Another settings window may have removed a profile since this view opened.
    private func reloadIfChanged() {
        let data = defaults.data(forKey: storageKey)
        guard data != lastRead else { return }
        lastRead = data
        guard let data, let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            localOnly=includesLocalModel
            selectedID = includesLocalModel ? AgentProfile.onDevice.id : nil
            localHelperID = nil
            smartRouting = false
            entries = installed
            return
        }
        var seen = AgentProfile.reservedIDs
        entries = snapshot.entries.compactMap { entry in
            guard let valid = try? entry.validated(), seen.insert(valid.id).inserted else { return nil }
            return valid
        }
        entries.append(contentsOf:installed)
        selectedID = entries.first { $0.id == snapshot.selectedID }?.id
        // Hosted access with no saved ID is an explicit OpenAI choice. A saved
        // ID that no longer resolves must never turn into that choice.
        let missingSelection = snapshot.selectedID != nil && selectedID == nil
        localOnly = missingSelection || (snapshot.localOnly ?? includesLocalModel)
        smartRouting = snapshot.smartRouting == true && includesLocalModel && !missingSelection
        if localOnly {selectOnDevice()}
        localHelperID = localHelpers.first { $0.id == snapshot.localHelperID }?.id
    }

    private func persist() {
        if localOnly {selectOnDevice()}
        // Even without built-ins, keep a recovered lock across subsequent saves.
        // An unmanaged store's default false still carries no hosted opt-in.
        let snapshot = Snapshot(entries: entries.filter{!AgentProfile.reservedIDs.contains($0.id)}, selectedID: selectedID,
                                localHelperID: localHelperID, localOnly: (includesLocalModel || localOnly) ? localOnly : nil,
                                smartRouting: includesLocalModel ? smartRouting : nil)
        if let data = try? JSONEncoder().encode(snapshot) {
            lastRead = data
            defaults.set(data, forKey: storageKey)
        }
    }

    func select(_ id: UUID?) {
        reloadIfChanged()
        if let id, updating.contains(id) { return }
        guard !localOnly || localHelpers.contains(where:{$0.id==id && $0.vision}) else {return}
        guard id != selectedID, id == nil || entries.contains(where: { $0.id == id }) else { return }
        _ = commitSelection(id, localOnly: localOnly)
    }

    /// Only the built-in Qwen may receive button labels. Keep the independent
    /// request-only helper, selected primary and speech policy untouched.
    var canUseSmartRouting: Bool {
        guard !localOnly, entries.contains(.onDevice) else { return false }
        guard let primary = selected else { return selectedID == nil }
        return primary.vision && !primary.runsLocally && !updating.contains(primary.id)
    }

    func setSmartRouting(_ enabled: Bool) {
        let previous = selected
        reloadIfChanged()
        guard enabled != smartRouting,
              !enabled || (previous == selected && canUseSmartRouting) else { return }
        smartRouting = enabled
        persist()
    }

    /// Policy only. The route checks installation and runtime readiness
    /// separately and can revalidate this pairing immediately before use.
    func smartHelper(owner: UUID, primary: AgentProfile?) -> AgentProfile? {
        guard owner == self.owner else { return nil }
        reloadIfChanged()
        guard smartRouting, canUseSmartRouting, selected == primary else { return nil }
        return .onDevice
    }

    /// Separate, explicit consent. Adding a loopback model never enables routing.
    func selectLocalHelper(_ id: UUID?) {
        reloadIfChanged()
        guard id != localHelperID, id == nil || localHelpers.contains(where: { $0.id == id }) else { return }
        localHelperID = id
        unavailable = nil
        persist()
    }

    func helper(owner: UUID, primary: AgentProfile?) -> AgentProfile? {
        guard self.owner == owner, primary?.runsLocally != true, primary?.vision != false else { return nil }
        reloadIfChanged()
        guard selected == primary, let id = localHelperID, !updating.contains(id) else { return nil }
        return entries.first { $0.id == id && $0.runsLocally }
    }

    func coolingDown(_ entry: AgentProfile) -> Bool {
        guard let unavailable else { return false }
        return unavailable.entry == entry && ContinuousClock.now < unavailable.until
    }

    func deferHelper(_ entry: AgentProfile) {
        unavailable = (entry, .now.advanced(by: .seconds(30)))
    }

    private func binding(_ entry: AgentProfile) throws -> AgentCredentialID? {
        if entry == .codex {return nil}
        guard try !CompatibleEndpoint(baseURL: entry.baseURL).isLocal else { return nil }
        return AgentCredentialID(owner: owner, profile: entry.id, baseURL: entry.baseURL)
    }

    private func savedBinding(_ id: UUID) throws -> AgentCredentialID? {
        reloadIfChanged()
        return try entries.first { $0.id == id }.flatMap(binding)
    }

    func save(_ entry: AgentProfile, newKey: String?) async throws {
        guard !AgentProfile.reservedIDs.contains(entry.id) else {throw AgentProfileIssue.invalidDetails}
        let entry = try entry.validated()
        if let newKey { try entry.checkMetadata(against: newKey) }
        guard updating.insert(entry.id).inserted else { throw AgentProfileIssue.busy }
        defer { updating.remove(entry.id) }

        let previous = try savedBinding(entry.id)
        if let next = try binding(entry) {
            if let newKey {
                try CredentialVault.validate(newKey)
                try await credentials.save(newKey, for: next, replacing: previous)
            } else {
                guard previous == next else { throw CredentialIssue.missing }
                try entry.checkMetadata(against: await credentials.load(next))
            }
        } else if let previous {
            try await credentials.remove(previous)
        }

        reloadIfChanged()
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            let old = entries[index]
            if localHelperID == entry.id, old.baseURL != entry.baseURL || old.model != entry.model {
                localHelperID = nil
            }
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        persist()
    }

    /// A draft may change the model before fetching the catalog. Only its
    /// saved agent ID and exact endpoint authorize a hosted key lookup.
    func key(for entry: AgentProfile) async throws -> String? {
        guard let id = try binding(entry) else { return nil }
        guard !updating.contains(entry.id), try savedBinding(entry.id) == id else { throw CredentialIssue.missing }
        let key = try await credentials.load(id)
        guard !updating.contains(entry.id), try savedBinding(entry.id) == id else { throw CredentialIssue.missing }
        return key
    }

    func remove(_ id: UUID) async throws {
        guard !AgentProfile.reservedIDs.contains(id) else {throw AgentProfileIssue.invalidDetails}
        guard updating.insert(id).inserted else { throw AgentProfileIssue.busy }
        defer { updating.remove(id) }
        reloadIfChanged()
        guard selectedID != id else { throw AgentProfileIssue.selected }
        if let previous = try savedBinding(id) { try await credentials.remove(previous) }
        reloadIfChanged()
        guard entries.contains(where: { $0.id == id }) else { return }
        guard selectedID != id else { throw AgentProfileIssue.selected }
        if localHelperID == id { localHelperID = nil }
        entries.removeAll { $0.id == id }
        persist()
    }
}
