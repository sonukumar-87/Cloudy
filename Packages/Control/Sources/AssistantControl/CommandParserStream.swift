import Foundation

public enum CommandParser {
    public static func parse(_ source: String, size: CGSize, pointer: CGPoint) throws -> [DesktopCommand] {
        var stream = CommandStream()
        try stream.append(source)
        return try stream.finish(size: size, pointer: pointer)
    }
}

/// Single-use. Preview callbacks use one-based physical line numbers. A framed patch
/// has one preview, including its embedded newlines. Only finish can publish ready.
public struct CommandStream {
    public var onBegin: ((Int) -> Void)?
    public var onDelta: ((Int, String) -> Void)?
    public var onReady: ((DesktopCommand) -> Void)?
    public var onCancelled: ((Int) -> Void)?

    private var lines: [String] = []
    private var starts: [Int] = []
    private var current: [UInt8] = []
    private var bytes = 0
    private var pendingCR = false
    private var inPatch = false
    private var closed = false

    private let repairFormatting:Bool
    // Only the frame owner can supply these names. Never infer them from
    // the model response or strip arbitrary trailing words from a command.
    private let menuPaths:[String]
    public init(repairFormatting:Bool = false,menuPaths:[String] = []) {
        self.repairFormatting=repairFormatting
        self.menuPaths=menuPaths
    }

    /// Only repair unambiguous presentation mistakes on complete lines.
    /// Preserve literal payloads and patches. The normal parser still
    /// validates every repaired command, element number and coordinate.
    private func repaired(_ source:String) -> String {
        let trimmed = source.trimmingCharacters(in:.whitespaces)
        if trimmed.isEmpty || ["```","```text","```plaintext"].contains(trimmed) {return ""}
        let raw = source.drop(while:{$0.isWhitespace})
        // Match the parser's scalar boundary. A leading mark in the literal
        // can join the separator space into a single Swift Character.
        let token = raw.unicodeScalars.prefix(while: { !$0.properties.isWhitespace })
        var verb = String(token)
        if ["menu","window"].contains(verb.lowercased()) {verb = verb.lowercased()}
        if let exact = DesktopCommand.Kind(rawValue:verb.lowercased()) {verb = exact.rawValue}
        let tail = raw.unicodeScalars[token.endIndex...]
        if ["text","files","task","label","ink","history"].contains(verb) {return verb + String(tail)}
        var args = String(tail).trimmingCharacters(in:.whitespaces)
        if verb=="window" {args=args.lowercased().replacingOccurrences(of:" ",with:"-")}
        if ["press","focus","type","menu"].contains(verb),args.hasPrefix("# ") {
            args = "#" + args.dropFirst(2).drop(while:{$0.isWhitespace})
        }
        // Some planners copy the quoted path printed after a menu number.
        // Compare exact bytes, including quoting. A stale path, a second
        // command or an explanation must still fail the ordinary parser.
        if verb=="menu",args.first=="#",let space=args.firstIndex(of:" "),
           let n=Int(args[args.index(after:args.startIndex)..<space]),
           (1...16).contains(n),menuPaths.indices.contains(n-1),
           !menuPaths[n-1].isEmpty,
           args.utf8.elementsEqual(("#\(n) "+String(reflecting:menuPaths[n-1])).utf8) {
            args="#\(n)"
        }
        if verb == "type",args.hasPrefix("#"),let sep = args.firstIndex(of:" ") {
            // A leading combining mark can share a grapheme with the opening quote.
            let payload = args[args.index(after:sep)...].unicodeScalars
            if payload.first == "“",payload.last == "”",payload.count >= 2 {
                let contents = String(payload.dropFirst().dropLast())
                if let data = try? JSONEncoder().encode(contents) {
                    args = String(args[..<sep])+" "+String(decoding:data,as:UTF8.self)
                }
            }
        }
        if ["move","drag","scroll","polyline","line","circle","arc","box","rect","fill"].contains(verb) {
            args = args.components(separatedBy:",").map{$0.trimmingCharacters(in:.whitespaces)}.joined(separator:",")
        }
        if verb == "sleep",args.lowercased().hasSuffix("ms") {args = String(args.dropLast(2)).trimmingCharacters(in:.whitespaces)}
        if verb == "finish",args.first == ":" {args = String(args.dropFirst()).trimmingCharacters(in:.whitespaces)}
        return args.isEmpty ? verb : verb+" "+args
    }

    private var consumed = 0
    private var streamingBatch:CommandBatch?
    private var sawFinish = false
    /// Yield complete commands only. A patch is one operation. A trailing
    /// fragment stays buffered until its newline or a successful stream end.
    public mutating func takeReady(size:CGSize,pointer:CGPoint) throws -> [DesktopCommand] {
        try requireOpen()
        if streamingBatch == nil { streamingBatch = try CommandBatch(size:size,pointer:pointer) }
        var result:[DesktopCommand] = []
        while consumed < starts.count {
            let line = starts[consumed]
            let last = consumed+1 == starts.count
            if line > lines.count || (last && inPatch) { break }
            if sawFinish { throw CommandError(line,"Finish must be last.") }
            let stop = last ? lines.count : starts[consumed+1]-1
            let command = try streamingBatch!.parse(lines[line-1],line:line,patch:lines[line..<stop])
            sawFinish = command.kind == .finish
            consumed += 1
            result.append(command)
        }
        return result
    }

