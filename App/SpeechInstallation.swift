import AppKit
import Darwin
import Observation
import os

@MainActor @Observable final class SpeechInstallation {
    static let shared = SpeechInstallation()

    private(set) var available = false
    private(set) var isBusy = false
    private(set) var installed = false
    private(set) var message: String?
    private let setup: SpeechSetup
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var needsVerification = false

    init(setup: SpeechSetup = SpeechSetup()) {
        self.setup = setup
        refresh()
    }

    // Opening settings only reads local metadata. In particular, never run
    // Apple's command-line tools stub or start a recognizer on appearance.
    func refresh() {
        guard !isBusy else { return }
        let present = setup.readyForSetup()
        let wasInstalled = installed
        if !present { needsVerification = false }
        installed = present && !needsVerification
        let hadResources = available
        available = setup.helper != nil
        if installed != wasInstalled || (available && !hadResources) { message = nil }
        if !available && !installed { message = SpeechSetup.Failure.resources.rawValue }
    }

    func install() {
        guard !isBusy else { return }
        refresh()
        if installed {
            message = "Parakeet is already installed."
            return
        }
        guard available else { return }
        isBusy = true
        message = "Setting up Parakeet…"
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
        task = Task {
            defer {
                NotificationCenter.default.removeObserver(observer)
                isBusy = false
                task = nil
            }
            do {
                // The final cancellation check belongs inside the verification
                // lock. Once that commits, a late Cancel cannot undo success.
                try await setup.perform(retrying: needsVerification)
                guard setup.readyForSetup() else { throw SpeechSetup.Failure.incomplete }
                needsVerification = false
                installed = true
                message = "Parakeet is installed and verified."
            } catch {
                // The files may already belong to a later installer by now.
                // Only the locked attempt can request an in-memory fallback.
                let unmarked = error as? SpeechSetup.Unmarked
                let reason = unmarked?.cause ?? error
                if unmarked != nil { needsVerification = true }
                installed = false
                available = setup.helper != nil
                if Task.isCancelled || reason is CancellationError {
                    message = "Setup cancelled. You can retry when ready."
                } else {
                    message = ((reason as? SpeechSetup.Failure) ?? .failed).rawValue
                }
            }
        }
    }

    func cancel() {
        guard let task else { return }
        message = "Cancelling setup…"
        task.cancel()
    }

    func waitUntilFinished() async { await task?.value }
}

nonisolated struct SpeechSetup: Sendable {
    enum Failure: String, Error {
        case resources = "Local speech setup files are missing. Reinstall Cloudy or open the app from the project’s Build folder."
        case uv = "Install uv with Homebrew (brew install uv) or put the uv executable in ~/.local/bin, then retry."
        case python = "Install Python 3.12 with the macOS installer, Homebrew (brew install python@3.12) or uv (uv python install 3.12), then retry."
        case runtime = "The existing speech runtime needs a working Python 3.12. Restore Python 3.12 and retry."
        case busy = "Another Parakeet setup is running. Wait for it to finish, then refresh."
        case permission = "Cloudy couldn’t access the setup files. Check that the speech folder is writable and the tools can run, then retry."
        case space = "There isn’t enough disk space. Free space for Parakeet and its temporary downloads, then retry."
        case incomplete = "Parakeet didn’t pass the offline check. Retry setup to repair the installation."
        case timeout = "Parakeet setup timed out. Check your connection and retry."
        case failed = "Couldn’t finish Parakeet setup. Check your connection and available disk space, then retry."
    }

    struct Command: Sendable {
        static let childLockFD: Int32 = 3
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        let timeout: Duration
        // Borrowed only for the lifetime of the --download command.
        var installLockFD: Int32? = nil
    }
    struct Output: Sendable {
        let success: Bool
        let text: String
    }
    fileprivate struct Unmarked: Error {
        let cause: any Error
    }

    var locations = InstallLocations.current
    #if CLOUDY_STANDALONE
    // Packaged apps use the resource manifest. Never embed the developer's path.
    private let project = Bundle.main.bundleURL
    #else
    var project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    #endif
    var home = FileManager.default.homeDirectoryForCurrentUser
    // The installer already owns both exclusive locks during --check.
    // Only its internal file probe may inspect that provisional publication.
    private var fileProbe: (@Sendable () -> Bool)?
    var isInstalled: @Sendable () -> Bool {
        get {
            if let fileProbe { return fileProbe }
            let directory = locations.speechFolder
            return { LocalSpeechEngine.installed(in: directory) }
        }
        set { fileProbe = newValue }
    }
    var resource: @Sendable (URL) -> Bool = { url in
        url.resolvingSymlinksInPath().path == url.path &&
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true &&
        FileManager.default.isReadableFile(atPath: url.path)
    }
    var executable: @Sendable (URL) -> Bool = { url in
        // Homebrew and uv use links. Reject shell shims and Apple's developer
        // tools launcher even if a link has the expected basename.
        let file = url.resolvingSymlinksInPath()
        guard !file.path.hasPrefix("/usr/bin/"), FileManager.default.isExecutableFile(atPath: file.path),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4) else { return false }
        return [Data([0xcf,0xfa,0xed,0xfe]), Data([0xca,0xfe,0xba,0xbe]), Data([0xca,0xfe,0xba,0xbf])].contains(header)
    }
    var run: @Sendable (Command) async throws -> Output = { try await SpeechSetupProcess.run($0) }

    var helper: URL? {
        let tools: URL
        if let manifest = locations.manifest {
            tools = manifest.deletingLastPathComponent().deletingLastPathComponent()
        } else {
            // The source helper always writes to its own project's Build.
            guard locations.root.standardizedFileURL.path == project.appendingPathComponent("Build").standardizedFileURL.path
            else { return nil }
            tools = project.appendingPathComponent("tools")
        }
        let script = tools.appendingPathComponent("setup-local-speech")
        guard resource(script), ["start","recognize.py","requirements.txt","NOTICE.md"].allSatisfy({
            resource(tools.appendingPathComponent("local-speech").appendingPathComponent($0))
        }) else { return nil }
        return script
    }

    private var locks: SpeechSetupLocks {
        SpeechSetupLocks(directory: locations.speechFolder)
    }

    fileprivate func readyForSetup() -> Bool {
        locks.ready(checking: isInstalled)
    }
}

