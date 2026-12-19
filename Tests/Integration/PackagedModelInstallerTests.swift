#if SWIFT_PACKAGE
import CryptoKit
import Foundation
import Testing
@testable import DesktopAssistant

struct PackagedModelInstallerTests: Sendable {
    private typealias Object = [String: Any]
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/FridayRun/Audit/installer-\(UUID().uuidString)")
    private var directory: URL { root.appending(path: "Application Support/Cloudy/LocalModels") }
    private var templates: URL { root.appending(path: "Resources/local-models") }
    private var fm: FileManager { .default }

    private func put(_ data: Data, at url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func component(_ folder: String = "Qwen", files: [String: Data], aliases: [String: String] = [:],
                           downloads: [Object] = [], executables: [String] = []) -> Object {
        ["folder": folder, "files": files.mapValues(hash), "aliases": aliases,
         "downloads": downloads, "executables": executables]
    }

    @Test func previewVerifiesBundledTemplatesWithoutDownloading() throws {
        defer { try? fm.removeItem(at: root) }
        let source = Data("model resource".utf8)
        let parts = [component(files: ["start":source, "model.gguf":source],downloads:[direct(source)]),
                     component("Stockfish-19", files: ["engine":source])]
        let file = templates.appending(path: "manifest.json")
        try put(JSONSerialization.data(withJSONObject: ["components":parts]), at: file)
        #expect(throws: (any Error).self) { try PackagedModelInstaller.verifyResources(file) }
        try put(source, at: templates.appending(path:"start"))
        try put(source, at: templates.appending(path:"engine"))
        try PackagedModelInstaller.verifyResources(file)
        #expect(!fm.fileExists(atPath:directory.path))
        try put(Data("modified".utf8), at: templates.appending(path:"start"))
        #expect(throws: (any Error).self) { try PackagedModelInstaller.verifyResources(file) }
        try put(JSONSerialization.data(withJSONObject: ["components":[parts[1],parts[1]]]), at:file)
        #expect(throws: (any Error).self) { try PackagedModelInstaller.verifyResources(file) }
    }

    private func direct(_ data: Data) -> Object {
        ["url": "https://fixture.invalid/model.gguf", "size": data.count, "sha256": hash(data), "file": "model.gguf"]
    }

    // Every invocation, including an unexpected retry, is isolated from the network.
    private func install(_ components: [Object], qwen: Bool = true, stockfish: Bool = false,
                         payload: Data? = nil, status: Int = 200, cancel: Bool = false) async throws {
        let manifest = templates.appending(path: "manifest.json")
        try put(JSONSerialization.data(withJSONObject: ["components": components]), at: manifest)
        try await PackagedModelInstaller.$fixture.withValue({ _, path in
            guard let payload else {
                Issue.record("Unexpected download")
                throw URLError(.notConnectedToInternet)
            }
            try payload.write(to: path)
            if cancel { withUnsafeCurrentTask { $0?.cancel() } }
            return status
        }) {
            try await PackagedModelInstaller.install(manifest: manifest, directory: directory,
                                                     qwen: qwen, stockfish: stockfish)
        }
    }

    @Test func repairKeepsWeightsCachesAndUnrelatedFiles() async throws {
        defer { try? fm.removeItem(at: root) }
        let folder = directory.appending(path: "Qwen")
        let start = Data("launcher".utf8), model = Data("weights".utf8), library = Data("library".utf8)
        let notice = "licenses/Qwen3.5-Apache-2.0.txt"
        let binary = "llama-b13368/libtest.1.2.3.dylib"
        let alias = "llama-b13368/libtest.dylib"
        let links = [alias: "libtest.1.dylib", "llama-b13368/libtest.1.dylib": "libtest.1.2.3.dylib"]
        let qwen = component(files: ["start": start, "model.gguf": model, binary: library,
                                     notice: Data("notice\r\n".utf8)],
                             aliases: links, downloads: [direct(model)], executables: ["start"])
        try put(start, at: templates.appending(path: "start"))
        try put(library, at: templates.appending(path: binary))
        try put(Data("notice\n".utf8), at: templates.appending(path: notice))
        try await install([qwen], payload: model)
        let launcher = folder.appending(path: "start")
        let link = folder.appending(path: alias)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: launcher.path)
        try fm.removeItem(at: templates.appending(path: "start"))
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "wrong.dylib")
        try put(Data(), at: folder.appending(path: binary))
        for name in ["cache/keep", "tmp/keep", "Community/keep"] {
            try put(model, at: folder.appending(path: name))
        }

