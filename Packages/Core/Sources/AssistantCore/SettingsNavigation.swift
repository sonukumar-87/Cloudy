import Foundation

/// Presentation order is independent of persisted identifiers and reset scope.
/// Search operates on public descriptors only, never on drafts or saved values.
public struct SettingsGroup: Identifiable, Sendable {
    public let page: SettingsPage
    public let title: String
    public let rows: [RowDescriptor]
    public let collapsible: Bool
    public var id: String { page.id + "." + title }

    private static let general: [(String, [String], Bool)] = [
        ("Responses", ["agent", "speed", "effort", "customEffort"], false),
        ("Keyboard shortcuts", ["openKey", "stopKey", "retainShortcut"], false),
        ("Opening the assistant", ["workMode", "focus", "hidden", "voiceStart", "autoAsk", "addressVoice", "speechInput", "speechReply", "replyModel", "replyVoice", "spokenStatus"], true),
        ("More model settings", ["instructions", "autoModel", "voice", "transcribe", "effortControl", "steps", "localFast"], true),
        ("Memory and usage", ["saveHistory", "notes", "words", "memory", "retention", "cost"], true),
        ("Advanced", ["developer"], true)
    ]

    public static func visible(page: SettingsPage, available: [SettingsPage], search: String,
                               customEffort: Bool) -> [Self] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var groups: [Self] = []
        func append(_ owner: SettingsPage, _ title: String, _ descriptors: [RowDescriptor], _ collapsed: Bool) {
            let matches = descriptors.filter { row in
                guard row.id != "customEffort" || customEffort else { return false }
                return needle.isEmpty || [owner.rawValue, title, row.title, row.hint]
                    .contains { $0.localizedCaseInsensitiveContains(needle) }
            }
            if !matches.isEmpty {
                groups.append(Self(page: owner, title: title, rows: matches, collapsible: collapsed && needle.isEmpty))
            }
        }
        for owner in available where !needle.isEmpty || page == owner {
            if owner == .general {
                for (title, ids, collapsed) in general {
                    append(owner, title, ids.compactMap { SettingsRegistry.rows[$0] }, collapsed)
                }
            } else {
                for section in SettingsRegistry.sections where section.page == owner {
                    append(owner, section.title, section.rows, owner == .developer && section.title != "Connections")
                }
            }
        }
        return groups
    }
}
