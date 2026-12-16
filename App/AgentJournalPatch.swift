import Foundation

/// Operates solely on the active checkpoint's dictionary. No filesystem APIs.
enum JournalPath {
    static func name(_ path: String?, id: Int) throws -> String {
        guard let path, path.utf8.count <= 300 else { throw JournalError.invalid }
        let parts = path.precomposedStringWithCanonicalMapping.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 2 && parts[0] == "task\(id)"),
              let name = parts.last, (1...255).contains(name.utf8.count), name != ".", name != "..",
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0) })
        else { throw JournalError.invalid }
        return String(name)
    }

    static func patch(_ text: String, id: Int, files: inout [String: String]) throws {
        var rows = text.components(separatedBy: "\n")[...]
        guard rows.count >= 3, rows.count <= 4096, rows.removeFirst() == "*** Begin Patch",
              rows.removeLast() == "*** End Patch" else { throw JournalError.invalid }
        var seen = Set<String>()
        func take(_ header: String) throws -> String {
            guard let line = rows.popFirst(), line.hasPrefix(header) else { throw JournalError.invalid }
            let path = try name(String(line.dropFirst(header.count)), id: id)
            guard seen.insert(path).inserted else { throw JournalError.invalid }
            return path
        }
        while let row = rows.first {
            if row.hasPrefix("*** Delete File: ") {
                let path = try take("*** Delete File: ")
                guard files.removeValue(forKey: path) != nil else { throw JournalError.invalid }
            } else if row.hasPrefix("*** Add File: ") {
                let path = try take("*** Add File: ")
                guard files[path] == nil, rows.first?.first == "+" else { throw JournalError.invalid }
                let lines = rows.prefix { $0.first == "+" }
                files[path] = lines.map { $0.dropFirst() }.joined(separator: "\n")
                rows = rows.dropFirst(lines.count)
            } else {
                let path = try take("*** Update File: ")
                guard let original = files.removeValue(forKey: path) else { throw JournalError.invalid }
                let target = rows.first?.hasPrefix("*** Move to: ") == true ? try take("*** Move to: ") : path
                guard files[target] == nil else { throw JournalError.invalid }
                files[target] = try update(original, rows: &rows)
            }
        }
    }

    private static func update(_ value: String, rows: inout ArraySlice<String>) throws -> String {
        var lines = value.components(separatedBy: "\n")
        let newline = value.hasSuffix("\n")
        if newline || value.isEmpty { lines.removeLast() }
        var cursor = 0
        var hunks = 0
        repeat {
            hunks += 1
            guard hunks <= 32 else { throw JournalError.limit }
            if let header = rows.first, header == "@@" || header.hasPrefix("@@ ") {
                rows.removeFirst()
                if header != "@@" {
                    let anchor = String(header.dropFirst(3))
                    let matches = lines.indices.dropFirst(cursor).lazy.filter { lines[$0] == anchor }.prefix(2)
                    guard matches.count == 1, let index = matches.first else { throw JournalError.conflict }
                    cursor = index + 1
                }
            }
            var old = [String]()
            var new = [String]()
            while let row = rows.first, let mark = row.first, " +-".contains(mark) {
                rows.removeFirst()
                let text = String(row.dropFirst())
                if mark != "+" { old.append(text) }
                if mark != "-" { new.append(text) }
            }
            guard old != new, old.count <= lines.count - cursor else { throw JournalError.conflict }
            let atEnd = rows.first == "*** End of File"
            if atEnd { rows.removeFirst() }
            let last = lines.count - old.count
            var match: Int?
            var comparisons = 0
            for start in (atEnd ? last : cursor)...last {
                comparisons += old.count
                guard comparisons <= 1_000_000 else { throw JournalError.limit }
                if lines[start...].starts(with: old) {
                    guard match == nil else { throw JournalError.conflict }
                    match = start
                }
            }
            guard let match else { throw JournalError.conflict }
            lines.replaceSubrange(match..<(match + old.count), with: new)
            cursor = match + new.count
            if atEnd { break }
        } while rows.first?.hasPrefix("@@") == true
        return lines.joined(separator: "\n") + (newline && !lines.isEmpty ? "\n" : "")
    }
}
