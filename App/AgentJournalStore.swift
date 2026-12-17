import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security
import SQLite3

enum JournalError: Error, LocalizedError {
    case unavailable, locked, integrity, conflict, inactive, invalid, limit, unsupported

    var errorDescription: String? {
        switch self {
        case .unavailable: "Could not save or open local task storage."
        case .locked: "Unlock your login Keychain or turn off Save task history in Settings → General → Advanced model settings. Then retry."
        case .integrity: "Could not verify the saved task."
        case .conflict: "The task is open elsewhere or its revision changed."
        case .inactive: "No authorized task is active."
        case .invalid: "Check the current task, note path and arguments."
        case .limit: "The request or note exceeds its limit."
        case .unsupported: "This operation is unavailable in the current task."
        }
    }
}

/// One writer for the lifetime of a profile session. SQLite sees only numeric
/// metadata and authenticated ciphertext. Note paths are inside the checkpoint.
final class AgentJournalStore {
    enum Page: Int { case head, task, history }

    private let db: OpaquePointer
    private let lease: Int32?
    private let profile: UUID
    private let key: SymmetricKey
    private let now: () -> Date

    /// One foreground run. Neither a path nor a Keychain account is opened.
    init(temporaryProfile profile: UUID, now: @escaping () -> Date) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            sqlite3_close(handle)
            throw JournalError.unavailable
        }
        db = handle
        lease = nil
        key = SymmetricKey(size: .bits256)
        self.profile = profile
        self.now = now
    }

    init(directory: URL, profile: UUID, fixtureKey: SymmetricKey?, now: @escaping () -> Date) throws {
        self.now = now
        let url = directory.appendingPathComponent("journal.sqlite")
        let fd = open(directory.appendingPathComponent("writer.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw JournalError.unavailable }
        var handle: OpaquePointer?
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw JournalError.conflict }
            let fresh = !FileManager.default.fileExists(atPath: url.path)
            key = try fixtureKey ?? Self.contentKey(profile, create: fresh)
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | (fresh ? SQLITE_OPEN_CREATE : 0)
            guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
                throw JournalError.unavailable
            }
            db = handle
            lease = fd
            self.profile = profile
        } catch {
            sqlite3_close(handle)
            close(fd)
            throw error
        }
    }

    deinit {
        sqlite3_close(db)
        if let lease { close(lease) }
    }

    private static func contentKey(_ profile: UUID, create: Bool) throws -> SymmetricKey {
        let context = LAContext()
        context.interactionNotAllowed = true
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.desktopassistant.app.journal.v1",
            kSecAttrAccount as String: profile.uuidString,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context
        ]
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let bytes = result as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard create, status == errSecItemNotFound else { throw JournalError.locked }
        let key = SymmetricKey(size: .bits256)
        var insert = item
        insert[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw JournalError.locked }
        return key
    }

    private func run(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw JournalError.unavailable }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &pointer, nil) == SQLITE_OK, let pointer else {
            throw JournalError.unavailable
        }
        defer { sqlite3_finalize(pointer) }
        return try body(pointer)
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let value = try work()
            try run("COMMIT")
            return value
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func configure(initialize: () throws -> Void) throws {
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 8 * 1024 * 1024)
        try run("PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY")
        let version = try statement("PRAGMA user_version") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw JournalError.integrity }
            return sqlite3_column_int(stmt, 0)
        }
        guard version == 0 || version == 1 else { throw JournalError.unsupported }
        if version == 0 {
            try statement("SELECT 1 FROM sqlite_schema LIMIT 1") { stmt in
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw JournalError.unsupported }
            }
        }
        let inMemory = lease == nil
        try statement(inMemory ? "PRAGMA journal_mode=MEMORY" : "PRAGMA journal_mode=WAL") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW, let mode = sqlite3_column_text(stmt, 0),
                  String(cString: mode) == (inMemory ? "memory" : "wal") else { throw JournalError.unavailable }
        }
        try run("PRAGMA synchronous=FULL")
        if version == 0 {
            try transaction {
                try run("""
                    CREATE TABLE pages(kind INTEGER NOT NULL, task INTEGER NOT NULL,
                        revision INTEGER NOT NULL CHECK(revision > 0), touched INTEGER NOT NULL,
                        sealed BLOB NOT NULL, PRIMARY KEY(kind, task)) WITHOUT ROWID;
                    CREATE INDEX expiry ON pages(kind,touched);
                    PRAGMA user_version=1
                    """)
                try initialize()
            }
        }
    }

    func hasHistory(_ id: Int) throws -> Bool {
        try statement("SELECT 1 FROM pages WHERE kind=\(Page.history.rawValue) AND task=\(id)") { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: true
            case SQLITE_DONE: false
            default: throw JournalError.unavailable
            }
        }
    }

    func expireHistory(before: Int64, except active: Int?) throws {
        try run("DELETE FROM pages WHERE kind=\(Page.history.rawValue) AND touched<\(before) AND task<>\(active ?? 0)")
    }

    private static func aad(_ profile: UUID, _ page: Page, _ task: Int, _ revision: Int64, _ touched: Int64) -> Data {
        Data("journal/1/\(profile.uuidString)/\(page.rawValue)/\(task)/\(revision)/\(touched)".utf8)
    }

    func load<T: Decodable>(_ type: T.Type, _ page: Page, _ id: Int) throws -> (T, Int64) {
        try statement("SELECT revision,touched,sealed FROM pages WHERE kind=\(page.rawValue) AND task=\(id)") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW, let blob = sqlite3_column_blob(stmt, 2) else {
                throw JournalError.integrity
            }
            let revision = sqlite3_column_int64(stmt, 0)
            let touched = sqlite3_column_int64(stmt, 1)
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 2)))
            do {
                let box = try AES.GCM.SealedBox(combined: data)
                let clear = try AES.GCM.open(box, using: key, authenticating: Self.aad(profile, page, id, revision, touched))
                return (try JSONDecoder().decode(type, from: clear), revision)
            } catch { throw JournalError.integrity }
        }
    }

    func save<T: Encodable>(_ value: T, _ page: Page, _ id: Int, replacing old: Int64 = 0) throws {
        guard old >= 0, old < Int64.max else { throw JournalError.conflict }
        let touched = Int64(now().timeIntervalSince1970)
        let revision = old + 1
        let clear = try JSONEncoder().encode(value)
        guard clear.count <= 4 * 1024 * 1024 else { throw JournalError.limit }
        let box = try AES.GCM.seal(clear, using: key, authenticating: Self.aad(profile, page, id, revision, touched))
        guard let bytes = box.combined else { throw JournalError.unavailable }
        // Only typed integers enter SQL. Bind the ciphertext for the lifetime of step.
        let sql = old == 0
            ? "INSERT INTO pages VALUES(\(page.rawValue),\(id),1,\(touched),?)"
            : "UPDATE pages SET revision=\(revision), touched=\(touched), sealed=? WHERE kind=\(page.rawValue) AND task=\(id) AND revision=\(old)"
        try statement(sql) { stmt in
            try bytes.withUnsafeBytes { buffer in
                defer { sqlite3_clear_bindings(stmt) }
                guard sqlite3_bind_blob(stmt, 1, buffer.baseAddress, Int32(buffer.count), nil) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_DONE else { throw JournalError.unavailable }
                guard sqlite3_changes(db) == 1 else { throw JournalError.conflict }
            }
        }
    }
}