/// Readers and writers acquire cloudy-install.lock before setup.lock.
/// A source checkout uses Build/LocalSpeech, a packaged app Cloudy/LocalSpeech.
nonisolated struct SpeechSetupLocks: Sendable {
    private typealias Failure = SpeechSetup.Failure
    private static let installationLockName = "cloudy-install.lock"
    private static let writerLockName = "setup.lock"
    private let work: URL

    init(directory: URL) {
        let root = directory.deletingLastPathComponent()
        work = root.lastPathComponent == "Build"
            ? root.deletingLastPathComponent().appendingPathComponent(".build/VoiceModelQA")
            : root.appendingPathComponent("SpeechSetup")
    }

    func ready(checking present: () -> Bool) -> Bool {
        (try? withReader(checking: present) { true }) ?? false
    }

    // A first install creates its lock before publishing files. Look for
    // files first, then recheck under the locks if present. Legacy installs
    // without a setup directory stay readable without any filesystem writes.
    func withReader<T>(checking present: () -> Bool, _ use: () throws -> T) throws -> T {
        guard present() else { throw Failure.incomplete }
        let owner = try lock(Self.installationLockName, shared: true)
        defer { if let owner { close(owner) } }
        let writer = try lock(Self.writerLockName, shared: true)
        defer { if let writer { close(writer) } }
        if owner != nil || writer != nil {
            guard present() else { throw Failure.incomplete }
        }
        return try use()
    }

    fileprivate func writerLock() throws -> Int32? {
        try lock(Self.writerLockName)
    }

    private func lock(_ name: String, create: Bool = false, shared: Bool = false) throws -> Int32? {
        let flags = (shared ? O_RDONLY : O_RDWR) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (create ? O_CREAT : 0)
        let fd = open(work.appendingPathComponent(name).path, flags, 0o600)
        guard fd >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw errno == ENOSPC ? Failure.space : Failure.permission
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw Failure.permission
        }
        guard flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
            close(fd)
            throw Failure.busy
        }
        return fd
    }

    // Both CLI and GUI acquire this lock before setup.lock. Keep our copy
    // through child exit, verification and any pending-marker restoration.
    fileprivate func installationLock() throws -> Int32 {
        let fm = FileManager.default
        if !fm.fileExists(atPath: work.path) {
            guard work.resolvingSymlinksInPath().path == work.path else { throw Failure.permission }
            do { try fm.createDirectory(at: work, withIntermediateDirectories: true) }
            catch { throw Failure.permission }
        }
        guard work.resolvingSymlinksInPath().path == work.path else { throw Failure.permission }
        guard let fd = try lock(Self.installationLockName, create: true) else { throw Failure.permission }
        // Never use a stdio descriptor or the dup2 destination as the source.
        guard fd <= SpeechSetup.Command.childLockFD else { return fd }
        defer { close(fd) }
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, SpeechSetup.Command.childLockFD + 1)
        guard copy >= 0 else { throw Failure.failed }
        return copy
    }
}

