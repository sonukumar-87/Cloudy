import AssistantCore
import Foundation
import Observation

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
    private(set) var status="On demand"
    private(set) var available=false
    private(set) var starting=false
    private(set) var installing=false
    private var setup:URL {
        directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/setup-local-models")
    }
    var canInstall:Bool {
        profile == .onDevice && !installed && !installing &&
            directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent=="Build" &&
            FileManager.default.isExecutableFile(atPath:setup.path)
    }

    /// Invoked only by the explicit download button in the project build.
    func install() {
        guard canInstall else {return}
        let task=Process()
        task.executableURL=setup
        task.currentDirectoryURL=directory.deletingLastPathComponent().deletingLastPathComponent()
        task.arguments=["--download","--with-stockfish"]
        task.environment=["PATH":"/usr/bin:/bin","HOME":FileManager.default.homeDirectoryForCurrentUser.path]
        task.standardInput=FileHandle.nullDevice
        task.standardOutput=FileHandle.nullDevice
        task.standardError=FileHandle.nullDevice
        task.terminationHandler={ [weak self] completed in
            Task { @MainActor in
                guard let self,self.installer===completed else {return}
                self.installer=nil
                self.installing=false
                if self.installed {self.prewarm()}
                else {self.status="Download failed. Check your connection and free space."}
            }
        }
        do {
            try task.run()
            installer=task
            installing=true
            status="Downloading and checking local models…"
        } catch {status="Couldn’t start the local installer."}
    }

    init(bundle:URL=Bundle.main.bundleURL,profile:AgentProfile = .onDevice) {
        self.profile=profile
        directory=bundle.deletingLastPathComponent().appendingPathComponent("LocalModels/Qwen",isDirectory:true)
    }

    func prewarm() {
        if installing || child?.isRunning == true || loading != nil {return}
        let path=launcher
        let profile=self.profile
        guard installed else {status="Setup needed";available=false;return}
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
                self.stop()
                self.status="Stopped"
            }
        }
        do {try server.run()} catch {status="Couldn’t launch";return}
        child=server
        starting=true
        status="Loading on this Mac…"
        loading=Task { [weak self] in
            let service=try CompatibleEndpoint(baseURL:profile.baseURL)
            let deadline=ContinuousClock.now.advanced(by:.seconds(45))
            while .now < deadline, server.isRunning {
                try await Task.sleep(for:.milliseconds(160))
                if let models=try? await service.models(key:nil),models.contains(profile.model),
                   let self,self.child===server,server.isRunning {
                    self.status="Ready on this Mac"
                    self.available=true
                    self.starting=false
                    self.loading=nil
                    return
                }
            }
            if let self,self.child===server {self.stop();self.status="Couldn’t start"}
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
        installing=false
        let process=child
        child=nil
        loading?.cancel()
        loading=nil
        if let process,process.isRunning {process.terminate()}
        starting=false
        available=false
        status="On demand"
    }
}
