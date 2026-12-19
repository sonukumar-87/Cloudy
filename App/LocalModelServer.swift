import AssistantCore
import Foundation
import Observation

/// The installer checks each component independently and returns one exit status.
enum LocalModelInstallation: Equatable {
    enum Download: Equatable {
        case both, qwen, stockfish

        static func missing(qwen: Bool, stockfish: Bool) -> Self? {
            switch (qwen, stockfish) {
            case (false, false): .both
            case (false, true): .qwen
            case (true, false): .stockfish
            case (true, true): nil
            }
        }

        /// A first install can omit chess. Never widen a stale, smaller request.
        var choices: [Self] { self == .both ? [.qwen, .both] : [self] }

        var arguments: [String] {
            switch self {
            case .both: ["--download", "--with-stockfish"]
            case .qwen: ["--download"]
            case .stockfish: ["--download", "--stockfish-only"]
            }
        }
    }

    case idle, downloading(Download), failedToStart
    case missing(Download), unverified(Download), installedStockfish

    var active: Download? {
        if case let .downloading(download) = self { return download }
        return nil
    }

    var installingQwen: Bool { active == .both || active == .qwen }
    var qwenUnverified: Bool { self == .unverified(.qwen) || self == .unverified(.both) }

    func next(qwen: Bool, stockfish: Bool) -> Download? {
        guard active == nil else { return nil }
        if qwenUnverified { return .qwen }
        if let missing = Download.missing(qwen: qwen, stockfish: stockfish) { return missing }
        // Files can exist even when the installer failed to verify them.
        if case let .unverified(download) = self { return download }
        return nil
    }

    /// Only a download that supplied Qwen should start its server.
    mutating func finish(exitStatus: Int32?, qwen: Bool, stockfish: Bool) -> Bool {
        guard let download = active else { return false }
        guard let exitStatus else {
            self = .failedToStart
            return false
        }
        // A failed Qwen-only repair is independent of an optional missing engine.
        if download == .qwen, qwen, exitStatus != 0 {
            self = .unverified(.qwen)
            return false
        }
        // The user explicitly skipped Stockfish. Its absence isn't a
        // failed download and shouldn't offer a retry or block Qwen.
        if download == .qwen, qwen, exitStatus == 0 {
            self = .idle
            return true
        }
        if let missing = Download.missing(qwen: qwen, stockfish: stockfish) {
            self = .missing(missing)
            // A combined install publishes Qwen before it attempts Stockfish.
            return missing == .stockfish && download == .both
        }
        guard exitStatus == 0 else {
            self = .unverified(download)
            return false
        }
        self = .installedStockfish
        return download != .stockfish
    }
}

/// Only the app's own pinned installation is managed. Manually added
/// Ollama, LM Studio and llama.cpp providers stay under the user's control.
@MainActor @Observable final class LocalModelServer {
    static let shared=LocalModelServer()
    static let variant=LocalModelServer(profile:.community)
    private let profile:AgentProfile
    private var launcher:URL {directory.appendingPathComponent(profile == .community ? "start-community":"start")}
    private var weights: [String] {
        profile == .community
            ? ["Community/Qwen3.5-0.8B-Uncensored-Final.Q8_0.gguf","Community/Qwen3.5-0.8B-Uncensored-Final.mmproj-Q8_0.gguf"]
            : ["Qwen3.5-0.8B-Q8_0.gguf","mmproj-Qwen3.5-0.8B-Q8_0.gguf"]
    }
    private var serverBinary: URL { directory.appendingPathComponent("llama-b13368/llama-server") }
    private static func executable(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path) &&
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
    var installed: Bool {
        locations.managesLocalModels && profile.managedQwen &&
            Self.executable(launcher) && Self.executable(serverBinary) &&
            weights.allSatisfy { FileManager.default.isReadableFile(atPath: directory.appendingPathComponent($0).path) }
    }
    enum Issue:LocalizedError {
        case missing, failed
        var errorDescription:String? {
            switch self {
            case .missing:"Download Qwen under Fully local, or choose a local model in Settings → Agents → Models."
            case .failed:"Qwen couldn’t start. Check the local installation and its local port, then retry in Agents → Models."
            }
        }
    }

