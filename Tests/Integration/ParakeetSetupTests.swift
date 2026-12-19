#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct ParakeetSetupTests {
    @Test func automaticSkipsPendingSetupAndAcceptsUnmarkedLegacyInstalls() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/FridayRun/ModelFix/speech-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        for name in ["start", "runtime/bin/python", "recognize.py", "parakeet/config.json",
                     "parakeet/vocab.txt", "parakeet/encoder-model.int8.onnx",
                     "parakeet/decoder_joint-model.int8.onnx"] {
            let file = root.appending(path: name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            if name == "start" || name == "runtime/bin/python" {
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            }
        }
        func automatic() -> LocalSpeechEngine {
            LocalSpeechEngine.resolved("automatic", locale: Locale(identifier: "en_US"),
                                       installed: LocalSpeechEngine.installed(in: root))
        }
        #expect(automatic() == .parakeet)
        let pending = root.appending(path: ".setup-pending")
        try Data().write(to: pending)
        #expect(automatic() == .apple)
        try fm.removeItem(at: pending)
        #expect(automatic() == .parakeet)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appending(path: "runtime/bin/python").path)
        #expect(automatic() == .apple)
    }

    @Test func setupCommandQuotesTheActualBundleAsOneShellArgument() {
        let bundle = URL(filePath: "/Example Home/Applications/Owner's $Preview & Friends.app", directoryHint: .isDirectory)
        let expected = #"python3 -IB '/Example Home/Applications/Owner'\''s $Preview & Friends.app/Contents/Resources/setup-local-speech' --download"#
        #expect(LocalVoiceSelection.setupCommand(bundle: bundle) == expected)
    }
}
#endif
