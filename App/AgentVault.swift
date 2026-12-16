import AssistantCore
import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// Bind the password to the exact URL bytes, including path, port and case.
/// Keep provider URLs out of Keychain account labels.
struct AgentCredentialID: Hashable, Sendable {
    fileprivate let account: String

    init(owner: UUID, profile: UUID, baseURL: String) {
        let digest = SHA256.hash(data: Data(baseURL.utf8)).map { String(format: "%02x", $0) }.joined()
        account = "\(owner.uuidString).\(profile.uuidString).\(digest)"
    }
}

protocol AgentCredentialStore: Sendable {
    func load(_ id: AgentCredentialID) async throws -> String
    func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) async throws
    func remove(_ id: AgentCredentialID) async throws
}

actor AgentVault: AgentCredentialStore {
    private func item(_ id: AgentCredentialID) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.desktopassistant.app.agent-profiles.v1",
            kSecAttrAccount as String: id.account,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context
        ]
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw CredentialIssue.missing
        case errSecInteractionNotAllowed, errSecUserCanceled, errSecAuthFailed: throw CredentialIssue.locked
        default: throw CredentialIssue.unavailable
        }
    }

    func load(_ id: AgentCredentialID) throws -> String {
        var query = item(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        guard let bytes = result as? Data, let key = String(data: bytes, encoding: .utf8) else {
            throw CredentialIssue.unavailable
        }
        try CredentialVault.validate(key)
        return key
    }

    func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
        try CredentialVault.validate(value)
        let bytes = Data(value.utf8)
        // Change the account and value together so a failed endpoint edit
        // leaves the prior credential intact.
        let changes: [String: Any] = [kSecAttrAccount as String: id.account, kSecValueData as String: bytes]
        let status = SecItemUpdate(item(previous ?? id) as CFDictionary, changes as CFDictionary)
        guard status == errSecItemNotFound else { return try check(status) }

        var insert = item(id)
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        insert[kSecValueData as String] = bytes
        try check(SecItemAdd(insert as CFDictionary, nil))
    }

    func remove(_ id: AgentCredentialID) throws {
        let status = SecItemDelete(item(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}
