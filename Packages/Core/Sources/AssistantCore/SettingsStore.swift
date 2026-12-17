import Foundation
import Observation

@MainActor @Observable
public final class SettingsStore {
    private struct Snapshot: Codable {
        var revision = 0
        var profile = UUID()
        var page: SettingsPage.RawValue = SettingsPage.general.rawValue
        var values: [String: String] = [:]
        var directory: URL?
    }
    private let defaults: UserDefaults
    private static let key = "desktop.settings.v1"
    private var snapshot: Snapshot
    public var profile: UUID { snapshot.profile }
    public var revision: Int { snapshot.revision }
    public var pages: [SettingsPage] { SettingsPage.allCases.filter { $0 != .developer || enabled("developer") } }
    public var page: SettingsPage {
        get { pages.first { $0.rawValue == snapshot.page } ?? .general }
        set {
            reload()
            guard pages.contains(newValue), page != newValue else { return }
            snapshot.page = newValue.rawValue
            persist()
        }
    }
    public var folder: URL {
        snapshot.directory ?? URL.documentsDirectory.appendingPathComponent("DesktopAssistant", isDirectory: true)
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = Self.read(defaults) {
            snapshot = saved
        } else {
            snapshot = Snapshot()
            persist()
        }
    }

    private static func read(_ defaults: UserDefaults) -> Snapshot? {
        guard let data = defaults.data(forKey: key),
              var s = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        s.values = s.values.reduce(into: [:]) { result, pair in
            guard let row = SettingsRegistry.rows[pair.key] else { return }
            if case .action = row.kind { return }
            if case .info = row.kind { return }
            result[pair.key] = row.restored(pair.value)
        }
        if s.directory?.isFileURL == false { s.directory = nil }
        return s
    }

    private func persist() {
        snapshot.revision += 1
        if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: Self.key) }
    }

    public func reload() {
        if let updated = Self.read(defaults), updated.revision > revision { snapshot = updated }
    }

    public func value(_ id: String) -> String {
        snapshot.values[id] ?? SettingsRegistry.rows[id]?.initial ?? ""
    }
    public func enabled(_ id: String) -> Bool { value(id) == "1" }

    public func allowed(_ option: String, for id: String) -> Bool {
        let defaults = ModelDefaults.current
        switch id {
        case "agent", "voice", "transcribe": return ModelCatalog.matches(option,role:id)
        case "effort":
            if option == "Automatic" { return true }
            guard value("agent") == defaults.agent else { return false }
            if option == "Custom" { return !defaults.efforts.isEmpty }
            return Self.effortCode(option).map(defaults.efforts.contains) ?? false
        case "speed":
            let agent = value("agent")
            if option == "Ultrafast" { return defaults.ultraModels.contains(agent) }
            if option == "Fast" { return defaults.fast && (agent == defaults.agent || defaults.fastModels.contains(agent)) }
            return option == "Standard"
        default: return true
        }
    }

    private static func effortCode(_ option: String) -> String? {
        ["None": "none", "Extra Low": "xlow", "Low": "low", "Medium": "medium", "High": "high",
         "Extra High": "xhigh", "2× High": "2xhigh", "3× High": "3xhigh", "Max": "max"][option]
    }

    public var reasoning: String? {
        let choice = value("effort")
        guard allowed(choice, for: "effort") else { return nil }
        return choice == "Custom" ? value("customEffort") : Self.effortCode(choice)
    }

    public func disabledReason(_ row: RowDescriptor) -> String? {
        if let parent = row.requires, let owner = SettingsRegistry.rows[parent] {
            if let reason = disabledReason(owner) { return reason }
            if !enabled(parent) { return "Turn on “" + owner.title + "” first." }
        }
        switch row.id {
        case "retainShortcut": return "Set an open shortcut first."
        case "delay" where enabled("instant"): return "Turn off instant typing to change the delay."
        case "fps" where value("fpsMode") != "Fixed": return "Select a fixed frame rate first."
        case "customEffort" where value("effort") != "Custom": return "Choose Custom reasoning first."
        default: return nil
        }
    }

    @discardableResult public func set(_ id: String, _ value: String) -> Bool {
        reload()
        guard let row = SettingsRegistry.rows[id], row.accepts(value),
              allowed(value, for: id), disabledReason(row) == nil else { return false }
        guard self.value(id) != value else { return true }
        snapshot.values[id] = value
        if id == "agent" {
            for pair in [("effort", "Automatic"), ("speed", "Standard")] where !allowed(self.value(pair.0), for: pair.0) {
                snapshot.values[pair.0] = pair.1
            }
        }
        if id == "developer", value == "0", snapshot.page == SettingsPage.developer.rawValue {
            snapshot.page = SettingsPage.general.rawValue
        }
        persist()
        return true
    }

    /// A single revision prevents observers seeing an intermediate model/tier pair.
    public func selectSpeed(_ tier:String,model:String,available:[String]) -> Bool {
        guard ModelSpeed.supported(tier,available:available).contains(model),
              SettingsRegistry.rows["agent"]?.accepts(model) == true else { return false }
        reload()
        snapshot.values["agent"] = model
        snapshot.values["speed"] = tier
        if !allowed(value("effort"),for:"effort") { snapshot.values["effort"] = "Automatic" }
        persist()
        return true
    }

    public func chooseFolder(_ url: URL) -> Bool {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              FileManager.default.isWritableFile(atPath: url.path),
              LogRedactor.clean(url.path) == url.path else { return false }
        reload()
        snapshot.directory = url.standardizedFileURL
        persist()
        return true
    }

    public func reset(_ page: SettingsPage) {
        reload()
        for group in SettingsRegistry.sections where group.page == page {
            for row in group.rows { snapshot.values.removeValue(forKey: row.id) }
        }
        if page == .record { snapshot.directory = nil }
        if !pages.contains(where: { $0.rawValue == snapshot.page }) { snapshot.page = SettingsPage.general.rawValue }
        persist()
    }
}
