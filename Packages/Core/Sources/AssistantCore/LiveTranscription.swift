import Foundation

/// One manually committed microphone turn. The producer awaits each append in order.
public actor LiveTranscription {
    public static let modelID = "gpt-live-transcribe"
    private let connect: @Sendable () async throws -> any TranscriptionSocket
    private let timeout: Duration
    private let allowed: @MainActor @Sendable () -> Bool
    private let provisional: (@MainActor @Sendable (String) -> Void)?
    private var socket: (any TranscriptionSocket)?
    private var reader: Task<String, Error>?
    private var pcm = TranscriptionPCM()
    private var sending = false
    private var closed = false

    public init(profile: UUID,
                allowed: @escaping @MainActor @Sendable () -> Bool = { true },
                provisional: (@MainActor @Sendable (String) -> Void)? = nil) {
        self.allowed = allowed
        self.provisional = provisional
        timeout = .seconds(12)
        connect = {
            let key = try await CredentialVault(profile: profile).load()
            try Task.checkCancellation()
            return TranscriptionWebSocket(key: key)
        }
    }

    // Offline tests supply a complete transport, without loading a credential.
    init(socket: any TranscriptionSocket, timeout: Duration = .seconds(12),
         allowed: @escaping @MainActor @Sendable () -> Bool = { true },
         provisional: (@MainActor @Sendable (String) -> Void)? = nil) {
        self.allowed = allowed
        self.provisional = provisional
        self.timeout = timeout
        connect = { socket }
    }

    deinit {
        reader?.cancel()
        socket?.close()
    }

    // Consent can change while a key loads, the socket connects or a send queues.
    @MainActor private static func check(_ allowed: @MainActor @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard allowed() else { throw CancellationError() }
    }

    public func append(_ samples: Data, rate: UInt32) async throws {
        guard !closed, !sending else { throw CancellationError() }
        sending = true
        defer { sending = false }
        do {
            try Task.checkCancellation()
            let chunk = try pcm.convert(samples, rate: rate)
            guard !chunk.isEmpty else { return }
            let allowed = self.allowed
            let channel: any TranscriptionSocket
            if let socket {
                channel = socket
            } else {
                try await Self.check(allowed)
                guard !closed else { throw CancellationError() }
                channel = try await connect()
                guard !closed else {
                    channel.close()
                    throw CancellationError()
                }
                socket = channel
            }
            let first = reader == nil
            try await channel.bounded(timeout) {
                if first {
                    try await Self.check(allowed)
                    channel.start()
                    try await channel.expect("session.created")
                    try await Self.check(allowed)
                    try await channel.send(Self.update)
                    try await channel.expect("session.updated")
                }
                try await Self.check(allowed)
                try await channel.send(#"{"type":"input_audio_buffer.append","audio":"\#(chunk.base64EncodedString())"}"#)
            }
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            if first {
                let provisional = self.provisional
                reader = Task {
                    try await channel.transcript { text in
                        guard let provisional else { return }
                        try await MainActor.run {
                            try Self.check(allowed)
                            provisional(text)
                        }
                    }
                }
            }
        } catch {
            stop()
            throw error
        }
    }

    public func finish() async throws -> String {
        try await finish(timeout: timeout)
    }

    // The in-memory transport can exercise a missing final independently
    // of the setup and append deadline.
    func finish(timeout: Duration) async throws -> String {
        guard !closed, !sending else { throw CancellationError() }
        sending = true
        defer { stop() }
        try Task.checkCancellation()
        guard let socket, let reader else { throw ComposerFailure.paused }
        let allowed = self.allowed
        let text = try await socket.bounded(timeout) {
            try await Self.check(allowed)
            try await socket.send(#"{"type":"input_audio_buffer.commit"}"#)
            return try await reader.value
        }
        try await Self.check(allowed)
        guard !closed else { throw CancellationError() }
        return text
    }

    public func cancel() async { stop() }

    private func stop() {
        closed = true
        reader?.cancel()
        reader = nil
        socket?.close()
        socket = nil
        pcm = TranscriptionPCM()
    }

    private static let update = #"""
    {"type":"session.update","session":{"type":"transcription","audio":{"input":{
        "format":{"type":"audio/pcm","rate":24000},
        "transcription":{"model":"\#(modelID)"},
        "turn_detection":null
    }}}}
    """#
}

/// Integrate overlapping input samples over each 24 kHz output interval.
/// Integer phase preserves fractional boundaries across chunks, including 44.1 kHz.
struct TranscriptionPCM {
    private var sourceRate: UInt32?
    private var frames = 0
    private var phase = 0
    private var sum = 0

    mutating func convert(_ bytes: Data, rate: UInt32) throws -> Data {
        guard (8_000...192_000).contains(rate), sourceRate == nil || sourceRate == rate,
              bytes.count.isMultiple(of: 2), bytes.count <= Int(rate) * 2,
              frames + bytes.count / 2 <= Int(rate) * 45 else { throw ComposerFailure.paused }
        guard !bytes.isEmpty else { return Data() }
        sourceRate = rate
        frames += bytes.count / 2
        if rate == 24_000 { return bytes }
        let width = Int(rate)
        var output = Data(capacity: (phase + bytes.count / 2 * 24_000) / width * 2)
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for offset in stride(from: 0, to: raw.count, by: 2) {
                let sample = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                var remaining = 24_000
                while remaining > 0 {
                    let weight = min(width - phase, remaining)
                    sum += sample * weight
                    phase += weight
                    remaining -= weight
                    if phase == width {
                        let value = sum / width
                        output.append(UInt8(truncatingIfNeeded: value))
                        output.append(UInt8(truncatingIfNeeded: value >> 8))
                        phase = 0
                        sum = 0
                    }
                }
            }
        }
        return output
    }
}

protocol TranscriptionSocket: Sendable {
    func start()
    func send(_ text: String) async throws
    func receive() async throws -> Data
    /// Idempotent. Must also unblock any pending network operation.
    func close()
}

private final class TranscriptionWebSocket: TranscriptionSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(key: String) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 90
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 262_144
    }

    func start() { task.resume() }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .string(let text): return Data(text.utf8)
        case .data(let data): return data
        @unknown default: throw ComposerFailure.transcript
        }
    }
    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}

private struct TranscriptionEvent: Decodable {
    struct Details: Decodable {
        let code: String?
        let type: String?
    }
    let error: Details?
    let type: String
    let item_id: String?
    let content_index: Int?
    let transcript: String?
    let delta: String?
    var failure: ComposerFailure {
        let kind = ComposerFailure.fromAPI(code:error?.code,type:error?.type,defaultingTo:.transcript)
        return kind == .unsupported || kind == .model ? .voiceUnsupported : kind
    }
}

private extension TranscriptionSocket {
    // Cancellation must break an outstanding receive, including the reader awaited by finish().
    func bounded<T: Sendable>(_ timeout: Duration, operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await operation()
                } onCancel: { self.close() }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ComposerFailure.network
            }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    func event() async throws -> TranscriptionEvent {
        try Task.checkCancellation()
        let data = try await receive()
        guard data.count <= 262_144,
              let event = try? JSONDecoder().decode(TranscriptionEvent.self, from: data) else { throw ComposerFailure.transcript }
        if event.type == "error" { throw event.failure }
        return event
    }

    func expect(_ type: String) async throws {
        for _ in 0..<8 {
            let event = try await event()
            if event.type == type { return }
            guard event.type == "rate_limits.updated" else { throw ComposerFailure.voiceUnsupported }
        }
        throw ComposerFailure.voiceUnsupported
    }

    func transcript(preview: @Sendable (String) async throws -> Void) async throws -> String {
        // One fresh connection per utterance. A live delta may arrive before
        // commit. Never combine different item IDs or promote a delta to final.
        var previewID: String?
        var partial = ""
        var committed: String?
        // Completion may precede its acknowledgement. Never return an unrelated item.
        var finals: [String: String] = [:]
        var failed: [String: ComposerFailure] = [:]
        for _ in 0..<4096 {
            let message = try await event()
            switch message.type {
            case "conversation.item.input_audio_transcription.delta":
                guard message.content_index == 0, let id = message.item_id,
                      (1...256).contains(id.utf8.count), finals[id] == nil, failed[id] == nil,
                      committed == nil || committed == id,
                      let delta = message.delta, !delta.isEmpty else { continue }
                if previewID != id {
                    guard previewID == nil || committed == id else { continue }
                    previewID = id
                    partial = ""
                }
                guard partial.utf8.count + delta.utf8.count <= 65_536 else { throw ComposerFailure.transcript }
                partial += delta
                try await preview(partial)
                continue
            case "input_audio_buffer.committed":
                guard let id = message.item_id, (1...256).contains(id.utf8.count),
                      committed == nil || committed == id else { throw ComposerFailure.transcript }
                committed = id
            case "conversation.item.input_audio_transcription.completed":
                if let id = message.item_id, let committed, id != committed { continue }
                guard message.content_index == 0, let id = message.item_id, (1...256).contains(id.utf8.count),
                      let text = message.transcript, text.utf8.count <= 65_536 else { throw ComposerFailure.transcript }
                let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let existing = finals[id] {
                    guard existing == final else { throw ComposerFailure.transcript }
                    continue
                }
                guard finals.count < 4 else { throw ComposerFailure.transcript }
                finals[id] = final
            case "conversation.item.input_audio_transcription.failed":
                guard let id = message.item_id, (1...256).contains(id.utf8.count), failed.count < 4 else { throw message.failure }
                failed[id] = message.failure
            default:
                continue
            }
            if let committed,let error = failed[committed] { throw error }
            if let committed, let text = finals[committed] {
                guard !text.isEmpty else { throw ComposerFailure.noSpeech }
                return text
            }
        }
        throw ComposerFailure.transcript
    }
}
