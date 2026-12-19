import Foundation

/// The source build keeps the developer's adjacent stores. A distributed
/// copy may be on a read-only image and never writes beside its bundle.
nonisolated struct InstallLocations: Sendable {
    static let packaged: Bool = {
        #if CLOUDY_STANDALONE
        true
        #else
        false
        #endif
    }()
    static let preview: Bool = {
        #if CLOUDY_PREVIEW
        true
        #else
        false
        #endif
    }()
    static let current = InstallLocations()
    let root: URL
    let manifest: URL?
    let managesLocalModels: Bool
    var modelFolder: URL { root.appendingPathComponent("LocalModels", isDirectory: true) }
    var speechFolder: URL { root.appendingPathComponent("LocalSpeech", isDirectory: true) }
    var chess: URL { modelFolder.appendingPathComponent("Stockfish-19/stockfish-macos-universal") }
    var qwen: URL { modelFolder.appendingPathComponent("Qwen", isDirectory: true) }

    init(bundle: URL = Bundle.main.bundleURL,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         standalone: Bool = InstallLocations.packaged) {
        let parent = bundle.deletingLastPathComponent()
        if standalone {
            root = home.appendingPathComponent("Library/Application Support/Cloudy", isDirectory: true)
            manifest = bundle.appendingPathComponent("Contents/Resources/local-models/manifest.json")
            managesLocalModels = true
        } else {
            root = parent
            manifest = nil
            managesLocalModels = parent.lastPathComponent == "Build"
        }
    }
}
