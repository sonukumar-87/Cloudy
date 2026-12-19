import Foundation
import Security
import LocalAuthentication

/// Deletion only, for people who saved a voice in an earlier build.
actor VoiceReferenceStore {
    static let shared=VoiceReferenceStore()
    enum Issue:Error {case inaccessible}
    private func item(_ profile:UUID)->[String:Any] {
        let context=LAContext()
        context.interactionNotAllowed=true
        return [kSecClass as String:kSecClassGenericPassword,
                kSecAttrService as String:"local.desktopassistant.app.voice-focus.v1",
                kSecAttrAccount as String:profile.uuidString,
                kSecAttrSynchronizable as String:false,
                kSecUseAuthenticationContext as String:context]
    }
    func forget(_ profile:UUID)throws {
        let status=SecItemDelete(item(profile) as CFDictionary)
        guard status==errSecSuccess || status==errSecItemNotFound else {throw Issue.inaccessible}
    }
}
