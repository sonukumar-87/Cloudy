import CryptoKit
import Darwin
import Foundation

/// Only the bundled manifest supplies names, digests and download locations.
/// The caller supplies the writable LocalModels directory, never the app bundle.
nonisolated enum PackagedModelInstaller {
    private struct Manifest: Decodable {
        let components: [Component]
    }

    private struct Component: Decodable {
        let folder: String
        let files: [String: String]
        let aliases: [String: String]
        let downloads: [Download]
        let executables: Set<String>

        var regular: Set<String> { Set(files.keys).subtracting(aliases.keys) }
        var bundled: Set<String> {
            var names = regular
            for item in downloads {
                if let file = item.file { names.remove(file) }
                if let members = item.members { names.subtract(members.keys) }
            }
            return names
        }
        var directories: Set<String> {
            var names = Set<String>()
            for path in Set(files.keys).union(aliases.keys) {
                if let slash = path.firstIndex(of: "/") { names.insert(String(path[..<slash])) }
            }
            if folder == "Qwen" { names.formUnion(["cache", "tmp"]) }
            return names
        }
    }

    private struct Download: Decodable {
        let url: String
        let size: Int64
        let sha256: String
        let file: String?
        let members: [String: String]?
    }

    private enum Failure: String, LocalizedError {
        case manifest = "The bundled model manifest is invalid."
        case path = "An unexpected file or link is blocking the local model installation."
        case busy = "Another local model installation is in progress."
        case transfer = "The model download did not finish successfully."
        case archive = "The model archive did not contain the expected regular files."
        case verification = "The local model files could not be verified."
        var errorDescription: String? { rawValue }
    }

    // Read only the packaged templates and pins. This path never creates a
    // model directory and works on a mounted, read-only disk image.
    static func verifyResources(_ manifest: URL) throws {
        guard manifest.isFileURL, try regularFile(manifest) != nil else { throw Failure.manifest }
        let package = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest))
        guard package.components.map({ $0.folder }).sorted() == ["Qwen", "Stockfish-19"] else {
            throw Failure.manifest
        }
        let folder = manifest.deletingLastPathComponent()
        for part in package.components {
            try validate(part)
            for name in part.bundled {
                let file = folder.appendingPathComponent(name)
                try checkDirectory(file.deletingLastPathComponent(), create: false)
                guard try regularFile(file) != nil, try digest(file) == part.files[name]?.lowercased() else {
                    throw Failure.verification
                }
            }
        }
    }

    @concurrent static func install(manifest: URL, directory: URL, qwen: Bool, stockfish: Bool) async throws {
        try Task.checkCancellation()
        guard qwen || stockfish else { return }
        guard manifest.isFileURL, directory.isFileURL,
              try regularFile(manifest) != nil else { throw Failure.manifest }
        let package = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest))
        let templates = manifest.deletingLastPathComponent()
        try prepareRoot(directory)
        let lease = directory.appendingPathComponent(".install.lock")
        _ = try regularFile(lease)
        let lock = open(lease.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw Failure.path }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }

        // A failed second component must leave a successful first one usable.
        var failure: (any Error)?
        for (name, selected) in [("Qwen", qwen), ("Stockfish-19", stockfish)] where selected {
            try Task.checkCancellation()
            do {
                let matches = package.components.filter { $0.folder == name }
                guard matches.count == 1, let component = matches.first else { throw Failure.manifest }
                try validate(component)
                try await repair(component, in: directory, templates: templates)
            } catch {
                try Task.checkCancellation()
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
    }

    // The pinned payload uses basenames or a single subdirectory. No tar
    // patterns, option-like names, absolute paths or ambiguous path segments.
    private static func validName(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count <= 2 && parts.allSatisfy { part in
            guard let first = part.first, first != ".", first != "-", part.utf8.count <= 255 else { return false }
            return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        }
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    private static func validate(_ component: Component) throws {
        let files = component.regular
        let paths = files.union(component.aliases.keys)
        let directories = component.directories
        let names = paths.union(directories)
        guard !files.isEmpty, paths.allSatisfy(validName),
              paths.isDisjoint(with: directories),
              Set(names.map { $0.lowercased() }).count == names.count,
              component.files.values.allSatisfy(validDigest),
              component.executables.isSubset(of: files) else { throw Failure.manifest }

        if component.folder == "Qwen", paths.contains(where: { $0.hasPrefix("tmp/") || $0.hasPrefix("cache/") }) {
            throw Failure.manifest
        }

        // The unversioned dylib can point at a major-version alias, which
        // must ultimately point to a pinned sibling, never to a tar link.
        for alias in component.aliases.keys {
            var seen = Set<String>()
            var name = alias
            while let target = component.aliases[name] {
                guard seen.insert(name).inserted, name.hasSuffix(".dylib"),
                      validName(target), !target.contains("/"), target.hasSuffix(".dylib")
                else { throw Failure.manifest }
                let parent = name.lastIndex(of: "/").map { String(name[...$0]) } ?? ""
                name = parent + target
            }
            guard files.contains(name) else { throw Failure.manifest }
            if let pin = component.files[alias], pin.lowercased() != component.files[name]?.lowercased() {
                throw Failure.manifest
            }
        }

        var assigned = Set<String>()
        for item in component.downloads {
            guard item.size > 0, validDigest(item.sha256),
                  item.url.utf8.allSatisfy({ (33...126).contains($0) }), !item.url.contains("\\"),
                  let url = URLComponents(string: item.url, encodingInvalidCharacters: false),
                  url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
                  url.fragment == nil else { throw Failure.manifest }
            switch (item.file, item.members) {
            case let (file?, nil):
                guard files.contains(file), assigned.insert(file).inserted,
                      component.files[file]?.lowercased() == item.sha256.lowercased() else { throw Failure.manifest }
            case let (nil, members?):
                guard !members.isEmpty, Set(members.values).count == members.count else { throw Failure.manifest }
                for (name, member) in members {
                    guard files.contains(name), assigned.insert(name).inserted,
                          validName(member) else { throw Failure.manifest }
                }
            default: throw Failure.manifest
            }
        }
    }

    private static func info(_ url: URL) throws -> stat? {
        var value = stat()
        if lstat(url.path, &value) == 0 { return value }
        guard errno == ENOENT else { throw Failure.path }
        return nil
    }

    private static func regularFile(_ url: URL) throws -> stat? {
        guard let value = try info(url) else { return nil }
        guard value.st_mode & S_IFMT == S_IFREG else { throw Failure.path }
        return value
    }

    private static func checkDirectory(_ url: URL, create: Bool) throws {
        if let value = try info(url) {
            guard value.st_mode & S_IFMT == S_IFDIR else { throw Failure.path }
        } else if create {
            guard mkdir(url.path, 0o700) == 0 else { throw Failure.path }
        }
    }

    private static func prepareRoot(_ root: URL) throws {
        guard root.path.hasPrefix("/"), root.path != "/" else { throw Failure.path }
        var parent = URL(fileURLWithPath: "/", isDirectory: true)
        for name in root.pathComponents.dropFirst() {
            guard name != ".", name != ".." else { throw Failure.path }
            parent.appendPathComponent(name, isDirectory: true)
            try checkDirectory(parent, create: true)
        }
    }

    private static func checkTree(_ component: Component, at folder: URL, create: Bool) throws {
        try checkDirectory(folder.deletingLastPathComponent(), create: false)
        try checkDirectory(folder, create: create)
        for name in component.directories {
            try checkDirectory(folder.appendingPathComponent(name), create: create)
        }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func digest(_ url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.path }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hex(hash.finalize())
    }

    private struct Changes {
        var replace = Set<String>()
        var permissions = Set<String>()
    }

    private static func changes(_ component: Component, in folder: URL) throws -> Changes {
        try checkTree(component, at: folder, create: false)
        var changes = Changes()
        for name in component.regular {
            try Task.checkCancellation()
            let path = folder.appendingPathComponent(name)
            if let file = try regularFile(path), try digest(path) == component.files[name]?.lowercased() {
                if component.executables.contains(name), file.st_mode & 0o100 == 0 {
                    changes.permissions.insert(name)
                }
            } else {
                changes.replace.insert(name)
            }
        }
        for (name, target) in component.aliases {
            let url = folder.appendingPathComponent(name)
            if let entry = try info(url) {
                guard entry.st_mode & S_IFMT == S_IFLNK else { throw Failure.path }
                if try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == target { continue }
            }
            changes.replace.insert(name)
        }
        return changes
    }

    private static func repair(_ component: Component, in root: URL, templates: URL) async throws {
        let folder = root.appendingPathComponent(component.folder)
        let plan = try changes(component, in: folder)
        let changed = plan.replace.union(plan.permissions)
        if changed.isEmpty {
            try checkTree(component, at: folder, create: true)
            return
        }

        let fm = FileManager.default
        let work = root.appendingPathComponent(".setup-" + UUID().uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw Failure.path }
        defer { try? fm.removeItem(at: work) }
        let stage = work.appendingPathComponent(component.folder)
        try checkTree(component, at: stage, create: true)

        for name in plan.replace.intersection(component.bundled) {
            try Task.checkCancellation()
            let source = templates.appendingPathComponent(name)
            try checkDirectory(source.deletingLastPathComponent(), create: false)
            guard try regularFile(source) != nil else { throw Failure.verification }
            var data = try Data(contentsOf: source)
            // Match setup-local-models when a checkout normalized the notices.
            if hex(SHA256.hash(data: data)) != component.files[name]?.lowercased(),
               var text = String(data: data, encoding: .utf8) {
                text = text.replacingOccurrences(of: "\r\n", with: "\n")
                if name == "licenses/Qwen3.5-Apache-2.0.txt" {
                    text = text.replacingOccurrences(of: "\n", with: "\r\n")
                }
                data = Data(text.utf8)
            }
            try data.write(to: stage.appendingPathComponent(name), options: .withoutOverwriting)
        }
        for name in plan.permissions {
            try fm.copyItem(at: folder.appendingPathComponent(name), to: stage.appendingPathComponent(name))
        }
        for (name, target) in component.aliases where plan.replace.contains(name) {
            try fm.createSymbolicLink(atPath: stage.appendingPathComponent(name).path, withDestinationPath: target)
        }
        for item in component.downloads {
            try Task.checkCancellation()
            if let name = item.file, plan.replace.contains(name) {
                try await fetch(item, to: stage.appendingPathComponent(name), work: work)
            } else if let members = item.members {
                let needed = members.filter { plan.replace.contains($0.key) }
                guard !needed.isEmpty else { continue }
                let archive = work.appendingPathComponent(UUID().uuidString + ".tar.gz")
                try await fetch(item, to: archive, work: work)
                try await unpack(archive, members: needed, stage: stage, work: work)
            }
        }

        // Never publish an unverified replacement. Files already in use stay
        // in place until their individual rename, and the launcher goes last.
        for name in changed.intersection(component.regular) {
            let path = stage.appendingPathComponent(name)
            guard try regularFile(path) != nil, try digest(path) == component.files[name]?.lowercased()
            else { throw Failure.verification }
            let executable = component.executables.contains(name) || name.hasSuffix(".dylib")
            guard chmod(path.path, executable ? 0o700 : 0o600) == 0 else { throw Failure.path }
        }
        try Task.checkCancellation()
        try checkTree(component, at: folder, create: false)
        if try info(folder) == nil {
            try fm.moveItem(at: stage, to: folder)
        } else {
            try checkTree(component, at: folder, create: true)
            let order = changed.subtracting(["start"]).sorted() + (changed.contains("start") ? ["start"] : [])
            for name in order {
                let destination = folder.appendingPathComponent(name)
                if let existing = try info(destination) {
                    let expected: mode_t = component.aliases[name] == nil ? S_IFREG : S_IFLNK
                    guard existing.st_mode & S_IFMT == expected else { throw Failure.path }
                }
                guard rename(stage.appendingPathComponent(name).path, destination.path) == 0 else { throw Failure.path }
            }
        }
        let remaining = try changes(component, in: folder)
        guard remaining.replace.isEmpty, remaining.permissions.isEmpty else { throw Failure.verification }
    }

    #if SWIFT_PACKAGE
    // Scoped to one test task. Fixture bytes still pass every status, size and digest check.
    @TaskLocal static var fixture: (@Sendable (URL, URL) throws -> Int)?
    #endif

    private static func fetch(_ item: Download, to path: URL, work: URL) async throws {
        guard let url = URL(string: item.url) else { throw Failure.manifest }
        let status: Int
        #if SWIFT_PACKAGE
        if let fixture {
            status = try fixture(url, path)
        } else {
            status = try await download(item, to: path, work: work)
        }
        #else
        status = try await download(item, to: path, work: work)
        #endif
        try Task.checkCancellation()
        guard status == 200 else { throw Failure.transfer }
        guard try regularFile(path)?.st_size == item.size else { throw Failure.verification }
        // Raw files are hashed with the other staged files. Check archives before opening them.
        if item.members != nil, try digest(path) != item.sha256.lowercased() { throw Failure.verification }
    }

    private static func download(_ item: Download, to path: URL, work: URL) async throws -> Int {
        let status = work.appendingPathComponent(UUID().uuidString)
        // -q must be first. Never consult user curl settings or inherit proxy variables.
        try await run("/usr/bin/curl", [
            "-q", "--silent", "--fail", "--globoff", "--disallow-username-in-url",
            "--proto", "=https", "--proto-redir", "=https", "--location", "--max-redirs", "10",
            "--noproxy", "*", "--connect-timeout", "15", "--max-time", "1200",
            "--max-filesize", String(item.size), "--output", path.path,
            "--write-out", "%{http_code}", "--", item.url
        ], output: status, work: work)
        return Int(try String(contentsOf: status, encoding: .utf8)) ?? 0
    }

    private static func unpack(_ archive: URL, members: [String: String], stage: URL, work: URL) async throws {
        // Never let tar choose a filesystem destination, create links or restore attributes.
        let listing = work.appendingPathComponent(UUID().uuidString)
        try await run("/usr/bin/tar", ["-tvf", archive.path, "--"] + members.values.sorted(),
                      output: listing, work: work)
        var expected = Set(members.values)
        for line in try String(contentsOf: listing, encoding: .utf8).split(separator: "\n") {
            guard line.first == "-", let name = line.split(whereSeparator: { $0.isWhitespace }).last,
                  expected.remove(String(name)) != nil else { throw Failure.archive }
        }
        guard expected.isEmpty else { throw Failure.archive }
        for (name, member) in members {
            try await run("/usr/bin/tar", ["-xOf", archive.path, "--", member],
                          output: stage.appendingPathComponent(name), work: work)
        }
    }

    private static func run(_ executable: String, _ arguments: [String], output: URL, work: URL) async throws {
        try Task.checkCancellation()
        let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.path }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.currentDirectoryURL = work
        child.environment = ["PATH": "/usr/bin:/bin", "HOME": work.path, "TMPDIR": work.path, "LC_ALL": "C"]
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.standardOutput = handle
        let result: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
                child.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try child.run()
                    if Task.isCancelled && child.isRunning { child.terminate() }
                } catch {
                    child.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if child.isRunning { child.terminate() }
        }
        try Task.checkCancellation()
        guard result == 0 else { throw executable == "/usr/bin/tar" ? Failure.archive : Failure.transfer }
    }
}