extension SpeechSetup {
    // Reuse the helper's opt-out. The worker and Automatic already honor
    // it, and only a successful --download can remove it on a later retry.
    private func restorePendingMarker() throws {
        let marker = locations.speechFolder.appendingPathComponent(".setup-pending")
        let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { return }
            throw errno == ENOSPC ? Failure.space : Failure.permission
        }
        close(fd)
    }

    @concurrent func perform(retrying: Bool = false) async throws {
        try Task.checkCancellation()
        guard let helper else { throw Failure.resources }
        let bins = ["/opt/homebrew/bin", "/usr/local/bin", home.appendingPathComponent(".local/bin").path,
                    home.appendingPathComponent(".cargo/bin").path]
        func find(_ name: String, in directories: [String]) -> URL? {
            directories.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }.first(where: executable)
        }
        guard let uv = find("uv", in: bins) else { throw Failure.uv }
        let environment = ["HOME":home.path, "PATH":uv.deletingLastPathComponent().path + ":/usr/bin:/bin",
                           "UV_PYTHON_DOWNLOADS":"never", "UV_NO_CONFIG":"1", "UV_NO_PROGRESS":"1",
                           "CURL_HOME":"/var/empty", "LC_ALL":"C"]
        func invoke(_ tool: URL, _ arguments: [String], _ limit: Duration) async throws -> Output {
            try Task.checkCancellation()
            let result = try await run(Command(executable: tool, arguments: arguments,
                                               environment: environment, timeout: limit))
            try Task.checkCancellation()
            return result
        }

        let uvVersion = try await invoke(uv, ["--version"], .seconds(10))
        guard uvVersion.success, uvVersion.text.hasPrefix("uv ") else { throw Failure.uv }
        let python: URL
        if let candidate = find("python3.12", in: bins + [
            "/Library/Frameworks/Python.framework/Versions/3.12/bin",
            "/opt/homebrew/opt/python@3.12/bin", "/usr/local/opt/python@3.12/bin"
        ]) {
            python = candidate
        } else {
            let found = try await invoke(uv, ["python","find","--offline","3.12"], .seconds(12))
            let path = found.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard found.success, path.hasPrefix("/"), !path.contains(where: \.isNewline),
                  executable(URL(fileURLWithPath: path)) else { throw Failure.python }
            python = URL(fileURLWithPath: path)
        }
        let version = try await invoke(python, ["-ISB","--version"], .seconds(10))
        guard version.success, version.text.hasPrefix("Python 3.12.")
        else { throw Failure.python }

        guard self.helper == helper else { throw Failure.resources }
        try Task.checkCancellation()
        let attempt = try locks.installationLock()
        defer { close(attempt) }
        // Another installer may have finished while the prerequisites ran.
        // Never turn an existing healthy installation into a pending one.
        let existing: Bool
        do {
            let before = try locks.writerLock()
            defer { if let before { close(before) } }
            existing = isInstalled()
            if existing && !retrying { throw Failure.busy }
        }
        try Task.checkCancellation()
        // A killed child can already have published and removed the marker.
        // Reap it before taking the writer lock, even if it threw or returned
        // a successful result to a task that was cancelled in the meantime.
        let download: Result<Output, any Error>
        do {
            let args = ["-ISB", helper.path, "--install-lock-fd", String(Command.childLockFD), "--download"]
            download = .success(try await run(Command(executable: python, arguments: args,
                                                      environment: environment, timeout: .seconds(1800),
                                                      installLockFD: attempt)))
        } catch {
            download = .failure(error)
        }
        let writer = try locks.writerLock()
        defer { if let writer { close(writer) } }
        let verified = "Verified Parakeet TDT v3 int8 and offline runtime.\n"
        do {
            let output = try download.get()
            guard output.success else { throw Self.failure(output.text, checking: false) }
            try Task.checkCancellation()
            guard output.text.hasSuffix(verified), isInstalled() else { throw Failure.incomplete }
            guard self.helper == helper else { throw Failure.resources }
            let check = try await invoke(python, ["-ISB",helper.path,"--check"], .seconds(120))
            guard check.success else { throw Self.failure(check.text, checking: true) }
            guard check.text.hasSuffix(verified), isInstalled() else { throw Failure.incomplete }
            try Task.checkCancellation()
        } catch {
            guard (error as? Failure) != .busy, isInstalled() else { throw error }
            guard writer != nil, !existing else { throw Unmarked(cause: error) }
            do { try restorePendingMarker() }
            catch { throw Unmarked(cause: error) }
            throw error
        }
    }

    // Only fixed, actionable messages reach the UI. Never forward tool output.
    static func failure(_ text: String, checking: Bool) -> Failure {
        if text.contains("already running") { return .busy }
        if text.contains("Install uv before") { return .uv }
        if text.contains("working Python 3.12") { return .runtime }
        if text.contains("Install Python 3.12") { return .python }
        if text.contains("No space left") || text.contains("Disk quota exceeded") { return .space }
        if text.contains("PermissionError") || text.contains("Permission denied") ||
            text.contains("Read-only file system") || text.contains("Operation not permitted") { return .permission }
        if checking || text.contains("Could not initialize") || text.contains("Incorrect SHA-256") { return .incomplete }
        return .failed
    }
}