    private let locations:InstallLocations
    private let launch: (Process) throws -> Void
    private var directory:URL { locations.qwen }
    @ObservationIgnored private var nativeInstall:Task<Void,Never>?
    @ObservationIgnored private var child:Process?
    @ObservationIgnored private var installer:Process?
    @ObservationIgnored private var loading:Task<Void,Error>?
    private var serverStatus = "On demand"
    private var launchFailed = false
    var status: String {
        if installation.installingQwen { return "Downloading and checking local models…" }
        return serverStatus
    }
    private(set) var available=false
    private(set) var starting=false
    private(set) var installation = LocalModelInstallation.idle
    var installing: Bool { installation.active != nil }
    var canStart: Bool { !installing && !installation.qwenUnverified && !available && !starting && installed }
    private var canInstall:Bool {
        guard locations.managesLocalModels else {return false}
        if let url=locations.manifest {return FileManager.default.isReadableFile(atPath:url.path)}
        return FileManager.default.isExecutableFile(atPath:setup.path)
    }
    private var setup:URL {
        directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/setup-local-models")
    }
    private var stockfishInstalled: Bool {
        let engine = directory.deletingLastPathComponent()
            .appendingPathComponent("Stockfish-19/stockfish-macos-universal")
        return Self.executable(engine)
    }
    // A damaged library can prevent launch even when all four files exist.
    // Leave full verification to the installer, never the startup path.
    var offersQwenRepair: Bool {
        guard profile == .onDevice, !installing, !available, !starting, canInstall else { return false }
        if launchFailed || installation.qwenUnverified { return true }
        guard !installed else { return false }
        let files = [launcher, serverBinary] + weights.map { directory.appendingPathComponent($0) }
        return files.contains { FileManager.default.fileExists(atPath: $0.path) }
    }
    var download: LocalModelInstallation.Download? {
        guard profile == .onDevice, canInstall else { return nil }
        if offersQwenRepair { return .qwen }
        let next = installation.next(qwen: installed, stockfish: stockfishInstalled)
        if next != .stockfish && (available || starting) { return nil }
        return next
    }

    /// Invoked only by the explicit download button in Settings or Welcome.
    func install(_ requested: LocalModelInstallation.Download, session: ComposerSession) {
        // A stale Stockfish button must never turn into a full model download.
        guard let hub = session.hub, hub.owner == hub.store.profile,
              session.mayChangeDestination, hub.running == 0, download?.choices.contains(requested) == true else { return }
        // The user may start work or switch providers while the download runs.
        let mayWarm: @MainActor () -> Bool = { [weak session, weak hub] in
            guard let session, let hub, session.hub === hub, hub.owner == hub.store.profile else { return false }
            return session.mayChangeDestination && hub.running == 0 && hub.profiles.selected == .onDevice
        }
        if let manifest = locations.manifest {
            let destination = locations.modelFolder
            installation = .downloading(requested)
            nativeInstall = Task { [weak self] in
                let status: Int32
                do {
                    try await PackagedModelInstaller.install(manifest: manifest, directory: destination,
                                                            qwen: requested != .stockfish,
                                                            stockfish: requested != .qwen)
                    status = 0
                } catch {
                    status = 1
                }
                guard !Task.isCancelled, let self else { return }
                self.nativeInstall = nil
                self.finishInstallation(exitStatus: status, mayWarm: mayWarm())
            }
            return
        }
        let task=Process()
        task.executableURL=setup
        task.currentDirectoryURL=directory.deletingLastPathComponent().deletingLastPathComponent()
        task.arguments = requested.arguments
        task.environment=["PATH":"/usr/bin:/bin","HOME":FileManager.default.homeDirectoryForCurrentUser.path]
        task.standardInput=FileHandle.nullDevice
        task.standardOutput=FileHandle.nullDevice
        task.standardError=FileHandle.nullDevice
        task.terminationHandler={ [weak self] completed in
            Task { @MainActor in
                guard let self,self.installer===completed else {return}
                self.installer=nil
                self.finishInstallation(exitStatus: completed.terminationStatus, mayWarm: mayWarm())
            }
        }
        installation = .downloading(requested)
        do {
            try task.run()
            installer=task
        } catch {
            finishInstallation(exitStatus: nil, mayWarm: false)
        }
    }

