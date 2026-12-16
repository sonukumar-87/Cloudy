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

    func next(qwen: Bool, stockfish: Bool) -> Download? {
        guard active == nil else { return nil }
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
        if let missing = Download.missing(qwen: qwen, stockfish: stockfish) {
            self = .missing(missing)
            // A combined install publishes Qwen before it attempts Stockfish.
            return missing == .stockfish && (download == .both || (download == .qwen && exitStatus == 0))
        }
        guard exitStatus == 0 else {
            self = .unverified(download)
            return false
        }
        self = download == .qwen ? .idle : .installedStockfish
        return download != .stockfish
    }
}

/// Only the development install next to this app is managed. Manually added
/// Ollama, LM Studio and llama.cpp providers stay under the user's control.
@MainActor @Observable final class LocalModelServer {
    static let shared=LocalModelServer()
    static let variant=LocalModelServer(profile:.community)
    private let profile:AgentProfile
    private var launcher:URL {directory.appendingPathComponent(profile == .community ? "start-community":"start")}
    var installed:Bool {
        let required=profile == .community
            ? ["Community/Qwen3.5-0.8B-Uncensored-Final.Q8_0.gguf","Community/Qwen3.5-0.8B-Uncensored-Final.mmproj-Q8_0.gguf"]
            : ["Qwen3.5-0.8B-Q8_0.gguf","mmproj-Qwen3.5-0.8B-Q8_0.gguf"]
        return directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent=="Build"
            && FileManager.default.isExecutableFile(atPath:launcher.path)
            && required.allSatisfy{FileManager.default.isReadableFile(atPath:directory.appendingPathComponent($0).path)}
    }
    enum Issue:LocalizedError {
        case missing, failed
        var errorDescription:String? {
            switch self {
            case .missing:"Install Qwen with tools/setup-local-models --download, or choose another local model in Settings → Agents → Models."
            case .failed:"Qwen couldn’t start. Check the local installation and its local port, then retry in Agents → Models."
            }
        }
    }

    private let directory:URL
    @ObservationIgnored private var child:Process?
    @ObservationIgnored private var installer:Process?
    @ObservationIgnored private var loading:Task<Void,Error>?
    private var serverStatus = "On demand"
    var status: String {
        if installation.installingQwen { return "Downloading and checking local models…" }
        return serverStatus
    }
    private(set) var available=false
    private(set) var starting=false
    private(set) var installation = LocalModelInstallation.idle
    var installing: Bool { installation.active != nil }
    private var setup:URL {
        directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/setup-local-models")
    }
    private var stockfishInstalled: Bool {
        let engine = directory.deletingLastPathComponent()
            .appendingPathComponent("Stockfish-19/stockfish-macos-universal")
        return FileManager.default.isExecutableFile(atPath: engine.path)
    }
    var download: LocalModelInstallation.Download? {
        guard profile == .onDevice,
              directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Build",
              FileManager.default.isExecutableFile(atPath: setup.path) else { return nil }
        return installation.next(qwen: installed, stockfish: stockfishInstalled)
    }

    /// Invoked only by the explicit download button in the project build.
    func install(_ requested: LocalModelInstallation.Download) {
        // A stale Stockfish button must never turn into a full model download.
        guard download == requested else { return }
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
                self.finishInstallation(exitStatus: completed.terminationStatus)
            }
        }
        installation = .downloading(requested)
        do {
            try task.run()
            installer=task
        } catch {
            finishInstallation(exitStatus: nil)
        }
    }

    private func finishInstallation(exitStatus: Int32?) {
        let hasQwen = installed
        let hasStockfish = stockfishInstalled
        let warm = installation.finish(exitStatus: exitStatus, qwen: hasQwen, stockfish: hasStockfish)
        if warm { prewarm() }
    }

    init(bundle:URL=Bundle.main.bundleURL,profile:AgentProfile = .onDevice) {
        self.profile=profile
        directory=bundle.deletingLastPathComponent().appendingPathComponent("LocalModels/Qwen",isDirectory:true)
    }

    func prewarm() {
        if installation.installingQwen || child?.isRunning == true || loading != nil { return }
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
                self.stopServer()
                self.serverStatus="Stopped"
            }
        }
        do {try server.run()} catch {serverStatus="Couldn’t launch";return}
        child=server
        starting=true
        serverStatus="Loading on this Mac…"
        loading=Task { [weak self] in
            let service=try CompatibleEndpoint(baseURL:profile.baseURL)
            let deadline=ContinuousClock.now.advanced(by:.seconds(45))
            while .now < deadline, server.isRunning {
                try await Task.sleep(for:.milliseconds(160))
                if let models=try? await service.models(key:nil),models.contains(profile.model),
                   let self,self.child===server,server.isRunning {
                    self.serverStatus="Ready on this Mac"
                    self.available=true
                    self.starting=false
                    self.loading=nil
                    return
                }
            }
            if let self,self.child===server {self.stopServer();self.serverStatus="Couldn’t start"}
            throw Issue.failed
        }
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
        if let installer,installer.isRunning {installer.terminate()}
        installer=nil
        installation = .idle
        stopServer()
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
