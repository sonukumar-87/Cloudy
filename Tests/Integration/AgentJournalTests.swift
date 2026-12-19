#if SWIFT_PACKAGE
import AssistantControl
import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import DesktopAssistant

@MainActor struct AgentJournalTests {
    private let profile = UUID()
    private let key = SymmetricKey(data: Data(repeating: 0x42, count: 32))
    private let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/f13-journal-tests-\(UUID().uuidString)")

    private func open(_ other: UUID? = nil, key alternate: SymmetricKey? = nil,
                      now: @escaping () -> Date = { .now }) throws -> AgentJournal {
        try AgentJournal(profile: other ?? profile, notes: 2, words: 3, memory: 2, retention: 30,
                         directory: directory, key: alternate ?? key, now: now)
    }

    private func command(_ kind: DesktopCommand.Kind, _ name: String, _ text: String = "",
                         _ options: [String: String] = [:]) -> DesktopCommand {
        var command = DesktopCommand(kind, line: 1)
        command.name = name
        command.text = text
        command.options = options
        return command
    }

    @Test func encryptedRestartRequiresLocalResume() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = "CanaryJournalContent"
        let path = ["path": "CanaryFile.md"]
        do {
            let journal = try open()
            #expect(try journal.begin("CanaryRequest", spoken: false) == 1)
            try journal.setPermanentMemory("CanaryMemory")
            #expect(throws: JournalError.self) { try journal.setPermanentMemory("one two three") }
            _ = try journal.handle(command(.task, "title", "CanaryTitle", ["id": "task1"]))
            _ = try journal.handle(command(.files, "write", marker, path))
            try journal.feedback("#1 click completed")
            #expect(throws: JournalError.self) { _ = try open() }
            let contents = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for file in contents {
                let data = try Data(contentsOf: file)
                for value in [marker, "CanaryRequest", "CanaryTitle", "CanaryMemory", "CanaryFile", "#1 click"] {
                    #expect(data.range(of: Data(value.utf8)) == nil)
                }
            }
            #expect(try journal.context().contains(marker))
        }
        #expect(throws: JournalError.self) { _ = try open(UUID()) }
        #expect(throws: JournalError.self) { _ = try open(key: SymmetricKey(data: Data(repeating: 0, count: 32))) }
        let reopened = try open()
        #expect(try reopened.context().isEmpty)
        #expect(throws: JournalError.self) { _ = try reopened.handle(command(.files, "read", "", path)) }
        try reopened.resume(1)
        let preview = try reopened.context()
        #expect(preview.contains(marker) && preview.contains("CanaryTitle"))
        #expect(!preview.contains("CanaryRequest") && !preview.contains("CanaryMemory") && !preview.contains("click"))
        #expect(try reopened.permanentMemory() == "CanaryMemory")
        #expect(try reopened.handle(command(.history, "items")).contains("#1 click completed"))
        try reopened.finish(true)
        #expect(throws: JournalError.self) { try reopened.resume(1) }
        #expect(try reopened.begin("another request", spoken: true) == 2)
        #expect(try !reopened.context().contains("Canary"))
        #expect(try !reopened.handle(command(.history, "items")).contains("Canary"))
        #expect(throws: JournalError.self) { _ = try reopened.handle(command(.history, "items", "", ["task": "1"])) }
    }

    @Test func boundedFilesAndAtomicPatch() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try open()
        let summary = String(repeating: "é", count: 256)
        #expect(throws: JournalError.self) { _ = try journal.begin(summary + "x", spoken: true) }
        #expect(try journal.begin(summary, spoken: true) == 1)
        func file(_ op: String, _ path: String, _ text: String = "") throws -> String {
            try journal.handle(command(.files, op, text, ["path": path]))
        }
        for bad in ["", "../x", "/x", "task2/x", "file:/x", "C:\\x", "x\u{0}", "task1/../x"] {
            #expect(throws: JournalError.self) { _ = try file("write", bad, "blocked") }
        }
        _ = try file("write", "task1/a.md", "one two")
        _ = try file("append", "a.md", " three")
        #expect(throws: JournalError.self) { _ = try file("append", "a.md", " four") }
        #expect(try file("read", "a.md") == "one two three")
        _ = try file("write", "b.md", "other")
        #expect(throws: JournalError.self) { _ = try file("write", "third", "no") }
        let patch = """
        *** Begin Patch
        *** Delete File: b.md
        *** Update File: task1/a.md
        @@
        -absent
        +changed
        *** End Patch
        """
        #expect(throws: JournalError.self) { _ = try journal.handle(command(.files, "patch", patch)) }
        #expect(try file("read", "b.md") == "other")
        _ = try journal.handle(command(.files, "patch", patch.replacingOccurrences(of: "absent", with: "one two three")))
        #expect(try file("read", "a.md") == "changed")
        #expect(try journal.handle(command(.files, "list")) == "a.md")
        #expect(try journal.handle(command(.files, "search", "hang")).contains("a.md"))
        #expect(throws: JournalError.self) { _ = try file("write", "bad", "password=fixture") }
    }

    @Test func temporaryRunsHaveIndependentNotesAndNeverReplaceSavedHistory() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        // The existing writer stays open throughout. A temporary run cannot
        // borrow that database, read its key or silently close that task.
        let saved = try open()
        _ = try saved.begin("saved", spoken: false)
        let path = ["path":"note.md"]
        _ = try saved.handle(command(.files, "write", "kept", path))
        let root = URL.applicationSupportDirectory.appending(path: "Cloudy/Profiles").appending(path:profile.uuidString)
        #expect(!FileManager.default.fileExists(atPath:root.path))
        for value in ["alpha", "beta"] {
            let temp = try AgentJournal(profile:profile, notes:2, words:3, memory:4, retention:30, persist:false)
            #expect(try temp.context().isEmpty)
            #expect(try temp.begin("temporary",spoken:true) == 1)
            #expect(throws: JournalError.self) { _ = try temp.handle(command(.files,"read","",path)) }
            _ = try temp.handle(command(.files, "write",value,path))
            #expect(try temp.handle(command(.files,"read","",path)) == value)
            #expect(try temp.context().contains(value))
            try temp.finish(true)
        }
        #expect(!FileManager.default.fileExists(atPath:root.path))
        #expect(try saved.handle(command(.files,"read","",path)) == "kept")
        try saved.finish(true)
    }

    @Test func retentionExpiresInactiveHistoryOnly() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let journal = try open()
            _ = try journal.begin("old request", spoken: false)
            _ = try journal.handle(command(.files, "write", "saved note", ["path": "notes.md"]))
            #expect(throws: JournalError.self) { try journal.feedback("untrusted observation") }
            try journal.feedback("#1 files completed")
            try journal.finish(false)
        }
        let future = Date.now.addingTimeInterval(31 * 86400)
        let journal = try AgentJournal(profile: profile, notes: 2, words: 3, memory: 2,
                                       retention: 30, directory: directory, key: key, now: { future })
        try journal.resume(1)
        #expect(try journal.context().contains("saved note"))
        let history = try journal.handle(command(.history, "items"))
        #expect(!history.contains("old request") && !history.contains("#1 files completed"))
        #expect(try journal.handle(command(.history, "windows")).contains("window1"))
    }

    private func snapshot(for destination: UUID? = nil) throws -> AgentJournalStore.SavedSnapshot {
        let page = try AgentJournalStore.savedSnapshot(directory: directory, profile: destination ?? profile)
        return try #require(page)
    }

    @Test func savedTasksReadOnlyEvenWithInterruptedWork() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        func contents() throws -> [String: Data] {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        }
        #expect(try AgentJournalStore.savedSnapshot(directory: directory, profile: profile) == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        do {
            let journal = try open()
            _ = try journal.begin("still working", spoken: false)
            #expect(throws: JournalError.conflict) {
                _ = try AgentJournalStore.savedSnapshot(directory: directory, profile: profile)
            }
            try journal.feedback("#1 click completed")
        }
        let before = try contents()
        #expect(try snapshot().rows(key: key, days: 30, now: .now).isEmpty)
        #expect(try contents() == before)
    }

    @Test func savedTasksOnlyExposeClosedNonvoiceMetadata() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        var clock = start
        do {
            let journal = try open(now: { clock })
            _ = try journal.begin("typed fixture", spoken: false)
            _ = try journal.handle(command(.task, "title", "private title"))
            try journal.feedback("#1 click completed")
            try journal.finish(true)
            clock.addTimeInterval(1)
            _ = try journal.begin("voice fixture", spoken: true)
            try journal.finish(true)
            clock.addTimeInterval(1)
            _ = try journal.begin("incomplete", spoken: false)
            try journal.finish(false)
        }
        let rows = try snapshot().rows(key: key, days: 30, now: clock)
        #expect(rows == [.init(closed: clock, finished: false), .init(closed: start, finished: true)])
        let row = try #require(rows.first)
        // The view supplies its own ordinal. Persistent IDs and free text stay out of the row.
        #expect(Set(Mirror(reflecting: row).children.compactMap { $0.label }) == ["closed", "finished"])
    }

    @Test func savedTasksRespectCurrentAndPrunedRetention() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        do {
            let journal = try open(now: { start })
            _ = try journal.begin("fixture", spoken: false)
            try journal.finish(true)
        }
        let page = try snapshot()
        let boundary = start.addingTimeInterval(86_400)
        #expect(try page.rows(key: key, days: 1, now: boundary).count == 1)
        #expect(try page.rows(key: key, days: 1, now: boundary.addingTimeInterval(1)).isEmpty)
        let later = start.addingTimeInterval(31 * 86_400)
        _ = try open(now: { later }) // The writer prunes history but keeps the checkpoint.
        #expect(try snapshot().rows(key: key, days: 365, now: later).isEmpty)
    }

    @Test func savedTasksAuthenticateDestinationKeyAndHistory() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let journal = try open()
            _ = try journal.begin("fixture", spoken: false)
            try journal.finish(true)
        }
        let otherKey = SymmetricKey(data: Data(repeating: 0x24, count: 32))
        let page = try snapshot()
        #expect(try page.rows(key: key, days: 30, now: .now).count == 1)
        let other = try snapshot(for: UUID())
        #expect(throws: CryptoKitError.self) { try other.rows(key: key, days: 30, now: .now) }
        #expect(throws: CryptoKitError.self) { try page.rows(key: otherKey, days: 30, now: .now) }
        try editFixture("UPDATE pages SET revision=revision+1 WHERE kind=2")
        #expect(throws: CryptoKitError.self) { try snapshot().rows(key: key, days: 30, now: .now) }
        try editFixture("DELETE FROM pages WHERE kind=2")
        #expect(try snapshot().rows(key: key, days: 30, now: .now).isEmpty)
    }

    private func editFixture(_ sql: String) throws {
        var db: OpaquePointer?
        let path = directory.appending(path: "journal.sqlite").path
        try #require(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test func missingHistoryIsNotAnExpiredPage() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let journal = try open()
            _ = try journal.begin("saved", spoken: false)
            try journal.finish(false)
        }
        try editFixture("DELETE FROM pages WHERE kind=2")
        let journal = try open()
        #expect(throws: JournalError.self) { try journal.resume(1) }
        #expect(try journal.context().isEmpty)
    }

    @Test func corruptCiphertextFailsClosed() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let journal = try open()
            _ = try journal.begin("interrupted", spoken: false)
        }
        try editFixture("UPDATE pages SET sealed=zeroblob(length(sealed)) WHERE kind=1")
        #expect(throws: JournalError.self) { _ = try open() }
    }
}
#endif
