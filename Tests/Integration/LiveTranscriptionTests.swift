import Foundation
import Synchronization
import Testing
@testable import AssistantCore

/// An in-memory peer. It releases events only after the corresponding client message.
private final class TranscriptionFixture: TranscriptionSocket {
    private let incoming = AsyncStream<Data>.makeStream()
    private let log = Mutex<[String]>([])
    private let ended = Mutex(false)
    private let replies: [String]
    private let commitSignal = AsyncStream<Void>.makeStream()
    var commits: AsyncStream<Void> { commitSignal.stream }
    var sent: [String] { log.withLock { $0 } }
    var closed: Bool { ended.withLock { $0 } }

    init(_ replies: [String] = []) { self.replies = replies }

    func start() { emit(#"{"type":"session.created"}"#) }
    private func emit(_ text: String) { incoming.continuation.yield(Data(text.utf8)) }

    func send(_ text: String) async throws {
        log.withLock { $0.append(text) }
        if text.contains("session.update") {
            emit(#"{"type":"session.updated"}"#)
        } else if text.contains("input_audio_buffer.commit") {
            commitSignal.continuation.yield(())
            for reply in replies { emit(reply) }
        }
    }

    func receive() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw CancellationError() }
        return data
    }

    func close() {
        ended.withLock { $0 = true }
        incoming.continuation.finish()
        commitSignal.continuation.finish()
    }
}

struct LiveTranscriptionTests {
    private let silence = Data(repeating: 0, count: 4_800)
    private let ack = #"{"type":"input_audio_buffer.committed","item_id":"turn"}"#
    private let final = #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"turn","content_index":0,"transcript":"  Open Amazon. \n"}"#

