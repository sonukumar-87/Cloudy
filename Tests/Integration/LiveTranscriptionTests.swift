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
    private let changes: AsyncStream<Void>.Continuation?
    private let commitSignal = AsyncStream<Void>.makeStream()
    var commits: AsyncStream<Void> { commitSignal.stream }
    var sent: [String] { log.withLock { $0 } }
    var closed: Bool { ended.withLock { $0 } }

    init(_ replies: [String] = [], changes: AsyncStream<Void>.Continuation? = nil) {
        self.replies = replies
        self.changes = changes
    }

    func start() { emit(#"{"type":"session.created"}"#) }
    func emit(_ text: String) { incoming.continuation.yield(Data(text.utf8)) }

    func send(_ text: String) async throws {
        log.withLock { $0.append(text) }
        changes?.yield(())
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
        changes?.yield(())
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

    @Test func duplicateEventsCannotRepeatAFinal() async throws {
        for replies in [[final, final, ack], [ack, ack, final]] {
            let peer = TranscriptionFixture(replies)
            let live = LiveTranscription(socket: peer)
            try await live.append(silence, rate: 24_000)
            let text = try await live.finish()
            #expect(text == "Open Amazon.")
            await #expect(throws: CancellationError.self) { try await live.finish() }
            #expect(peer.sent.count == 3)
        }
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

    @MainActor @Test func timeoutDiscardsPartialText() async throws {
        let peer = TranscriptionFixture([ack,
            #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"turn","content_index":0,"delta":"Partial"}"#
        ])
        // The short deadline targets a missing final after a successful
        // handshake. Setup still runs all of the normal consent checks.
        var previews: [String] = []
        let live = LiveTranscription(socket: peer, provisional: { previews.append($0) })
        try await live.append(silence, rate: 24_000)
        await #expect(throws: ComposerFailure.network) { try await live.finish(timeout: .milliseconds(250)) }
        #expect(peer.sent.filter { $0.contains("input_audio_buffer.commit") }.count == 1)
        #expect(previews == ["Partial"])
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

#if SWIFT_PACKAGE
@testable import DesktopAssistant

import AVFoundation

/// Closed in-memory transport. The optional public fixture never leaves the process.
@MainActor struct CloudLiveCaptionTests {
    // Swift Testing creates a fresh suite value per case. Buffer a wake-up
    // across subscription races, and always check the actual peer state.
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private func makePeer() -> TranscriptionFixture {
        TranscriptionFixture(changes: changes.continuation)
    }

    // Prepare the ring outside the actor that runs every client's consent
    // checks. Only advance() hands the samples to the active turn.
    @concurrent nonisolated private static func bufferedSilence(_ count: Int) async -> CaptionAudio {
        var audio = CaptionAudio()
        audio.append([Int16](repeating: 0, count: count))
        return audio
    }

    @MainActor private final class Permit {
        var value = true
    }

    private func make(_ peers: [TranscriptionFixture], _ permit: Permit = Permit()) -> CloudLiveCaption {
        var remaining = peers[...]
        return CloudLiveCaption(allowed: { permit.value }) { allowed, provisional in
            LiveTranscription(socket: remaining.removeFirst(), timeout: .seconds(3),
                              allowed: allowed, provisional: provisional)
        }
    }

    private func wait(at location: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
        guard !ready() else { return }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        let timeout = Task { [changes] in
            try await Task.sleep(until: limit, clock: .continuous)
            changes.continuation.yield(())
        }
        defer { timeout.cancel() }
        for await _ in changes.stream {
            if ready() { return }
            if ContinuousClock.now >= limit { break }
        }
        try Task.checkCancellation()
        try #require(ready(), sourceLocation: location)
    }

    private func complete(_ peer: TranscriptionFixture, _ text: String) {
        peer.emit(#"{"type":"input_audio_buffer.committed","item_id":"turn"}"#)
        peer.emit(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"turn","content_index":0,"transcript":"\#(text)"}"#)
    }

    @Test func onsetAndQuietAreSentOnceAndFinalReplacesPreview() async throws {
        let peer = makePeer()
        let cloud = make([peer])
        var audio = await Self.bufferedSilence(1_280)
        var captions: [String] = []
        cloud.output = { [changes] words, final, _, end in
            captions.append("\(final) \(end) \(words)")
            changes.continuation.yield(())
        }
        cloud.begin(320)
        cloud.advance(&audio, signalEnd: 1_280)
        cloud.advance(&audio, signalEnd: 1_280)
        try await wait { peer.sent.count == 2 }
        peer.emit(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"turn","content_index":0,"delta":"Open"}"#)
        peer.emit(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"other","content_index":0,"delta":"Ignore"}"#)
        peer.emit(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"turn","content_index":0,"delta":" App"}"#)
        try await wait { captions.count == 2 }
        audio.append([Int16](repeating: 0, count: 800))
        cloud.advance(&audio, signalEnd: 1_280, final: true)
        cloud.advance(&audio, signalEnd: 1_280, final: true)
        try await wait { peer.sent.count == 4 }
        complete(peer, "Open Amazon.")
        try await cloud.drain()
        try await cloud.drain()
        #expect(captions == ["false 1280 Open", "false 1280 Open App", "true 1280 Open Amazon."])
        let sizes = try peer.sent.compactMap { line -> Int? in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            guard let audio = object?["audio"] as? String else { return nil }
            return Data(base64Encoded: audio)?.count
        }
        #expect(sizes == [960 * 3, 800 * 3])
        #expect(peer.sent.filter { $0.contains("input_audio_buffer.commit") }.count == 1)
        #expect(peer.closed)
    }

    @concurrent nonisolated private static func publicPackets() async throws -> [[Int16]] {
        let folder=URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let url=folder.appendingPathComponent(".build/voice-control/office/libri-test/1089-134691-0000.flac")
        let file=try AVAudioFile(forReading:url)
        let sample=try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:9600))
        try file.read(into:sample)
        let channel=try #require(sample.floatChannelData?[0])
        try #require(sample.frameLength==9600 && sample.format.sampleRate==16000)
        return (0..<3).map { n in
            (n*3200..<(n+1)*3200).map { Int16(clamping:Int(channel[$0]*32767)) }
        }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["CLOUDY_PUBLIC_VOICE_FIXTURE"]=="1"))
    func missingHostedClauseKeepsItsPlaceAndPauseBoundary() async throws {
        let packets=try await Self.publicPackets()
        // Force all six server arrival orders. The script is the same for
        // each pass. No ASR accuracy claim can be made from these replies.
        for order in [[0,1,2],[0,2,1],[1,0,2],[1,2,0],[2,0,1],[2,1,0]] {
            let peers=[makePeer(),makePeer(),makePeer()]
            let cloud=make(peers)
            var audio=CaptionAudio()
            var cuts=[Int]()
            var seen=[String]()
            cloud.output={word,final,_,end in
                if final {cuts.append(end);seen.append(word)}
            }
            cloud.empty={end in cuts.append(end);seen.append("missing")}
            for packet in packets {
                cloud.begin(audio.end)
                audio.append(packet)
                cloud.advance(&audio,signalEnd:audio.end-400,final:true)
            }
            try await wait {peers.allSatisfy{$0.sent.count==3}}
            for n in order {
                complete(peers[n],["Draft the","","Friday"][n])
                try await wait {peers[n].closed}
            }
            try await cloud.drain()
            #expect(cuts==[2800,6400,9200])
            #expect(seen==["Draft the","missing","Friday"])
            cloud.stop()
        }
    }

    @Test func outOfOrderFinalsSurviveDiscardingLaterNoise() async throws {
        let first = makePeer(), second = makePeer(), noise = makePeer()
        let cloud = make([first, second, noise])
        var audio = await Self.bufferedSilence(3_200)
        var results: [String] = []
        cloud.output = { words, final, _, end in if final { results.append("\(end) \(words)") } }
        cloud.begin(0)
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        cloud.begin(audio.end)
        audio.append([Int16](repeating: 0, count: 3_200))
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        try await wait { first.sent.count == 3 && second.sent.count == 3 }
        complete(second, "Second")
        try await wait { second.closed }
        #expect(results.isEmpty)
        cloud.begin(audio.end)
        audio.append([Int16](repeating: 0, count: 960))
        cloud.advance(&audio, signalEnd: audio.end)
        try await wait { noise.sent.count == 2 }
        cloud.discard(through: audio.end)
        try await wait { noise.closed }
        complete(first, "First")
        try await cloud.drain()
        #expect(results == ["3200 First", "6400 Second"])
        #expect(!noise.sent.contains { $0.contains("input_audio_buffer.commit") })
    }

    @Test func stopCurrentReleasesCommittedAndOpenTurnsBeforeNextRequest() async throws {
        let old = makePeer(), partial = makePeer(), next = makePeer()
        let cloud = make([old, partial, next])
        defer { cloud.stop() }
        var results = [String]()
        cloud.output = { words, final, _, _ in if final { results.append(words) } }
        cloud.failure = { _ in Issue.record("A retired request failed the new turn") }
        var audio = await Self.bufferedSilence(3_200)
        cloud.begin(0)
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        cloud.begin(audio.end)
        audio.append([Int16](repeating: 0, count: 3_200))
        cloud.advance(&audio, signalEnd: audio.end)
        try await wait { old.sent.count == 3 && partial.sent.count == 2 }
        cloud.retireSpeech(through: audio.end)
        cloud.begin(audio.end)
        audio.append([Int16](repeating: 0, count: 3_200))
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        try await wait { old.closed && partial.closed && next.sent.count == 3 }
        complete(old, "Discarded")
        complete(next, "New request")
        try await cloud.drain()
        #expect(results == ["New request"])
    }

    @Test func revocationWhileAwaitingFinalRetiresEveryTurn() async throws {
        let peer = makePeer(), permit = Permit()
        let cloud = make([peer], permit)
        var audio = await Self.bufferedSilence(3_200)
        var failed = 0
        cloud.failure = { [changes] _ in
            failed += 1
            changes.continuation.yield(())
        }
        cloud.output = { _, _, _, _ in Issue.record("Delivered a result after revocation") }
        cloud.begin(0)
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        try await wait { peer.sent.count == 3 }
        permit.value = false
        complete(peer, "Late result")
        await #expect(throws: CancellationError.self) { try await cloud.drain() }
        try await wait { failed == 1 && peer.closed }
        #expect(failed == 1)
    }

    @Test func stopAndCancelledDrainSuppressLateResults() async throws {
        let peer = makePeer()
        let cloud = make([peer])
        var audio = await Self.bufferedSilence(3_200)
        cloud.output = { _, _, _, _ in Issue.record("A cancelled turn escaped") }
        cloud.failure = { _ in Issue.record("Cancellation was reported as a service error") }
        cloud.begin(0)
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        try await wait { peer.sent.count == 3 }
        let waiting = Task { try await cloud.drain() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        try await wait { peer.closed }
        cloud.stop()
        complete(peer, "Late")
        #expect(peer.closed)
    }

    @Test func deniedAtOnsetCreatesNoTransport() async throws {
        let permit = Permit()
        permit.value = false
        let cloud = make([], permit)
        cloud.begin(0)
        await #expect(throws: CancellationError.self) { try await cloud.drain() }
    }

    @Test func revocationDuringSetupBlocksTheFirstAudioSend() async throws {
        let peer = TranscriptionFixture()
        let live = LiveTranscription(socket: peer, allowed: { peer.sent.isEmpty })
        await #expect(throws: CancellationError.self) {
            try await live.append(Data(count: 3_200), rate: 16_000)
        }
        #expect(peer.closed)
        #expect(peer.sent.count == 1)
        #expect(peer.sent.first?.contains("session.update") == true)
    }

    @Test func expiredOnsetNeverSendsATruncatedCommand() async throws {
        let peer = TranscriptionFixture()
        let cloud = make([peer])
        var audio = await Self.bufferedSilence(VoiceExcerpt.rate * 14 + 1)
        cloud.begin(0)
        cloud.advance(&audio, signalEnd: audio.end, final: true)
        await #expect(throws: ComposerFailure.paused) { try await cloud.drain() }
        #expect(peer.sent.isEmpty)
    }

    @Test func permissionMustStillHoldBeforeAppendAndCommit() async throws {
        for final in [false, true] {
            let peer = TranscriptionFixture(), permit = Permit()
            let live = LiveTranscription(socket: peer, allowed: { permit.value })
            try await live.append(Data(count: 3_200), rate: 16_000)
            permit.value = false
            if final {
                await #expect(throws: CancellationError.self) { try await live.finish() }
            } else {
                await #expect(throws: CancellationError.self) {
                    try await live.append(Data(count: 640), rate: 16_000)
                }
            }
            #expect(peer.closed)
            #expect(peer.sent.count == 2)
        }
    }
}
#endif
