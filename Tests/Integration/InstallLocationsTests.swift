#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct InstallLocationsTests {
    private let home = URL(filePath: "/example/Test Owner", directoryHint: .isDirectory)

    @Test func movedCopyKeepsModelsUnderUserSupport() {
        let paths = ["/Applications/Cloudy.app", "/Mounted Disk/Cloudy/Cloudy.app",
                     "/example/Test Owner/Applications/Cloudy.app", "/example/Build/Cloudy.app"]
        for path in paths {
            let locations = InstallLocations(bundle: URL(filePath:path), home: home, standalone: true)
            let prefix = home.appendingPathComponent("Library/Application Support/Cloudy").path
            #expect(locations.managesLocalModels)
            #expect(locations.root.path == prefix)
            #expect(locations.speechFolder.path == prefix + "/LocalSpeech")
            #expect(locations.qwen.path == prefix + "/LocalModels/Qwen")
            #expect(locations.chess.path == prefix + "/LocalModels/Stockfish-19/stockfish-macos-universal")
            #expect(locations.manifest?.path == path + "/Contents/Resources/local-models/manifest.json")
        }
    }

    @Test func developerBuildRetainsDownloadedWeights() {
        let locations = InstallLocations(bundle:URL(filePath:"/workspace/Build/Cloudy.app"),
                                         home:home,standalone:false)
        #expect(locations.root.path == "/workspace/Build")
        #expect(locations.managesLocalModels)
        #expect(locations.manifest == nil)
        #expect(locations.speechFolder.path == "/workspace/Build/LocalSpeech")
        #expect(locations.qwen.path == "/workspace/Build/LocalModels/Qwen")
        #expect(locations.chess.path == "/workspace/Build/LocalModels/Stockfish-19/stockfish-macos-universal")
    }

    @Test func developmentBinaryElsewhereDoesNotInstallIntoAnUnrelatedDirectory() {
        let locations = InstallLocations(bundle: URL(filePath:"/unknown/Cloudy.app"),home:home,standalone:false)
        #expect(!locations.managesLocalModels)
        #expect(locations.manifest == nil)
    }

    @MainActor @Test(arguments: [true, false])
    func incompleteRuntimeAndLaunchFailureOfferOnlyBaseRepair(standalone: Bool) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/FridayRun/Audit/model-repair-\(UUID().uuidString)")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let bundle = root.appending(path: standalone ? "Applications/Cloudy.app" : "Build/Cloudy.app")
        let paths = InstallLocations(bundle: bundle, home: root, standalone: standalone)
        func put(_ url: URL, executable: Bool = false) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: executable ? 0o700 : 0o600], ofItemAtPath: url.path)
        }
        try put(paths.manifest ?? root.appending(path: "tools/setup-local-models"), executable: !standalone)
        var attempts = 0
        let server = LocalModelServer(locations: paths) { _ in
            attempts += 1
            throw CocoaError(.fileReadCorruptFile)
        }
        #expect(server.download == .both)
        let start = paths.qwen.appending(path: "start")
        let binary = paths.qwen.appending(path: "llama-b13368/llama-server")
        try put(paths.qwen.appending(path: "Qwen3.5-0.8B-Q8_0.gguf"))
        try put(paths.qwen.appending(path: "mmproj-Qwen3.5-0.8B-Q8_0.gguf"))
        #expect(!server.installed && server.offersQwenRepair)
        try put(start, executable: true)
        server.prewarm()
        #expect(attempts == 0 && !server.installed && server.download == .qwen)
        try put(binary)
        #expect(!server.canStart && server.offersQwenRepair)
        try put(binary, executable: true)
        #expect(server.canStart && server.download == .stockfish)
        try put(paths.chess, executable: true)
        #expect(server.download == nil)
        server.prewarm()
        #expect(attempts == 1 && !server.installing && !server.available)
        #expect(server.installed && server.offersQwenRepair && server.download == .qwen)
        #expect(server.installTitle(for: .qwen).contains("Repair Qwen"))

        let variant = LocalModelServer(locations: paths, profile: .community)
        try put(paths.qwen.appending(path: "start-community"), executable: true)
        for suffix in ["Q8_0.gguf", "mmproj-Q8_0.gguf"] {
            try put(paths.qwen.appending(path: "Community/Qwen3.5-0.8B-Uncensored-Final." + suffix))
        }
        #expect(variant.installed && variant.download == nil)
        try fm.removeItem(at: binary)
        #expect(!variant.installed && !variant.offersQwenRepair && variant.download == nil)
    }

    @Test func failedBaseRepairIsNotMaskedByMissingStockfish() {
        var state = LocalModelInstallation.downloading(.qwen)
        let warm = state.finish(exitStatus: 1, qwen: true, stockfish: false)
        #expect(!warm && state.qwenUnverified)
        #expect(state.next(qwen: true, stockfish: false) == .qwen)
        #expect(!LocalModelInstallation.unverified(.stockfish).qwenUnverified)
    }
}
#endif