    private func finishInstallation(exitStatus: Int32?, mayWarm: Bool) {
        let hasQwen = installed
        let hasStockfish = stockfishInstalled
        let warm = installation.finish(exitStatus: exitStatus, qwen: hasQwen, stockfish: hasStockfish)
        if warm {
            launchFailed = false
            serverStatus = "On demand"
            if mayWarm { prewarm() }
        }
    }

    convenience init(bundle:URL=Bundle.main.bundleURL,profile:AgentProfile = .onDevice) {
        self.init(locations: InstallLocations(bundle: bundle), profile: profile)
    }

    init(locations: InstallLocations, profile: AgentProfile = .onDevice,
         launch: @escaping (Process) throws -> Void = { try $0.run() }) {
        self.profile = profile
        self.locations = locations
        self.launch = launch
    }

    func prewarm() {
        if installation.installingQwen || installation.qwenUnverified || child?.isRunning == true || loading != nil { return }
        let path=launcher
        let profile=self.profile
        guard installed else {serverStatus="Setup needed";available=false;return}
        let server=Process()
        server.executableURL=path
        server.currentDirectoryURL=directory
        server.environment=["PATH":"/usr/bin:/bin","HOME":directory.path]
        server.standardInput=FileHandle.nullDevice
        server.standardOutput=FileHandle.nullDevice
        server.standardError=FileHandle.nullDevice
        server.terminationHandler={ [weak self] process in
            Task { @MainActor in
                guard let self,self.child===process else {return}
                self.failLaunch("Stopped")
            }
        }
        do {try launch(server)} catch {failLaunch("Couldn’t launch");return}
        child=server
        starting=true
        serverStatus="Loading on this Mac…"
        loading=Task { [weak self] in
            let service=try CompatibleEndpoint(baseURL:profile.baseURL)
            let ready = try await Self.waitForModel(profile.model, isCurrent: {
                self?.child === server && server.isRunning
            }) {
                try await service.models(key: nil)
            }
            if ready, let self, self.child === server, server.isRunning {
                self.serverStatus="Ready on this Mac"
                self.launchFailed=false
                self.available=true
                self.starting=false
                self.loading=nil
                return
            }
            if let self,self.child===server {self.failLaunch("Couldn’t start")}
            throw Issue.failed
        }
    }

    /// Probe immediately, then ease back to the usual interval while weights load.
    static func waitForModel(
        _ model: String, isCurrent: @MainActor () -> Bool,
        now: @MainActor () -> ContinuousClock.Instant = { .now },
        wait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        models: @MainActor () async throws -> [String]
    ) async throws -> Bool {
        let deadline = now().advanced(by: .seconds(45))
        var delay = Duration.milliseconds(20)
        while now() < deadline, isCurrent() {
            try Task.checkCancellation()
            let catalog = try? await models()
            try Task.checkCancellation()
            let remaining = now().duration(to: deadline)
            guard remaining > .zero, isCurrent() else { return false }
            if catalog?.contains(model) == true { return true }
            try await wait(min(delay, remaining))
            delay = min(delay * 2, .milliseconds(160))
        }
        return false
    }

    func ready() async throws {
        try Task.checkCancellation()
        if available,child?.isRunning == true {return}
        prewarm()
        if let loading {
            do {try await loading.value} catch {try Task.checkCancellation();throw Issue.failed}
        }
        try Task.checkCancellation()
        guard available,child?.isRunning == true else {throw status=="Setup needed" ? Issue.missing:Issue.failed}
    }

    func stop() {
        nativeInstall?.cancel()
        nativeInstall=nil
        if let installer,installer.isRunning {installer.terminate()}
        installer=nil
        installation = .idle
        launchFailed = false
        stopServer()
    }

    private func failLaunch(_ status: String) {
        stopServer()
        launchFailed = true
        serverStatus = status
    }

    private func stopServer() {
        let process=child
        child=nil
        loading?.cancel()
        loading=nil
        if let process,process.isRunning {process.terminate()}
        starting=false
        available=false
        serverStatus="On demand"
    }
}
