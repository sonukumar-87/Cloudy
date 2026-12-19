#if SWIFT_PACKAGE
import Darwin
import Foundation
import os
import Testing
@testable import DesktopAssistant

@MainActor struct SpeechInstallationTests {
    // Locks and empty file placeholders stay under a unique project directory.
    // No helper, recognizer, model or microphone is used.
    private final class Workspace: Sendable {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/speech-install-\(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private struct Fixture: Sendable {
        private let workspace = Workspace()
        var home: URL { workspace.root.appendingPathComponent("Fixture Home") }
        var project: URL { workspace.root.appendingPathComponent("Project with spaces") }
        let bundle = URL(fileURLWithPath: "/Applications/Owner's $Preview & Friends.app")
        var uv: String { home.appendingPathComponent(".local/bin/uv").path }
        let python = "/opt/homebrew/bin/python3.12"
        var managed: String { home.appendingPathComponent(".local/share/uv/python/test/bin/python3.12").path }
        let present = OSAllocatedUnfairLock(initialState: false)
        let calls = OSAllocatedUnfairLock(initialState: [SpeechSetup.Command]())
        var history: [SpeechSetup.Command] { calls.withLock { $0 } }
        let verified = SpeechSetup.Output(success: true, text: "Verified Parakeet TDT v3 int8 and offline runtime.\n")

        func setup(packaged: Bool = true, useFiles: Bool = false) -> SpeechSetup {
            var setup = SpeechSetup()
            setup.home = home
            setup.project = project
            setup.locations = InstallLocations(bundle: packaged ? bundle : project.appendingPathComponent("Build/Cloudy.app"),
                                               home: home, standalone: packaged)
            setup.resource = { _ in true }
            if !useFiles { setup.isInstalled = { present.withLock { $0 } } }
            setup.executable = { $0.path == uv || $0.path == python }
            setup.run = { command in
                calls.withLock { $0.append(command) }
                switch command.arguments.last {
                case "--version":
                    return .init(success: true, text: command.executable.path == uv ? "uv 0.10.0\n" : "Python 3.12.8\n")
                case "--download":
                    present.withLock { $0 = true }
                    return verified
                case "--check": return verified
                case "3.12": return .init(success: true, text: managed + "\n")
                default: Issue.record("Unexpected tool arguments"); throw CancellationError()
                }
            }
            return setup
        }

        func work(packaged: Bool) -> URL {
            packaged ? home.appendingPathComponent("Library/Application Support/Cloudy/SpeechSetup")
                     : project.appendingPathComponent(".build/VoiceModelQA")
        }

        func publishFiles(in directory: URL) throws {
            for name in ["start", "runtime/bin/python", "recognize.py", "parakeet/config.json",
                         "parakeet/vocab.txt", "parakeet/encoder-model.int8.onnx",
                         "parakeet/decoder_joint-model.int8.onnx"] {
                let file = directory.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file, options: .withoutOverwriting)
                if name == "start" || name == "runtime/bin/python" {
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
                }
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func recognizerWaitsForTheInstallersOfflineCheck(packaged: Bool, succeeds: Bool) async throws {
        let f = Fixture()
        var setup = f.setup(packaged: packaged, useFiles: true)
        let directory = setup.locations.speechFolder
        let inner = f.work(packaged: packaged).appendingPathComponent("setup.lock")
        let probe = setup.isInstalled
        let fake = setup.run
        setup.run = { command in
            let result = try await fake(command)
            if command.arguments.last == "--download" {
                try Data().write(to: inner, options: .withoutOverwriting)
                try f.publishFiles(in: directory)
                // The downloader has cleared pending and released setup.lock.
                // Only the outer lock can distinguish this from a ready model.
                try #require(probe())
                #expect(!LocalSpeechEngine.ready(in: directory))
            }
            if command.arguments.last == "--check" {
                try #require(probe())
                let available = LocalSpeechEngine.ready(in: directory)
                #expect(!available)
                #expect(LocalSpeechEngine.resolved("automatic", locale: Locale(identifier: "en_US"),
                                                  installed: available) == .apple)
                await MainActor.run {
                    let pool = SpeechStandby(directory: directory)
                    pool.prewarm()
                    pool.discard()
                    _ = pool.open()
                    #expect(pool.launches == 0)
                }
                if !succeeds { return .init(success: false, text: "Could not initialize local speech") }
            }
            return result
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(f.history.compactMap { $0.arguments.last } == ["--version", "--version", "--download", "--check"])
        #expect(installer.installed == succeeds)
        #expect(LocalSpeechEngine.ready(in: directory) == succeeds)
        #expect(LocalSpeechEngine.setupPending(in: directory) != succeeds)
    }

    @Test(arguments: ["cloudy-install.lock", "setup.lock"])
    func legacyFilesStayReadOnlyAndWorkerStartupHoldsSharedLock(_ name: String) throws {
        let f = Fixture()
        let setup = f.setup(useFiles: true)
        let directory = setup.locations.speechFolder
        let work = f.work(packaged: true)
        try f.publishFiles(in: directory)
        #expect(LocalSpeechEngine.ready(in: directory))
        #expect(!FileManager.default.fileExists(atPath: work.path))
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let fd = open(work.appendingPathComponent(name).path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(!LocalSpeechEngine.ready(in: directory))
        #expect(!SpeechInstallation(setup: setup).installed)
        try #require(flock(fd, LOCK_UN) == 0)
        // Exercise the same synchronous critical section as the PAR3 handshake.
        let locks = SpeechSetupLocks(directory: directory)
        try locks.withReader(checking: setup.isInstalled) {
            #expect(LocalSpeechEngine.ready(in: directory))
            #expect(flock(fd, LOCK_EX | LOCK_NB) == -1)
        }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        try #require(flock(fd, LOCK_UN) == 0)
        // A cancelled handshake must also release the reader for a later repair.
        do {
            try locks.withReader(checking: setup.isInstalled) { throw CancellationError() }
        } catch is CancellationError {}
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(f.history.isEmpty)
    }

    @Test(arguments: [true, false])
    func installUsesTheMatchingTrustedHelperAndVerifiesOffline(packaged: Bool) async throws {
        let f = Fixture()
        let setup = f.setup(packaged: packaged)
        let installer = SpeechInstallation(setup: setup)
        installer.refresh()
        #expect(installer.available && !installer.installed && !installer.isBusy && f.history.isEmpty)
        installer.install()
        installer.install()
        installer.refresh()
        #expect(installer.isBusy)
        await installer.waitUntilFinished()
        #expect(installer.installed && !installer.isBusy)
        let expected = packaged ? f.bundle.path + "/Contents/Resources/setup-local-speech" :
            f.project.path + "/tools/setup-local-speech"
        let commands = f.history
        try #require(commands.count == 4)
        #expect(commands[0].executable.path == f.uv && commands[0].arguments == ["--version"])
        #expect(commands[1].arguments == ["-ISB","--version"])
        #expect(commands[2].arguments == ["-ISB", expected, "--install-lock-fd", "3", "--download"])
        #expect(commands.compactMap(\.installLockFD).count == 1)
        #expect((commands[2].installLockFD ?? -1) > SpeechSetup.Command.childLockFD)
        #expect(commands[3].arguments == ["-ISB", expected, "--check"])
        #expect(commands.dropFirst().allSatisfy { $0.executable.path == f.python && $0.timeout > .zero })
        #expect(commands[2].environment["HOME"] == f.home.path)
        #expect(commands[2].environment["UV_PYTHON_DOWNLOADS"] == "never")
        #expect(commands[2].environment["PATH"] == f.home.path + "/.local/bin:/usr/bin:/bin")
        #expect(commands[2].environment["PYTHONPATH"] == nil)
        installer.install()
        #expect(installer.installed && !installer.isBusy && f.history.count == 4)
    }

    @Test func refreshRecognizesExistingAndRemovedInstallationsWithoutRunningAnything() {
        let f = Fixture()
        f.present.withLock { $0 = true }
        var setup = f.setup()
        setup.executable = { _ in Issue.record("Unexpected prerequisite probe"); return false }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        #expect(installer.installed && !installer.isBusy && installer.message?.contains("already") == true)
        f.present.withLock { $0 = false }
        installer.refresh()
        #expect(!installer.installed && installer.message == nil && f.history.isEmpty)
    }

    @Test func missingResourcesAndMovedSourceBuildNeverFallBackToAnotherScript() {
        let f = Fixture()
        var packaged = f.setup()
        packaged.resource = { $0.lastPathComponent != "requirements.txt" }
        var moved = f.setup(packaged: false)
        moved.locations = InstallLocations(bundle: f.bundle, home: f.home, standalone: false)
        for setup in [packaged, moved] {
            let installer = SpeechInstallation(setup: setup)
            installer.install()
            #expect(!installer.available && !installer.isBusy)
            #expect(installer.message == SpeechSetup.Failure.resources.rawValue)
        }
        #expect(f.history.isEmpty)
    }

    @Test func prerequisitesStopBeforeDownloadAndManagedPythonIsFoundOffline() async throws {
        let f = Fixture()
        var setup = f.setup()
        setup.executable = { _ in false }
        let noUV = SpeechInstallation(setup: setup)
        noUV.install()
        await noUV.waitUntilFinished()
        #expect(noUV.message == SpeechSetup.Failure.uv.rawValue && f.history.isEmpty)

        setup.executable = { $0.path == f.uv }
        let noPython = SpeechInstallation(setup: setup)
        noPython.install()
        await noPython.waitUntilFinished()
        #expect(noPython.message == SpeechSetup.Failure.python.rawValue)
        #expect(f.history.map(\.arguments) == [["--version"],["python","find","--offline","3.12"]])

        setup.executable = { $0.path == f.uv || $0.path == f.managed }
        let managed = SpeechInstallation(setup: setup)
        managed.install()
        await managed.waitUntilFinished()
        #expect(managed.installed)
        #expect(f.history.last?.executable.path == f.managed)
        #expect(f.history.last?.arguments.last == "--check")
    }

    @Test func wrongInterpreterAndSilentSuccessAreRejected() async {
        for badVersion in [true,false] {
            let f = Fixture()
            var setup = f.setup()
            setup.run = { command in
                f.calls.withLock { $0.append(command) }
                if command.arguments == ["--version"] { return .init(success: true, text: "uv 0.10.0\n") }
                if command.arguments.contains("--version") {
                    return .init(success: true, text: badVersion ? "Python 3.13.0\n" : "Python 3.12.8\n")
                }
                f.present.withLock { $0 = true }
                return .init(success: true, text: "")
            }
            let installer = SpeechInstallation(setup: setup)
            installer.install()
            await installer.waitUntilFinished()
            installer.refresh()
            #expect(!installer.installed && !installer.isBusy)
            #expect(f.history.count == (badVersion ? 2 : 3))
            #expect(installer.message == (badVersion ? SpeechSetup.Failure.python : .incomplete).rawValue)
        }
    }

    @Test func incompleteSetupCannotSucceedAndCanBeRetried() async {
        let f = Fixture()
        var setup = f.setup()
        let normal = setup.run
        let attempt = OSAllocatedUnfairLock(initialState: 0)
        setup.run = { command in
            let result = try await normal(command)
            if command.arguments.last == "--download" {
                let count = attempt.withLock { $0 += 1; return $0 }
                if count == 1 { f.present.withLock { $0 = false } } // pending marker
            }
            if command.arguments.last == "--check", attempt.withLock({ $0 }) == 2 {
                return .init(success: false, text: "Could not initialize local speech\nPRIVATE")
            }
            return result
        }
        let installer = SpeechInstallation(setup: setup)
        for _ in 1...2 {
            installer.install()
            await installer.waitUntilFinished()
            installer.refresh()
            #expect(installer.message == SpeechSetup.Failure.incomplete.rawValue)
            #expect(!installer.installed && !installer.isBusy)
        }
        installer.install()
        await installer.waitUntilFinished()
        #expect(installer.installed && !installer.isBusy)
    }

    @Test func failuresAreActionableAndNeverEchoToolDiagnostics() async {
        for (diagnostic, expected) in [
            ("PermissionError", SpeechSetup.Failure.permission),
            ("No space left on device", .space),
            ("Local speech setup is already running.", .busy),
            ("The local speech runtime needs a working Python 3.12.", .runtime),
            ("Incorrect SHA-256", .incomplete),
            ("CalledProcessError", .failed)
        ] {
            let f = Fixture()
            var setup = f.setup()
            let normal = setup.run
            setup.run = { command in
                guard command.arguments.last == "--download" else { return try await normal(command) }
                return .init(success: false, text: "PRIVATE /some/path \(diagnostic)")
            }
            let installer = SpeechInstallation(setup: setup)
            installer.install()
            await installer.waitUntilFinished()
            #expect(!installer.installed && !installer.isBusy && installer.message == expected.rawValue)
        }
    }

    @Test func timeoutReleasesTheSlotAndDoesNotLaunchVerification() async {
        let f = Fixture()
        var setup = f.setup()
        let normal = setup.run
        setup.run = { command in
            if command.arguments.last == "--download" {
                #expect(command.timeout == .seconds(1800))
                throw SpeechSetup.Failure.timeout
            }
            return try await normal(command)
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        await installer.waitUntilFinished()
        #expect(installer.message == SpeechSetup.Failure.timeout.rawValue)
        #expect(!installer.isBusy && !installer.installed)
        #expect(!f.history.contains { $0.arguments.last == "--check" })
    }

    @Test func cancellationDiscardsLateSuccessAndKeepsTheSlotUntilCleanup() async throws {
        let f = Fixture()
        var setup = f.setup()
        let normal = setup.run
        setup.run = { command in
            let output = try await normal(command)
            if command.arguments.last == "--download" { try? await Task.sleep(for: .seconds(5)) }
            return output
        }
        let installer = SpeechInstallation(setup: setup)
        installer.install()
        defer { installer.cancel() }
        for _ in 0..<200 where f.history.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(f.history.last?.arguments.last == "--download")
        installer.cancel()
        installer.install()
        #expect(installer.isBusy)
        await installer.waitUntilFinished()
        installer.refresh()
        #expect(!installer.isBusy && !installer.installed && f.history.count == 3)
        #expect(installer.message?.contains("cancelled") == true)
    }
}
#endif
