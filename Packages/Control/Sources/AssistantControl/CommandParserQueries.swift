import Foundation

extension CommandArguments {
    /// Subcommands go in name, identifiers and filters in options, and free-form
    /// payloads in text. Nested task files/history use the same typed commands.
    mutating func repositoryCommand(_ kind: DesktopCommand.Kind, patch: ArraySlice<String>) throws -> DesktopCommand {
        var command = DesktopCommand(kind, line: line)
        if kind == .activate || kind == .dismiss {
            command.options["id"] = try taskReference(take("a task reference"))
            return command
        }
        command.name = try take("an operation")
        switch kind {
        case .task:
            switch command.name {
            case "request":
                let alias = try take("a spoken alias")
                guard positiveID(alias) else { throw error("Expected a positive numeric alias.") }
                command.options["alias"] = alias
                command.text = try payload("a spoken summary")
                guard command.text.utf8.count <= 512 else { throw error("Spoken summary exceeds 512 UTF-8 bytes.") }
            case "title", "titleFromItem", "activate", "queue", "stop":
                command.options["id"] = try taskReference(take("a task reference"))
                switch command.name {
                case "title":
                    command.text = try payload("a title")
                    guard command.text.utf8.count <= 512 else { throw error("Title exceeds 512 UTF-8 bytes.") }
                case "titleFromItem":
                    command.options["item"] = try reference(take("an item"), kind: "item")
                case "stop":
                    let state = try take("success or pause")
                    guard state == "success" || state == "pause" else { throw error("Expected success or pause.") }
                    command.options["state"] = state
                default:
                    break
                }
            case "list":
                if ["active", "queued", "done"].contains(peek) {
                    command.options["state"] = try take("a state")
                }
                try filters(&command, allowed: ["state", "limit", "cursor", "after", "before", "text"])
                if command.options["limit"] == nil { command.options["limit"] = "20" }
            case "files", "history":
                return try repositoryCommand(command.name == "files" ? .files : .history, patch: patch)
            case "contextRemaining", "newContext":
                break
            default:
                let id = command.name == "task" ? try take("a task reference") : command.name
                command.name = "task"
                command.options["id"] = try taskReference(id)
                try filters(&command, allowed: ["previews"])
            }
        case .files:
            try files(&command, patch: patch)
        case .history:
            switch command.name {
            case "windows":
                try filters(&command, allowed: ["limit", "order"])
            case "items":
                try filters(&command, allowed: ["session", "window", "task", "roles", "types", "limit",
                                                "cursor", "order", "lines", "text", "after", "before", "modalities"])
            case "item":
                command.options["id"] = try reference(take("an item"), kind: "item")
                if !peek.isEmpty {
                    _ = consume("modalities") || consume("--modalities")
                    var modes: [String] = []
                    while !peek.isEmpty { modes.append(try take("a modality")) }
                    command.options["modalities"] = try choices(modes.joined(separator: ","), in: ["audio", "image", "text"])
                }
            default:
                throw error("Expected history windows, items or item.")
            }
        default:
            throw error("Unsupported task operation.")
        }
        return command
    }

    private mutating func payload(_ field: String) throws -> String {
        _ = consume("--")
        return try literal(field)
    }

    private mutating func files(_ command: inout DesktopCommand, patch: ArraySlice<String>) throws {
        switch command.name {
        case "list":
            if !peek.isEmpty && peek != "recursive" && peek != "--recursive" {
                command.options["path"] = try notePath(take("a relative path"), directory: true)
            }
            if consume("recursive") || consume("--recursive") { command.options["recursive"] = "true" }
        case "write", "append", "read":
            command.options["path"] = try notePath(take("a note path"))
            if command.name == "read" {
                try filters(&command, allowed: ["offset", "limit"])
            } else {
                command.text = try payload("note contents")
            }
        case "search":
            try filters(&command, allowed: ["limit", "chars", "--"])
            guard !command.text.isEmpty else { throw error("Expected search text following --.") }
            guard command.text.utf8.count <= 512 else { throw error("Search exceeds 512 UTF-8 bytes.") }
        case "patch":
            try validatePatch(patch)
            command.text = patch.joined(separator: "\n")
        default:
            throw error("Expected files list, write, append, read, search or patch.")
        }
    }

    private func positiveID(_ value: String) -> Bool {
        value.utf8.allSatisfy { (48...57).contains($0) } && (Int64(value) ?? 0) > 0
    }

    private func isID(_ value: String, kind: String) -> Bool {
        if positiveID(value) { return true }
        guard value.hasPrefix(kind) else { return false }
        let suffix = value.dropFirst(kind.count)
        return positiveID(String(suffix.first == ":" ? suffix.dropFirst() : suffix))
    }

    private func reference(_ value: String, kind: String) throws -> String {
        guard isID(value, kind: kind) else { throw error("Expected a positive \(kind) ID.") }
        return value
    }

    private func taskReference(_ value: String) throws -> String {
        guard isID(value, kind: "task") || isID(value, kind: "alias") ||
                (value.first == "@" && positiveID(String(value.dropFirst()))) else {
            throw error("Expected a positive task ID or spoken alias.")
        }
        return value
    }

    private func choices(_ value: String, in allowed: Set<String>) throws -> String {
        let parts = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(allowed.contains), parts.count == Set(parts).count else {
            throw error("Expected distinct values from \(allowed.sorted().joined(separator: ", ")).")
        }
        return value
    }

