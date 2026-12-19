#if SWIFT_PACKAGE
import AssistantCore
import CryptoKit
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct FeatureSweep3Tests {
    private final class MemoryDefaults: UserDefaults {
        private var values: [String: Data] = [:]
        override func data(forKey key: String) -> Data? { values[key] }
        override func set(_ value: Any?, forKey key: String) { values[key] = value as? Data }
    }

    @Test(arguments: [0, 24])
    func savedTaskMovesFromPausedToFinishedAcrossReopens(voiceTaskCount: Int) throws {
        let profile = UUID()
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/test-saved-history-\(profile.uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(data: Data(repeating: 0x37, count: 32))
        var clock = Date(timeIntervalSince1970: 1_750_000_000)
        func open() throws -> AgentJournal {
            try AgentJournal(profile: profile, notes: 2, words: 3, memory: 4, retention: 30,
                             directory: directory, key: key, now: { clock })
        }
        func rows() throws -> [AgentJournalStore.SavedTask] {
            let snapshot = try AgentJournalStore.savedSnapshot(directory: directory, profile: profile)
            return try #require(snapshot).rows(key: key, days: 30, now: clock)
        }

        let paused: Int
        do {
            let journal = try open()
            paused = try journal.begin("Draft outline", spoken: false)
            try journal.finish(false)
        }
        #expect(try rows() == [.init(closed: clock, finished: false)])
        let other: Date
        do {
            let journal = try open()
            #expect(try journal.context().isEmpty)
            // Move the paused task beyond the 20 newest IDs, within retention.
            for _ in 0..<voiceTaskCount {
                clock.addTimeInterval(86_400)
                _ = try journal.begin("Voice task", spoken: true)
                try journal.finish(true)
            }
            clock.addTimeInterval(60)
            other = clock
            _ = try journal.begin("Check headings", spoken: false)
            try journal.finish(true)
            clock.addTimeInterval(60)
            try journal.resume(paused)
            try journal.finish(true)
        }
        let expected = [AgentJournalStore.SavedTask(closed: clock, finished: true),
                        AgentJournalStore.SavedTask(closed: other, finished: true)]
        #expect(try rows() == expected)
        do {
            let journal = try open()
            #expect(throws: JournalError.self) { try journal.resume(paused) }
        }
        #expect(try rows() == expected)
    }

    @Test func recordingDependenciesAndResetSurviveReload() {
        let defaults = MemoryDefaults()
        let store = SettingsStore(defaults: defaults)
        for id in ["video", "mic", "systemAudio", "split"] { #expect(!store.enabled(id)) }
        #expect(!store.set("mic", "1"))
        #expect(!store.set("interval", "10"))
        #expect(store.set("video", "1"))
        #expect(store.set("mic", "1"))
        #expect(store.set("split", "1"))
        #expect(store.set("interval", "10"))
        let restored = SettingsStore(defaults: defaults)
        #expect(restored.enabled("mic"))
        #expect(restored.value("interval") == "10")
        #expect(restored.set("video", "0"))
        #expect(!restored.set("interval", "15"))
        restored.reset(.record)
        store.reload()
        #expect(!store.enabled("mic"))
        #expect(!store.enabled("split"))
        #expect(store.value("interval") == "5")
    }

    @Test func diagnosticRedactionPreservesAdjacentEvents() {
        let trace = "start\nAuthorization: Bearer fixtureA\nAPI_KEY=fixtureB\nelapsed=12\nbearer fixtureC\nend"
        let cleaned = LogRedactor.clean(trace)
        #expect(cleaned == "start\n[redacted]\n[redacted]\nelapsed=12\n[redacted]\nend")
        #expect(LogRedactor.clean(cleaned) == cleaned)
    }

    @Test func refusedRequestsDoNotConsumeBudgetOrResetUsage() throws {
        let budget = AgentBudget()
        budget.ceiling = 1
        try budget.reserve()
        #expect(throws: AgentFailure.limit) { try budget.reserve() }
        #expect(budget.used == 1)
        budget.ceiling = 2
        try budget.reserve()
        budget.ceiling = 0
        try budget.reserve()
        #expect(budget.used == 3)
        let fresh = AgentBudget()
        #expect(fresh.used == 0)
        #expect(fresh.ceiling == 0)
    }

    @Test func remotePreferencesCannotRedirectLocalDestination() {
        let defaults = MemoryDefaults()
        let store = SettingsStore(defaults: defaults)
        #expect(store.set("remotePin", "1"))
        #expect(!store.set("target", "Other Mac"))
        let restored = SettingsStore(defaults: defaults)
        #expect(restored.enabled("remotePin"))
        #expect(restored.value("target") == "This Mac")
    }
}
#endif