        try await install([qwen])
        #expect(fm.isExecutableFile(atPath: launcher.path))
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "libtest.1.dylib")
        #expect(try Data(contentsOf: link) == library)
        #expect(try Data(contentsOf: folder.appending(path: notice)) == Data("notice\r\n".utf8))
        for name in ["model.gguf", "cache/keep", "tmp/keep", "Community/keep"] {
            #expect(try Data(contentsOf: folder.appending(path: name)) == model)
        }
    }

    @Test(arguments: ["status", "size", "digest"])
    func failedDownloadPublishesNothing(_ reason: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let launcher = directory.appending(path: "Qwen/start")
        let old = Data("old".utf8), new = Data("new".utf8)
        try put(old, at: launcher)
        try put(new, at: templates.appending(path: "start"))
        let qwen = component(files: ["start": new, "model.gguf": new], downloads: [direct(new)])
        let bytes = reason == "digest" ? old : reason == "size" ? Data() : new
        await #expect(throws: (any Error).self) {
            try await install([qwen], payload: bytes, status: reason == "status" ? 206 : 200)
        }
        #expect(try Data(contentsOf: launcher) == old)
        #expect(!fm.fileExists(atPath: directory.appending(path: "Qwen/model.gguf").path))
        let contents = try fm.contentsOfDirectory(atPath: directory.path)
        #expect(!contents.contains { $0.hasPrefix(".setup-") })
    }

    @Test func cancellationDiscardsEvenACompleteDownload() async {
        defer { try? fm.removeItem(at: root) }
        let task = Task {
            let data = Data("test".utf8)
            try await install([component(files: ["model.gguf": data], downloads: [direct(data)])],
                              payload: data, cancel: true)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!fm.fileExists(atPath: directory.appending(path: "Qwen").path))
    }

    @Test(arguments: ["Qwen", "Qwen/cache", "Qwen/llama", "Qwen/start"])
    func refusesLinksInInstallPaths(_ name: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let link = directory.appending(path: name)
        let sibling = root.appending(path: "sibling")
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: sibling)
        let data = Data("file".utf8)
        try put(data, at: templates.appending(path: "start"))
        try put(data, at: templates.appending(path: "llama/test"))
        await #expect(throws: (any Error).self) {
            try await install([component(files: ["start": data, "llama/test": data])])
        }
        #expect(try fm.contentsOfDirectory(atPath: sibling.path).isEmpty)
    }

    @Test func rejectsEscapesCyclesAndInsecureTransfersBeforeFetching() async throws {
        defer { try? fm.removeItem(at: root) }
        let data = Data("file".utf8)
        let files = ["model.gguf": data]
        var insecure = direct(data)
        insecure["url"] = "http://fixture.invalid/model.gguf"
        var archive = direct(data)
        archive["file"] = nil
        archive["members"] = ["model.gguf": "../escape"]
        for invalid in [
            component(files: ["../escape": data]),
            component(files: files, aliases: ["a.dylib": "../escape.dylib"]),
            component(files: files, aliases: ["a.dylib": "b.dylib", "b.dylib": "a.dylib"]),
            component(files: files, downloads: [insecure]),
            component(files: files, downloads: [archive]),
            component(files: files, downloads: [direct(data), direct(data)])
        ] {
            await #expect(throws: (any Error).self) { try await install([invalid]) }
        }
        #expect(!fm.fileExists(atPath: directory.appending(path: "Qwen").path))
    }

    // Tiny uncompressed ustar in memory. Only the production extractor reads it.
    private func archive(_ files: [(String, Data)]) -> Data {
        var data = Data()
        for (name, bytes) in files {
            var header = [UInt8](repeating: 0, count: 512)
            func field(_ offset: Int, _ value: String) {
                header.replaceSubrange(offset..<(offset + value.utf8.count), with: value.utf8)
            }
            field(0, name)
            field(100, "0000644")
            field(108, "0000000")
            field(116, "0000000")
            field(124, String(format: "%011o", UInt32(bytes.count)))
            field(136, "00000000000")
            field(148, "        ")
            field(156, "0")
            field(257, "ustar")
            field(263, "00")
            let sum = header.reduce(UInt32(0)) { $0 + UInt32($1) }
            field(148, String(format: "%06o", sum) + "\0 ")
            data.append(contentsOf: header)
            data.append(bytes)
            data.append(Data(count: (512 - bytes.count % 512) % 512))
        }
        data.append(Data(count: 1024))
        return data
    }

    @Test func failedStockfishLeavesQwenAndRetryExtractsOnlyPinnedMember() async throws {
        defer { try? fm.removeItem(at: root) }
        let engine = "stockfish-macos-universal"
        let start = Data("launcher".utf8), binary = Data("engine".utf8)
        let tar = archive([("stockfish/" + engine, binary), ("stockfish/extra", start)])
        let item: Object = ["url": "https://fixture.invalid/stockfish.tar.gz", "size": tar.count,
                            "sha256": hash(tar), "members": [engine: "stockfish/" + engine]]
        let stockfish = component("Stockfish-19", files: [engine: binary], downloads: [item], executables: [engine])
        let qwen = component(files: ["start": start], executables: ["start"])
        try put(start, at: templates.appending(path: "start"))
        var corrupt = tar
        corrupt[corrupt.count - 1] = 1
        await #expect(throws: (any Error).self) {
            try await install([stockfish, qwen], stockfish: true, payload: corrupt)
        }
        let launcher = directory.appending(path: "Qwen/start")
        let folder = directory.appending(path: "Stockfish-19")
        #expect(try Data(contentsOf: launcher) == start)
        #expect(!fm.fileExists(atPath: folder.path))
        try await install([stockfish], qwen: false, stockfish: true, payload: tar)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == [engine])
        #expect(fm.isExecutableFile(atPath: folder.appending(path: engine).path))
        #expect(try Data(contentsOf: folder.appending(path: engine)) == binary)
    }
}
#endif