    private mutating func filters(_ command: inout DesktopCommand, allowed: Set<String>) throws {
        while !peek.isEmpty {
            var key = try take("a filter")
            if key == "--" && (allowed.contains("--") || allowed.contains("text")) {
                command.text = try literal("search text")
                return
            }
            if key.hasPrefix("--") { key.removeFirst(2) }
            switch key {
            case "role": key = "roles"
            case "kind", "type": key = "types"
            case "modality": key = "modalities"
            default: break
            }
            guard allowed.contains(key), command.options[key] == nil else {
                throw error("Unsupported or repeated query filter.")
            }
            if key == "text" {
                command.text = try payload("search text")
                return
            }
            var value = try take("a filter value")
            switch key {
            case "state":
                guard ["active", "queued", "done"].contains(value) else { throw error("Expected active, queued or done.") }
            case "limit":
                _ = try integer(value, "page size", 1...(command.kind == .files && command.name == "read" ? 65_536 : 1000))
            case "offset":
                _ = try integer(value, "offset", 0...Int(Int32.max))
            case "lines", "previews", "chars":
                _ = try integer(value, "preview size", 0...(key == "chars" ? 65_536 : 1000))
            case "order":
                if value == "asc" { value = "ascending" }
                if value == "desc" { value = "descending" }
                guard ["ascending", "descending"].contains(value) else { throw error("Expected ascending or descending.") }
            case "cursor":
                guard value.utf8.count <= 512, value.utf8.allSatisfy({ (33...126).contains($0) }) else {
                    throw error("Expected a cursor of 1–512 printable ASCII bytes.")
                }
            case "session", "window":
                value = try reference(value, kind: key)
            case "task":
                value = try taskReference(value)
            case "roles":
                value = try choices(value, in: ["user", "developer", "assistant", "harness"])
            case "types":
                value = try choices(value, in: ["audio", "video", "text"])
            case "modalities":
                value = try choices(value, in: ["audio", "image", "text"])
            case "after", "before":
                let historyID = command.kind == .history && (isID(value, kind: "window") || isID(value, kind: "item"))
                guard historyID || isID(value, kind: "task") || validDate(value) else {
                    throw error("Expected an ISO date, timestamp or supported ID.")
                }
            default:
                throw error("Unknown query filter.")
            }
            command.options[key] = value
        }
    }

    /// Check the Gregorian day as well as the spelling. Some date formatters
    /// silently normalize an impossible day into the following month.
    private func validDate(_ value: String) -> Bool {
        guard let match = value.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})(?:T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9]))?/),
              let year = Int(match.1), year > 0, let month = Int(match.2), (1...12).contains(month),
              let day = Int(match.3) else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return (1...lengths[month - 1]).contains(day)
    }

    func notePath(_ token: String, directory: Bool = false) throws -> String {
        let path = token.precomposedStringWithCanonicalMapping
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 255 &&
                part.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) }
        }) else { throw error("Expected a scoped relative note path.") }
        if parts.count == 2 || (directory && path.hasPrefix("task") && !path.contains(".")) {
            let scope = parts[0]
            guard scope.hasPrefix("task"), scope.dropFirst(4).first != "0", positiveID(String(scope.dropFirst(4))) else {
                throw error("Expected a task folder with a positive ID.")
            }
        }
        return path
    }
}

extension CommandArguments {
    /// Structural checks only. The store must verify anchors, revisions, scope
    /// ownership and quotas against its snapshot before applying any edits.
    func validatePatch(_ patch: ArraySlice<String>) throws {
        guard patch.first == "*** Begin Patch", patch.last == "*** End Patch", patch.count >= 3 else {
            throw error("Expected one framed, nonempty patch.")
        }
        var body = patch.dropFirst().dropLast()
        var paths: Set<String> = []

        func problem(_ message: String) -> CommandError { CommandError(body.startIndex + 1, message) }

        func takePath(_ header: String) throws -> String {
            guard let row = body.first, row.hasPrefix(header) else { throw problem("Expected a file header.") }
            let path = try CommandArguments(line: body.startIndex + 1, size: size, rest: "")
                .notePath(String(row.dropFirst(header.count)))
            guard paths.insert(path).inserted else { throw problem("Repeated patch path.") }
            body.removeFirst()
            return path
        }

        while let row = body.first {
            if row.hasPrefix("*** Delete File: ") {
                _ = try takePath("*** Delete File: ")
            } else if row.hasPrefix("*** Add File: ") {
                _ = try takePath("*** Add File: ")
                guard body.first?.first == "+" else { throw problem("Expected added lines starting with +.") }
                while body.first?.first == "+" { body.removeFirst() }
            } else {
                let source = try takePath("*** Update File: ")
                if body.first?.hasPrefix("*** Move to: ") == true {
                    let destination = try takePath("*** Move to: ")
                    guard source.split(separator: "/").dropLast() == destination.split(separator: "/").dropLast() else {
                        throw problem("Patch moves must stay in one task.")
                    }
                }
                var changed = false
                var inHunk = false
                while let change = body.first {
                    if change == "*** End of File" {
                        body.removeFirst()
                        break
                    }
                    if change.hasPrefix("*** ") { break }
                    if change == "@@" || change.hasPrefix("@@ ") {
                        guard !inHunk || changed else { throw problem("Empty patch hunk.") }
                        changed = false
                    } else if change.first == "+" || change.first == "-" {
                        changed = true
                    } else if change.first != " " {
                        throw problem("Expected a patch anchor, context, insertion or removal.")
                    }
                    inHunk = true
                    body.removeFirst()
                }
                guard changed else { throw problem("Each patch hunk must change at least one line.") }
            }
        }
    }
}
