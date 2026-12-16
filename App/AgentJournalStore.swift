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
        case .locked: "The local task key is unavailable."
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
    private let lease: Int32
    private let profile: UUID
    private let key: SymmetricKey
    private let now: () -> Date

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
        close(lease)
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
        try statement("PRAGMA journal_mode=WAL") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW, let mode = sqlite3_column_text(stmt, 0),
                  String(cString: mode) == "wal" else { throw JournalError.unavailable }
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

    private func aad(_ page: Page, _ task: Int, _ revision: Int64, _ touched: Int64) -> Data {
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
                let clear = try AES.GCM.open(box, using: key, authenticating: aad(page, id, revision, touched))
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
        let box = try AES.GCM.seal(clear, using: key, authenticating: aad(page, id, revision, touched))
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