    public mutating func append(_ delta: String) throws {
        try requireOpen()
        do {
            let input = delta.utf8
            guard input.count <= 65_536 - bytes else {
                throw CommandError(lines.count + 1, "Batch exceeds 65536 UTF-8 bytes.")
            }
            bytes += input.count
            var start = input.startIndex
            for i in input.indices {
                let byte = input[i]
                if pendingCR && byte != 10 {
                    throw CommandError(lines.count + 1, "Expected LF after CR.")
                }
                if byte == 10 || byte == 13 {
                    try preview(input[start..<i])
                    if byte == 10 { try endLine() }
                    pendingCR = byte == 13
                    start = input.index(after: i)
                } else if byte < 32 && byte != 9 || byte == 127 {
                    throw CommandError(lines.count + 1, "Unexpected control character.")
                }
            }
            try preview(input[start...])
        } catch {
            cancel()
            throw error
        }
    }

    public mutating func finish(size: CGSize, pointer: CGPoint) throws -> [DesktopCommand] {
        try requireOpen()
        do {
            guard !pendingCR else { throw CommandError(lines.count + 1, "Incomplete CRLF.") }
            if !current.isEmpty { try endLine() }
            guard !starts.isEmpty else { throw CommandError(1, "Expected a command.") }
            guard !inPatch else { throw CommandError(starts.last ?? 1, "Missing patch terminator.") }
            var batch = try CommandBatch(size: size, pointer: pointer)
            var result: [DesktopCommand] = []
            for (start, end) in zip(starts, starts.dropFirst() + [lines.count + 1]) {
                if result.last?.kind == .finish {
                    throw CommandError(start, "Finish must be the final command.")
                }
                let command = try batch.parse(lines[start - 1], line: start, patch: lines[start..<(end - 1)])
                result.append(command)
            }
            close()
            if let onReady { result.forEach(onReady) }
            return result
        } catch {
            cancel()
            throw error
        }
    }

    public mutating func cancel() {
        guard !closed else { return }
        if let onCancelled { starts.forEach(onCancelled) }
        close()
    }

    private mutating func close() {
        closed = true
        current = []
        lines = []
        starts = []
    }

    private func requireOpen() throws {
        guard !closed else { throw CommandError(1, "This command stream has ended.") }
    }

    private mutating func preview(_ fragment: Substring.UTF8View) throws {
        guard !fragment.isEmpty else { return }
        let line = lines.count + 1
        guard current.count + fragment.count <= 16_384 else {
            throw CommandError(line, "Line exceeds 16384 UTF-8 bytes.")
        }
        if current.isEmpty {
            guard line <= 2048 else { throw CommandError(line, "Batch exceeds 2048 lines.") }
            if inPatch {
                onDelta?(starts.last ?? line, "\n")
            } else {
                guard starts.count < 256 else { throw CommandError(line, "Batch exceeds 256 commands.") }
                starts.append(line)
                onBegin?(line)
            }
        }
        current.append(contentsOf: fragment)
        onDelta?(starts.last ?? line, String(decoding: fragment, as: UTF8.self))
    }

    private mutating func endLine() throws {
        var value = String(decoding: current, as: UTF8.self)
        if repairFormatting && !inPatch {
            value = repaired(value)
            if value.isEmpty {
                if !current.isEmpty {starts.removeLast()}
                current.removeAll(keepingCapacity:true)
                return
            }
        }
        guard !value.isEmpty, !value.unicodeScalars.contains(where: {
            (0x80...0x9F).contains($0.value) || $0.value == 0x2028 || $0.value == 0x2029
        }) else {
            throw CommandError(lines.count + 1, "Empty line or unexpected line separator.")
        }
        if inPatch {
            inPatch = value != "*** End Patch"
        } else if value.hasPrefix("files ") || value.hasPrefix("task ") {
            let words = value.split(separator: " ", maxSplits: 3)
            inPatch = words == ["files", "patch"] || words == ["task", "files", "patch"]
        }
        lines.append(value)
        current.removeAll(keepingCapacity: true)
    }
}

public struct CommandError: LocalizedError {
    public var category:String {
        if problem.contains("quoted") || problem.contains("single-line") {return "literal format"}
        if problem.contains("Empty line") {return "blank line"}
        if problem.contains("Unknown command") {return "unknown verb"}
        if problem.contains("element number") {return "element number"}
        return "command syntax"
    }
    public var retryHint:String {
        switch category {
        case "literal format": "The field needs a single line. Use text followed by the complete inline literal if already focused."
        case "blank line": "Remove blank lines."
        case "unknown verb": "Use only the listed command verbs."
        case "element number": "Use a current #N target."
        default: "Check the command syntax."
        }
    }
    let line: Int
    private let problem: String

    init(_ line: Int, _ problem: String) {
        self.line = line
        self.problem = problem
    }

    public var errorDescription: String? { "Line \(line). \(problem)" }
}