// Give setup and its curl, uv and recognizer children a private process
// group at spawn. Terminating just Python could leave a writer running.
private nonisolated final class SpeechSetupProcess: Sendable {
    private let group = OSAllocatedUnfairLock(initialState: pid_t(0))

    static func run(_ command: SpeechSetup.Command) async throws -> SpeechSetup.Output {
        let child = SpeechSetupProcess()
        return try await withTaskCancellationHandler {
            try await child.execute(command)
        } onCancel: {
            child.stop()
        }
    }

    private func stop() {
        group.withLock { pid in
            if pid > 0 { _ = kill(-pid, SIGKILL) }
        }
    }

    private static func launch(_ command: SpeechSetup.Command, output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw SpeechSetup.Failure.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw SpeechSetup.Failure.failed }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_addchdir(&actions, "/") == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO) == 0
        else { throw SpeechSetup.Failure.failed }
        // Duplicate after routing the pipes in case one occupies child fd 3.
        // CLOEXEC_DEFAULT keeps this descriptor out of all other commands.
        if let fd = command.installLockFD {
            guard posix_spawn_file_actions_adddup2(&actions, fd, SpeechSetup.Command.childLockFD) == 0
            else { throw SpeechSetup.Failure.failed }
        }

        let path = command.executable.path
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + command.arguments).map { strdup($0) }
        var env: [UnsafeMutablePointer<CChar>?] = command.environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for ptr in argv { free(ptr) }
            for ptr in env { free(ptr) }
        }
        guard !argv.contains(nil), !env.contains(nil) else { throw SpeechSetup.Failure.failed }
        argv.append(nil)
        env.append(nil)
        var child: pid_t = 0
        let code = posix_spawn(&child, path, &actions, &attributes, &argv, &env)
        guard code == 0 else {
            if code == EACCES || code == EPERM { throw SpeechSetup.Failure.permission }
            throw SpeechSetup.Failure.failed
        }
        return child
    }

    private func execute(_ command: SpeechSetup.Command) async throws -> SpeechSetup.Output {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading, writer = pipe.fileHandleForWriting
        defer { try? reader.close(); try? writer.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw SpeechSetup.Failure.failed }
        let until = ContinuousClock.now.advanced(by: command.timeout)
        let output = writer.fileDescriptor
        let pid = try group.withLock { live in
            try Task.checkCancellation()
            live = try Self.launch(command, output: output)
            return live
        }
        try? writer.close()
        defer {
            // Reap on the worker before publishing an idle state. Serialize
            // waitpid with cancellation so a reused PID can never be signalled.
            let reap = group.withLock { live in
                guard live == pid else { return false }
                _ = kill(-pid, SIGKILL)
                live = 0
                return true
            }
            if reap {
                while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
            }
        }

        var tail = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        func drain() {
            // Bound both retained bytes and time spent on a chatty downloader.
            for _ in 0..<16 {
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                guard count > 0 else { return }
                tail.append(contentsOf: buffer.prefix(count))
                if tail.count > 8192 { tail.removeFirst(tail.count - 8192) }
            }
        }
        while true {
            guard ContinuousClock.now < until else { throw SpeechSetup.Failure.timeout }
            // Cancellation may wake the poll after the child has already
            // exited with "already running". Preserve that ownership result.
            // Both callers still reject a cancelled successful exit.
            drain()
            let exit: Int32? = try group.withLock { live in
                var status: Int32 = 0
                let finished = waitpid(pid, &status, WNOHANG)
                if finished == 0 || (finished == -1 && errno == EINTR) { return nil }
                live = 0
                guard finished == pid else { throw SpeechSetup.Failure.failed }
                return status
            }
            if let exit {
                drain()
                return .init(success: exit == 0, text: String(decoding: tail, as: UTF8.self))
            }
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(80))
        }
    }
}
