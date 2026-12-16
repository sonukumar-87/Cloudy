import Foundation

/// Incremental SSE framing. AsyncBytes.lines can build an unbounded string before
/// the consumer sees the first newline. Limit raw bytes, event data and output
/// independently, including comments and streams without a line terminator.
struct CompatibleStream {
    private typealias Failure = CompatibleEndpoint.Failure
    static let byteLimit = 16 * 1024 * 1024
    private static let eventLimit = 1024 * 1024
    private static let outputLimit = 128_000
    private var byteCount = 0
    private var firstLine = true
    private var afterCR = false
    private var line = [UInt8]()
    private var event = Data()
    private let decoder = JSONDecoder()
    private var answer = ""
    private var stopped = false
    private(set) var done = false

    mutating func append(_ byte: UInt8) throws -> String? {
        guard !done else { return nil }
        guard byteCount < Self.byteLimit else { throw Failure.tooLarge }
        byteCount += 1
        if byteCount.isMultiple(of: 4096) { try Task.checkCancellation() }
        let skipLF = afterCR && byte == 10
        afterCR = byte == 13
        if skipLF { return nil }
        if byte == 10 || byte == 13 { return try endLine() }
        guard line.count < Self.eventLimit else { throw Failure.tooLarge }
        line.append(byte)
        return nil
    }

    private mutating func endLine() throws -> String? {
        defer {
            firstLine = false
            line.removeAll(keepingCapacity: true)
        }
        guard var field = String(validating: line, as: UTF8.self) else { throw Failure.malformed }
        if firstLine, field.first == "\u{feff}" { field.removeFirst() }
        if field.isEmpty { return try dispatch() }
        guard let colon = field.firstIndex(of: ":") else { return nil }
        var value = field[field.index(after: colon)...]
        if value.first == " " { value = value.dropFirst() }
        switch field[..<colon] {
        case "data":
            guard event.count + value.utf8.count + 1 <= Self.eventLimit else { throw Failure.tooLarge }
            event.append(contentsOf: value.utf8)
            event.append(10)
        case "event" where value == "error" || value == "failed":
            throw Failure.incomplete
        default:
            break // Comments, id and retry fields never trigger a reconnect.
        }
        return nil
    }

    private mutating func dispatch() throws -> String? {
        guard !event.isEmpty else { return nil }
        defer { event.removeAll(keepingCapacity: true) }
        if event.elementsEqual("[DONE]\n".utf8) {
            done = true
            return nil
        }
        if event.count == 1 { return nil }
        guard let chunk = try? decoder.decode(Chunk.self, from: event),
              chunk.error == nil, let choices = chunk.choices else { throw Failure.malformed }
        // Empty choices carry usage. Never combine text from distinct candidates.
        guard let choice = choices.first(where: { ($0.index ?? 0) == 0 }) else { return nil }
        guard choice.error == nil, choice.delta != nil || choice.finish_reason == "stop",
              choice.delta?.refusal?.isEmpty != false,
              choice.delta?.tool_calls?.isEmpty != false, choice.delta?.function_call == nil,
              choice.delta?.role == nil || choice.delta?.role == "assistant" else { throw Failure.incomplete }
        let text = choice.delta?.content ?? ""
        // Some providers repeat the stop reason on a content-free usage frame.
        guard !stopped || text.isEmpty else { throw Failure.malformed }
        switch choice.finish_reason {
        case "stop": stopped = true
        case nil, "": break
        default: throw Failure.incomplete
        }
        guard !text.isEmpty else { return nil }
        guard answer.utf8.count + text.utf8.count <= Self.outputLimit else { throw Failure.tooLarge }
        answer += text
        return text
    }

    mutating func finish() throws -> String {
        // Accept a final marker without a trailing blank line, never an
        // unterminated command. Some servers close cleanly after a stop frame.
        if !line.isEmpty { _ = try endLine() }
        guard try dispatch() == nil, done || stopped else { throw Failure.incomplete }
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.noOutput }
        return answer
    }

    private struct Chunk: Decodable {
        let error: CompatibleErrorMarker?
        let choices: [Choice]?

        struct Choice: Decodable {
            let index: Int?
            let delta: Delta?
            let finish_reason: String?
            let error: CompatibleErrorMarker?
        }

        // Only assistant content is forwarded. Reasoning metadata and tool
        // arguments must never enter a consumer's streaming command parser.
        struct Delta: Decodable {
            let role: String?
            let content: String?
            let refusal: String?
            let tool_calls: [CompatibleErrorMarker]?
            let function_call: CompatibleErrorMarker?
        }
    }
}
