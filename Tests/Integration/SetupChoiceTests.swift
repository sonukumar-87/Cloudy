#if SWIFT_PACKAGE
import AssistantCore
import Darwin
import Foundation
import Testing
import os
@testable import DesktopAssistant

@MainActor struct SetupChoiceTests {
    private struct NoKeys: AgentCredentialStore {
        func load(_ id: AgentCredentialID) throws -> String { throw CredentialIssue.unavailable }
        func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
            throw CredentialIssue.unavailable
        }
        func remove(_ id: AgentCredentialID) throws { throw CredentialIssue.unavailable }
    }

    @Test func menuDistinguishesLocalPlannerFromLocalOnlyAcrossRestarts() throws {
        let defaults = PlannerMemoryDefaults()
        let directory = try #require(URL(string: "memory://setup-choice"))
        func reopen() -> QuickDestination {
            let store = SettingsStore(defaults: defaults)
            let profiles = AgentProfiles(owner: store.profile, defaults: defaults, credentials: NoKeys(),
                                         includesLocalModel: true)
            let session = ComposerSession()
            session.hub = AgentHub(store: store, directory: directory, profiles: profiles)
            return QuickDestination(store: store, session: session)
        }

        let initial = reopen()
        let models = try #require(initial.hub?.profiles)
        try #require(models.choose(nil, localOnly: false))
        try #require(initial.store.set("speechInput", "GPT Live"))
        try #require(initial.store.set("speechReply", "Realtime API"))
        try #require(initial.store.set("spokenStatus", "1"))
        models.select(AgentProfile.onDevice.id)

        let local = reopen()
        let picker = try #require(local.hub?.profiles)
        try #require(picker.selected == .onDevice && !picker.localOnly)
        #expect(local.speechName.contains("GPT Live"))
        #expect(local.disclosure.contains("Audio to OpenAI"))
        #expect(local.disclosure.contains("Reply text to OpenAI"))
        try #require(picker.setLocalOnly(true))

        let locked = reopen()
        #expect(locked.disclosure.contains("Local only") && !locked.disclosure.contains("OpenAI"))
        let restored = try #require(locked.hub?.profiles)
        try #require(restored.choose(.codex, localOnly: false))
        let codex = reopen()
        #expect(codex.disclosure.contains("Codex"))
        #expect(!codex.disclosure.contains("Audio to OpenAI") && !codex.disclosure.contains("Reply text to OpenAI"))
        #expect(codex.store.enabled("spokenStatus"))
    }

    @Test func liveInputKeepsItsDecoderOnMicReplacementWithParakeetSelected() {
        // No packets or speech onset. Both attachments complete synchronously.
        let input = VoiceSession()
        defer { input.stop() }
        var title = ""
        var ready = [String]()
        input.onRecognition = { title = $0 }
        input.onReady = { ready.append(title) }
        let host = VoiceCaption.Hosted(profile: UUID(), allowed: { false })
        let caption = VoiceCaption(hosted: host, engine: .parakeet)
        input.start(sample: VoiceSample(rate: 16_000), prepared: caption, permitted: { false })
        input.suspendInput()
        title = ""
        input.replaceInput(VoiceSample(rate: 16_000))
        #expect(ready == ["GPT Live", "GPT Live"])
    }

    // A private tree per invocation, including the helper's persistent lock.
    // Only the injected runner simulates publishing files and clearing pending.
    private func verificationFixture(in root: URL, packaged: Bool,
                                     failFirstCheck: Bool = true) throws -> (SpeechSetup, URL) {
        var setup = SpeechSetup()
        setup.home = root
        setup.project = root
        setup.locations = InstallLocations(bundle: root.appendingPathComponent("Build/Cloudy.app"),
                                           home: root, standalone: packaged)
        let speech = setup.locations.speechFolder
        let pending = speech.appendingPathComponent(".setup-pending")
        let work = packaged ? setup.locations.root.appendingPathComponent("SpeechSetup")
                            : root.appendingPathComponent(".build/VoiceModelQA")
        let lock = work.appendingPathComponent("setup.lock")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data().write(to: lock, options: .withoutOverwriting)
        // Inert files exercise the same readiness check used at app startup.
        // Nothing in this tree is ever launched.
        for name in ["start", "runtime/bin/python", "recognize.py", "parakeet/config.json",
                     "parakeet/vocab.txt", "parakeet/encoder-model.int8.onnx",
                     "parakeet/decoder_joint-model.int8.onnx"] {
            let file = speech.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data().write(to: file, options: .withoutOverwriting)
            if name == "start" || name == "runtime/bin/python" {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            }
        }
        try Data().write(to: pending, options: .withoutOverwriting)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        setup.resource = { _ in true }
        setup.executable = { _ in true }
        setup.isInstalled = { LocalSpeechEngine.installed(in: speech) }
        setup.run = { command in
            switch command.arguments.last {
            case "--version":
                let uv = command.executable.lastPathComponent == "uv"
                return .init(success: true, text: uv ? "uv 0.10.0\n" : "Python 3.12.8\n")
            case "--download":
                try FileManager.default.removeItem(at: pending)
                return .init(success: true, text: "Verified Parakeet TDT v3 int8 and offline runtime.\n")
            case "--check":
                if failFirstCheck, checks.withLock({ $0 += 1; return $0 }) == 1 {
                    return .init(success: false, text: "Could not initialize local speech")
                }
                return .init(success: true, text: "Verified Parakeet TDT v3 int8 and offline runtime.\n")
            default: throw CancellationError()
            }
        }
        return (setup, lock)
    }

    private var fixtureRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/speech-check-\(UUID().uuidString)")
    }

    @Test(arguments: [true, false])
    func downloadBorrowsTheOuterLockThroughVerification(packaged: Bool) async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, writer) = try verificationFixture(in: root, packaged: packaged, failFirstCheck: false)
        let outer = writer.deletingLastPathComponent().appendingPathComponent("cloudy-install.lock")
        let rival = open(outer.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        try #require(rival >= 0)
        defer { close(rival) }
        var setup = fixture
        setup.run = { command in
            if command.arguments.last == "--download" {
                let source = try #require(command.installLockFD)
                var borrowed = stat(), expected = stat()
                let sourceStatus = fstat(source, &borrowed)
                let rivalStatus = fstat(rival, &expected)
                try #require(sourceStatus == 0 && rivalStatus == 0)
                #expect(borrowed.st_dev == expected.st_dev && borrowed.st_ino == expected.st_ino)
                // Simulate the child's duplicate and close. A fresh open
                // must still fail when the independent --check begins.
                let child = dup(source)
                try #require(child >= 0)
                defer { close(child) }
                #expect(flock(child, LOCK_EX | LOCK_NB) == 0)
            } else {
                #expect(command.installLockFD == nil)
            }
            if command.arguments.last == "--check" {
                #expect(flock(rival, LOCK_EX | LOCK_NB) == -1)
                let inner = open(writer.path, O_RDWR)
                try #require(inner >= 0)
                defer { close(inner) }
                #expect(flock(inner, LOCK_EX | LOCK_NB) == -1)
            }
            return try await fixture.run(command)
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(installer.installed)
        #expect(flock(rival, LOCK_EX | LOCK_NB) == 0)
    }

    @Test func cliHoldingOnlyTheOuterLockPreventsDownloadAndPreservesPending() async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, writer) = try verificationFixture(in: root, packaged: true, failFirstCheck: false)
        let outer = writer.deletingLastPathComponent().appendingPathComponent("cloudy-install.lock")
        let owner = open(outer.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        try #require(owner >= 0)
        defer { close(owner) }
        try #require(flock(owner, LOCK_EX | LOCK_NB) == 0)
        let marker = fixture.locations.speechFolder.appendingPathComponent(".setup-pending")
        let original = Data("CLI in progress".utf8)
        try original.write(to: marker)
        let installer = SpeechInstallation(setup: fixture)
        installer.install()
        await installer.waitUntilFinished()
        #expect(!installer.installed && installer.message == SpeechSetup.Failure.busy.rawValue)
        #expect(try Data(contentsOf: marker) == original)
        try #require(flock(owner, LOCK_UN) == 0)
        installer.install()
        await installer.waitUntilFinished()
        #expect(installer.installed)
    }

    @Test(arguments: [true, false])
    func failedOfflineCheckDoesNotBecomeReadyOnReopeningSetup(packaged: Bool) async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (setup, _) = try verificationFixture(in: root, packaged: packaged)
        let first = SpeechInstallation(setup: setup)
        first.install()
        await first.waitUntilFinished()
        try #require(!first.installed && first.message == SpeechSetup.Failure.incomplete.rawValue)
        #expect(LocalSpeechEngine.setupPending(in: setup.locations.speechFolder))
        let reopened = SpeechInstallation(setup: setup)
        try #require(!reopened.installed)
        reopened.install()
        await reopened.waitUntilFinished()
        #expect(reopened.installed && SpeechInstallation(setup: setup).installed)
        first.refresh()
        #expect(first.installed)
    }

    @Test func anotherWriterAfterDownloadOwnsTheInstallation() async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, lock) = try verificationFixture(in: root, packaged: true)
        var setup = fixture
        let fd = open(lock.path, O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        let publish = setup.run
        setup.run = { command in
            let result = try await publish(command)
            if command.arguments.last == "--download" {
                try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            }
            return result
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(installer.message == SpeechSetup.Failure.busy.rawValue)
        #expect(!LocalSpeechEngine.setupPending(in: setup.locations.speechFolder))
        try #require(flock(fd, LOCK_UN) == 0)
        installer.refresh()
        #expect(installer.installed)
    }

    @Test func failedProbePreservesAnExistingPendingMarker() async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, _) = try verificationFixture(in: root, packaged: false)
        let marker = fixture.locations.speechFolder.appendingPathComponent(".setup-pending")
        let original = Data("existing".utf8)
        var setup = fixture
        setup.run = { command in
            if command.arguments.last == "--check" {
                try original.write(to: marker, options: .withoutOverwriting)
            }
            return try await fixture.run(command)
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(!installer.installed)
        #expect(try Data(contentsOf: marker) == original)
    }

    enum Interruption: CaseIterable, Sendable {
        case beforePublication, killedDownload, lateDownload, killedCheck, lateCheck
    }

    @Test(arguments: Interruption.allCases, [true, false])
    func cancelledSetupStaysPendingUntilVerifiedRetry(_ stage: Interruption, packaged: Bool) async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, lock) = try verificationFixture(in: root, packaged: packaged, failFirstCheck: false)
        let speech = fixture.locations.speechFolder
        let marker = speech.appendingPathComponent(".setup-pending")
        let original = Data("pending before download".utf8)
        try original.write(to: marker)
        // Exercise a first install too. Only the fake downloader creates the writer lock.
        try FileManager.default.removeItem(at: lock)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        var setup = fixture
        setup.run = { command in
            let downloading = command.arguments.last == "--download"
            let checking = command.arguments.last == "--check"
            if downloading {
                try Data().write(to: lock, options: .withoutOverwriting)
                if stage == .beforePublication {
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw CancellationError()
                }
            }
            if checking { checks.withLock { $0 += 1 } }
            let output = try await fixture.run(command)
            if (downloading && (stage == .killedDownload || stage == .lateDownload)) ||
               (checking && (stage == .killedCheck || stage == .lateCheck)) {
                // Cancellation and delivery of a successful process exit can cross.
                try #require(fixture.isInstalled())
                let visible = await MainActor.run { SpeechInstallation(setup: fixture).installed }
                #expect(!visible)
                withUnsafeCurrentTask { $0?.cancel() }
                if stage == .killedDownload || stage == .killedCheck { throw CancellationError() }
            }
            return output
        }
        let first = SpeechInstallation(setup: setup)
        first.install()
        await first.waitUntilFinished()
        #expect(!first.installed && !first.isBusy && first.message?.contains("cancelled") == true)
        #expect(checks.withLock { $0 } == (stage == .killedCheck || stage == .lateCheck ? 1 : 0))
        try #require(LocalSpeechEngine.setupPending(in: speech))
        if stage == .beforePublication { #expect(try Data(contentsOf: marker) == original) }
        #expect(!LocalSpeechEngine.installed(in: speech))
        let reopened = SpeechInstallation(setup: fixture)
        try #require(!reopened.installed)
        reopened.install()
        await reopened.waitUntilFinished()
        first.refresh()
        #expect(reopened.installed && first.installed && !LocalSpeechEngine.setupPending(in: speech))
    }

    @Test func cancelledDownloadCannotMarkAnotherWritersResult() async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, lock) = try verificationFixture(in: root, packaged: true)
        let fd = open(lock.path, O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        var setup = fixture
        setup.run = { command in
            guard command.arguments.last == "--download" else { return try await fixture.run(command) }
            try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
            _ = try await fixture.run(command)
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(!installer.installed && installer.message?.contains("cancelled") == true)
        #expect(!LocalSpeechEngine.setupPending(in: setup.locations.speechFolder))
        try #require(flock(fd, LOCK_UN) == 0)
        installer.refresh()
        #expect(installer.installed && SpeechInstallation(setup: fixture).installed)
    }

    @Test(arguments: [true, false])
    func installCompletedDuringPrerequisitesIsLeftAlone(cancel: Bool) async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, _) = try verificationFixture(in: root, packaged: false)
        let marker = fixture.locations.speechFolder.appendingPathComponent(".setup-pending")
        var setup = fixture
        setup.run = { command in
            guard command.arguments.last == "--version" else {
                Issue.record("A ready installation must not be replaced or probed.")
                throw CancellationError()
            }
            if command.executable.lastPathComponent == "python3.12" {
                try FileManager.default.removeItem(at: marker)
                if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            }
            return try await fixture.run(command)
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        installer.refresh()
        #expect(installer.installed && SpeechInstallation(setup: fixture).installed)
    }

    @Test func concurrentAppCannotStartASecondDownloadDuringHandoff() async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, _) = try verificationFixture(in: root, packaged: true, failFirstCheck: false)
        let competing = SpeechInstallation(setup: fixture)
        var setup = fixture
        setup.run = { command in
            let result = try await fixture.run(command)
            if command.arguments.last == "--download" {
                // The helper has released setup.lock and cleared the marker.
                // A second Cloudy instance must neither accept nor replace it.
                await competing.install()
                await competing.waitUntilFinished()
                let message = await competing.message
                #expect(message == SpeechSetup.Failure.busy.rawValue)
            }
            return result
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        competing.refresh()
        #expect(installer.installed && competing.installed)
    }

    @Test func cancellationDoesNotHideABusyDownloadResultAfterTheWriterExits() async throws {
        let root = fixtureRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let (fixture, _) = try verificationFixture(in: root, packaged: false)
        var setup = fixture
        setup.run = { command in
            guard command.arguments.last == "--download" else { return try await fixture.run(command) }
            // By the time Swift receives the busy exit, the winner has finished.
            _ = try await fixture.run(command)
            withUnsafeCurrentTask { $0?.cancel() }
            return .init(success: false, text: "Local speech setup is already running.")
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(!installer.installed && installer.message?.contains("cancelled") == true)
        installer.refresh()
        #expect(installer.installed && SpeechInstallation(setup: fixture).installed)
    }
}
#endif
