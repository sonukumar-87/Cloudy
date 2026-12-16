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
    case invalidDetails, busy

    var errorDescription: String? {
        switch self {
        case .invalidDetails: "Enter an agent name and model ID. Keep the API key in the key field."
        case .busy: "This agent is being updated. Try again in a moment."
        }
    }
}

@MainActor @Observable
final class AgentProfiles {
    private struct Snapshot: Codable {
        var entries: [AgentProfile]
        var selectedID: UUID?
    }

    private let owner: UUID
    private let defaults: UserDefaults
    private let storageKey: String
    private let credentials: any AgentCredentialStore
    @ObservationIgnored private var lastRead: Data?
    @ObservationIgnored private var updating: Set<UUID> = []

    private(set) var entries: [AgentProfile] = []
    private(set) var selectedID: UUID?
    var selected: AgentProfile? { entries.first { $0.id == selectedID } }

    convenience init(owner: UUID) {
        self.init(owner: owner, defaults: .standard, credentials: AgentVault())
    }

    init(owner: UUID, defaults: UserDefaults, credentials: any AgentCredentialStore) {
        self.owner = owner
        self.defaults = defaults
        self.credentials = credentials
        storageKey = "desktop.agent-profiles.v1." + owner.uuidString
        reloadIfChanged()
    }

    // Another settings window may have removed a profile since this view opened.
    private func reloadIfChanged() {
        let data = defaults.data(forKey: storageKey)
        guard data != lastRead else { return }
        lastRead = data
        guard let data, let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            selectedID = nil
            entries = []
            return
        }
        var seen: Set<UUID> = []
        entries = snapshot.entries.compactMap { entry in
            guard let valid = try? entry.validated(), seen.insert(valid.id).inserted else { return nil }
            return valid
        }
        selectedID = entries.first { $0.id == snapshot.selectedID }?.id
    }

    private func persist() {
        let snapshot = Snapshot(entries: entries, selectedID: selectedID)
        if let data = try? JSONEncoder().encode(snapshot) {
            lastRead = data
            defaults.set(data, forKey: storageKey)
        }
    }

    func select(_ id: UUID?) {
        reloadIfChanged()
        guard id != selectedID, id == nil || entries.contains(where: { $0.id == id }) else { return }
        selectedID = id
        persist()
    }

    private func binding(_ entry: AgentProfile) throws -> AgentCredentialID? {
        guard try !CompatibleEndpoint(baseURL: entry.baseURL).isLocal else { return nil }
        return AgentCredentialID(owner: owner, profile: entry.id, baseURL: entry.baseURL)
    }

    private func savedBinding(_ id: UUID) throws -> AgentCredentialID? {
        reloadIfChanged()
        return try entries.first { $0.id == id }.flatMap(binding)
    }

    func save(_ entry: AgentProfile, newKey: String?) async throws {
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
        guard updating.insert(id).inserted else { throw AgentProfileIssue.busy }
        defer { updating.remove(id) }
        if let previous = try savedBinding(id) { try await credentials.remove(previous) }
        reloadIfChanged()
        guard entries.contains(where: { $0.id == id }) else { return }
        if selectedID == id { selectedID = nil }
        entries.removeAll { $0.id == id }
        persist()
    }
}