extension AgentJournalStore {
    struct SavedTask: Equatable, Sendable {
        let closed: Date
        let finished: Bool
    }

    /// A brief synchronous copy on the writer's actor. Never retain the lease
    /// across a suspension, key lookup, decryption or user interaction.
    @MainActor static func savedSnapshot(directory: URL, profile: UUID) throws -> SavedSnapshot? {
        let url = directory.appendingPathComponent("journal.sqlite")
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw JournalError.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw JournalError.unavailable }
        let lock = open(directory.appendingPathComponent("writer.lock").path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard lock >= 0 else { throw JournalError.unavailable }
        defer { close(lock) }
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw JournalError.unavailable }
        guard flock(lock, LOCK_SH | LOCK_NB) == 0 else { throw JournalError.conflict }
        // Immutable reads require a checkpointed database. macOS can leave
        // an empty WAL and its shared-memory index after a clean close.
        if lstat(url.path + "-wal", &info) == 0 {
            guard info.st_size == 0, info.st_mode & S_IFMT == S_IFREG else { throw JournalError.conflict }
        } else if errno != ENOENT { throw JournalError.unavailable }
        guard lstat(url.path + "-journal", &info) != 0, errno == ENOENT else { throw JournalError.conflict }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI
        guard sqlite3_open_v2(url.absoluteString + "?mode=ro&immutable=1", &handle, flags, nil) == SQLITE_OK,
              let db = handle, sqlite3_db_readonly(db, "main") == 1 else { throw JournalError.unavailable }
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 8 * 1024 * 1024)
        guard sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY", nil, nil, nil) == SQLITE_OK
            else { throw JournalError.unavailable }
        var version: OpaquePointer?
        defer { sqlite3_finalize(version) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &version, nil) == SQLITE_OK,
              sqlite3_step(version) == SQLITE_ROW, sqlite3_column_int(version, 0) == 1 else { throw JournalError.unsupported }

        // Bound both the encrypted copy and the number of candidate tasks.
        var budget = 8 * 1024 * 1024
        func pages(_ kind: Page) throws -> [Int: SavedSnapshot.Box] {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            // Resuming keeps the original task ID. Use the expiry index to take
            // the most recently updated pages before applying eligibility checks.
            let sql = """
                SELECT task,revision,touched,sealed FROM pages WHERE kind=\(kind.rawValue)
                ORDER BY touched DESC, task DESC LIMIT 20
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw JournalError.unavailable }
            var result: [Int: SavedSnapshot.Box] = [:]
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return result }
                guard code == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 3) else { throw JournalError.integrity }
                let count = Int(sqlite3_column_bytes(statement, 3))
                budget -= count
                guard budget >= 0 else { throw JournalError.limit }
                let id = Int(sqlite3_column_int64(statement, 0))
                let revision = sqlite3_column_int64(statement, 1), touched = sqlite3_column_int64(statement, 2)
                result[id] = .init(data: Data(bytes: bytes, count: count), touched: touched,
                                   aad: aad(profile, kind, id, revision, touched))
            }
        }
        guard let head = try pages(.head)[0] else { throw JournalError.integrity }
        return try SavedSnapshot(head: head, tasks: pages(.task), history: pages(.history))
    }

    struct SavedSnapshot: Sendable {
        fileprivate struct Box: Sendable {
            let data: Data
            let touched: Int64
            let aad: Data
            func open(_ key: SymmetricKey) throws -> Data {
                try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: aad)
            }
        }
        fileprivate let head: Box
        fileprivate let tasks: [Int: Box]
        fileprivate let history: [Int: Box]

        // Decode only eligibility and display fields. A title or note can
        // contain user or model text even when the original request was hidden.
        private struct Head: Decodable { let next: Int, active: Int?, historyCutoff: Int64 }
        private struct TaskInfo: Decodable {
            enum State: String, Decodable { case active, paused, done }
            let spoken: Bool, state: State, closedAt: Int64?
        }

        func rows(key: SymmetricKey, days: Int, now: Date) throws -> [SavedTask] {
            guard (1...3650).contains(days) else { throw JournalError.invalid }
            let decoder = JSONDecoder()
            let header = try decoder.decode(Head.self, from: head.open(key))
            let end = Int64(now.timeIntervalSince1970)
            let cutoff = max(header.historyCutoff, end - Int64(days * 86400))
            var result: [SavedTask] = []
            for id in tasks.keys.sorted(by: >) {
                guard let box = tasks[id], id > 0, id < header.next, id != header.active, let receipt = history[id],
                      receipt.touched >= cutoff, receipt.touched <= end else { continue }
                let info = try decoder.decode(TaskInfo.self, from: box.open(key))
                guard !info.spoken, info.state != .active, let closed = info.closedAt,
                      closed >= cutoff, closed <= end else { continue }
                _ = try receipt.open(key) // Authenticate the retained page without decoding any actions.
                result.append(SavedTask(closed: Date(timeIntervalSince1970: Double(closed)), finished: info.state == .done))
            }
            return result.sorted { $0.closed > $1.closed }
        }
    }

    @MainActor static func savedTasks(profile: UUID, days: Int) async throws -> [SavedTask] {
        let directory = URL.applicationSupportDirectory.appending(path: "Cloudy/Profiles").appending(path: profile.uuidString)
        guard let snapshot = try savedSnapshot(directory: directory, profile: profile) else { return [] }
        return try await Task.detached(priority: .utility) {
            let key = try contentKey(profile, create: false)
            return try snapshot.rows(key: key, days: days, now: .now)
        }.value
    }
}
