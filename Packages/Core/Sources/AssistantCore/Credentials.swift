import Foundation
import LocalAuthentication
import Security

public enum KeyState: Sendable, Equatable {
    case empty, present, locked, unavailable
}

public enum CredentialIssue: Error, Sendable, LocalizedError, Equatable {
    case invalidFormat, locked, unavailable, missing
    public var errorDescription: String? {
        switch self {
        case .invalidFormat: "Enter the key by itself, without spaces or an authorization header."
        case .locked: "Keychain is locked or access was cancelled. Unlock it on this Mac and retry."
        case .unavailable: "Couldn’t access the local Keychain. Your settings are unchanged."
        case .missing: "Add an API key to check access."
        }
    }
}

public actor CredentialVault {
    private let service: String
    private let account: String

    public init(profile: UUID) {
        service = "local.desktopassistant.app.api"
        account = profile.uuidString
    }

    #if DEBUG
    public init(isolatedTest: UUID) {
        service = "local.desktopassistant.app.restart-test"
        account = isolatedTest.uuidString
    }
    #endif

    private var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    private func checked(_ result: OSStatus) throws {
        switch result {
        case errSecSuccess: return
        case errSecItemNotFound: throw CredentialIssue.missing
        case errSecInteractionNotAllowed, errSecUserCanceled, errSecAuthFailed:
            throw CredentialIssue.locked
        default: throw CredentialIssue.unavailable
        }
    }

    public func state() -> KeyState {
        var query = item
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        do {
            try checked(SecItemCopyMatching(query as CFDictionary, nil))
            return .present
        } catch CredentialIssue.missing { return .empty }
        catch CredentialIssue.locked { return .locked }
        catch { return .unavailable }
    }

    public static func validate(_ value: String) throws {
        guard (1...4096).contains(value.utf8.count),
              value.utf8.allSatisfy({ (33...126).contains($0) }),
              !value.lowercased().hasPrefix("authorization:"),
              !value.lowercased().hasPrefix("bearer:")
        else { throw CredentialIssue.invalidFormat }
    }

    public func save(_ value: String) throws {
        try Self.validate(value)
        var insert = item
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        insert[kSecValueData as String] = Data(value.utf8)
        let status = SecItemAdd(insert as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update = [kSecValueData as String: Data(value.utf8)]
            try checked(SecItemUpdate(item as CFDictionary, update as CFDictionary))
        } else {
            try checked(status)
        }
    }

    func load() throws -> String {
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        try checked(SecItemCopyMatching(query as CFDictionary, &result))
        guard let bytes = result as? Data, let key = String(data: bytes, encoding: .utf8)
        else { throw CredentialIssue.unavailable }
        try Self.validate(key)
        return key
    }

    public func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        if status != errSecItemNotFound { try checked(status) }
    }

    public func test(candidate: String?, model: String) async throws -> ModelAccess {
        let value = try candidate ?? load()
        return try await ModelProbe.check(value, model: model)
    }

    #if DEBUG
    public func restartProbe(id: UUID, write: Bool) throws -> Bool {
        guard service == "local.desktopassistant.app.restart-test", id.uuidString == account else {
            throw CredentialIssue.unavailable
        }
        if write {
            try save("sk-" + UUID().uuidString + id.uuidString)
            return state() == .present
        }
        let value = try load()
        let intact = value.hasPrefix("sk-") && value.hasSuffix(id.uuidString) && value.utf8.count == 75
        try remove()
        return intact && state() == .empty
    }
    #endif
}

public enum LogRedactor {
    public static func clean(_ text: String) -> String {
        var clean = text
        for pattern in [#"(?i)\b(?:authorization|api[ _-]?key)\s*["']?\s*[:=]\s*[^\r\n]*"#,
                        #"(?i)bearer\s+[^\s,;]+"#, #"(?i)sk-[^\s"'<>]*"#] {
            clean = clean.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        }
        return clean
    }
}