    @Test func manualTurnUsesOnlyTheMatchingFinal() async throws {
        let peer = TranscriptionFixture([
            #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"turn","content_index":0,"delta":"Open"}"#,
            ack,
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"other","content_index":0,"transcript":"Ignore"}"#,
            final
        ])
        let live = LiveTranscription(socket: peer)
        try await live.append(silence, rate: 24_000)
        try await live.append(Data([0x34, 0x12]), rate: 24_000)
        #expect(peer.sent.count == 3)
        let result = try await live.finish()
        #expect(result == "Open Amazon.")
        #expect(peer.closed)
        let events = try peer.sent.map { line in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
            return try #require(object as? [String: Any])
        }
        try #require(events.count == 4)
        #expect(events.compactMap { $0["type"] as? String } == [
            "session.update", "input_audio_buffer.append", "input_audio_buffer.append", "input_audio_buffer.commit"
        ])
        let session = try #require(events[0]["session"] as? [String: Any])
        #expect(session["type"] as? String == "transcription")
        let audio = try #require(session["audio"] as? [String: Any])
        let input = try #require(audio["input"] as? [String: Any])
        let format = try #require(input["format"] as? [String: Any])
        #expect(format["type"] as? String == "audio/pcm")
        #expect(format["rate"] as? Int == 24_000)
        #expect(input["turn_detection"] is NSNull)
        #expect((input["transcription"] as? [String: String])?["model"] == "gpt-live-transcribe")
        #expect(events[1]["audio"] as? String == silence.base64EncodedString())
        #expect(events[2]["audio"] as? String == Data([0x34, 0x12]).base64EncodedString())
        await #expect(throws: CancellationError.self) { try await live.finish() }
        #expect(peer.sent.count == 4)
    }

    @Test func earlyCompletionStillNeedsItsAcknowledgement() async throws {
        let peer = TranscriptionFixture([final, ack])
        let live = LiveTranscription(socket: peer)
        try await live.append(Data(repeating: 0, count: 9_600), rate: 48_000)
        let text = try await live.finish()
        #expect(text == "Open Amazon.")
        try #require(peer.sent.count == 3)
        #expect(peer.sent[1].contains(silence.base64EncodedString()))
    }

    @Test func splitPCMIsContinuousAndLittleEndian() throws {
        var converter = TranscriptionPCM()
        let first = try converter.convert(Data([0x00, 0x80]), rate: 48_000)
        #expect(first.isEmpty)
        let rest = try converter.convert(Data([0x00, 0x00, 0x34, 0x12, 0x36, 0x12]), rate: 48_000)
        #expect(rest == Data([0x00, 0xc0, 0x35, 0x12]))
    }

    @Test(arguments: [UInt32(8_000), 16_000, 24_000, 44_100, 48_000, 96_000, 192_000])
    func arbitraryPacketBoundariesPreserveWaveformAndDuration(_ rate: UInt32) throws {
        let input = Data((0..<(Int(rate) / 5)).map { UInt8(truncatingIfNeeded: $0 * 13) })
        var whole = TranscriptionPCM()
        let expected = try whole.convert(input, rate: rate)
        #expect(expected.count == 4_800)
        var split = TranscriptionPCM()
        var result = Data()
        for start in stride(from: 0, to: input.count, by: 202) {
            let end = min(start + 202, input.count)
            result.append(try split.convert(input[start..<end], rate: rate))
        }
        #expect(result == expected)
        if rate == 24_000 { #expect(result == input) }
    }

    @Test func malformedAudioAndRecordingLimits() throws {
        var pcm = TranscriptionPCM()
        #expect(throws: ComposerFailure.self) { try pcm.convert(Data([1]), rate: 24_000) }
        #expect(throws: ComposerFailure.self) { try pcm.convert(silence, rate: 0) }
        #expect(throws: ComposerFailure.self) { try pcm.convert(silence, rate: 192_001) }
        #expect(throws: ComposerFailure.self) { try pcm.convert(Data(count: 48_002), rate: 24_000) }
        let second = Data(count: 48_000)
        for _ in 0..<45 { _ = try pcm.convert(second, rate: 24_000) }
        #expect(throws: ComposerFailure.self) { try pcm.convert(Data(count: 2), rate: 24_000) }
        #expect(throws: ComposerFailure.self) { try pcm.convert(Data(count: 2), rate: 48_000) }
    }

    @Test(arguments: [
        "invalid JSON",
        #"{"type":"error","error":{"message":"fixture"}}"#,
        #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"turn","content_index":0}"#,
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"turn","content_index":0,"transcript":"  "}"#,
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"turn","content_index":1,"transcript":"Wrong part"}"#
    ])
    func invalidFinalClosesConnection(_ reply: String) async throws {
        let peer = TranscriptionFixture([ack, reply])
        let live = LiveTranscription(socket: peer)
        try await live.append(silence, rate: 24_000)
        await #expect(throws: ComposerFailure.self) { try await live.finish() }
        #expect(peer.closed)
    }

    @Test func emptyTurnNeverConnects() async throws {
        let peer = TranscriptionFixture()
        let live = LiveTranscription(socket: peer)
        try await live.append(Data(), rate: 24_000)
        await #expect(throws: ComposerFailure.self) { try await live.finish() }
        #expect(peer.sent.isEmpty)
    }

    @Test func cancellingDuringCaptureNeverCommits() async throws {
        let peer = TranscriptionFixture()
        let live = LiveTranscription(socket: peer)
        try await live.append(silence, rate: 24_000)
        await live.cancel()
        await #expect(throws: CancellationError.self) { try await live.finish() }
        #expect(peer.closed)
        #expect(peer.sent.count == 2)
        #expect(!peer.sent.contains { $0.contains("input_audio_buffer.commit") })
    }

    @Test func timeoutDiscardsPartialText() async throws {
        let peer = TranscriptionFixture([ack,
            #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"turn","content_index":0,"delta":"Partial"}"#
        ])
        let live = LiveTranscription(socket: peer, timeout: .milliseconds(250))
        try await live.append(silence, rate: 24_000)
        await #expect(throws: ComposerFailure.self) { try await live.finish() }
        #expect(peer.closed)
    }

    @Test func cancelUnblocksFinishAndPreventsReuse() async throws {
        let peer = TranscriptionFixture()
        let live = LiveTranscription(socket: peer)
        try await live.append(silence, rate: 24_000)
        let pending = Task { try await live.finish() }
        for await _ in peer.commits { break }
        await live.cancel()
        await live.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        await #expect(throws: CancellationError.self) { try await live.append(Data(count: 2), rate: 24_000) }
        #expect(peer.closed)
    }
}
