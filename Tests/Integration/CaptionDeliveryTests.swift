#if SWIFT_PACKAGE
import Foundation
import Synchronization
import Testing
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct CaptionDeliveryTests {
    @Test(arguments: [false, true])
    func decoderRecoveryRequiresCurrentHostedConsent(allowed: Bool) throws {
        let session = VoiceSession()
        defer { session.stop() }
        var errors = 0, recoveries = 0
        session.onError = { _ in errors += 1 }
        session.onDecoderFailure = { _ in recoveries += 1 }
        let host = VoiceCaption.Hosted(profile: UUID(), allowed: { allowed })
        let caption = VoiceCaption(hosted: host, engine: .apple)
        try #require(session.bindDecoder(caption))
        let fail = caption.failed
        fail()
        fail()
        #expect(errors == (allowed ? 0 : 1))
        #expect(recoveries == (allowed ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func exhaustedLocalQueueDefersTeardown(replaceBeforeDelivery: Bool) async throws {
        let session = VoiceSession()
        defer { session.stop() }
        var errors = 0, shutdowns = 0, ready = 0
        session.onError = { _ in errors += 1 }
        session.onReady = { ready += 1 }
        let stream = LocalCaptionStream(decode: { _ in "" }, shutdown: { shutdowns += 1 })
        let caption = VoiceCaption(engine: .parakeet, injected: stream)
        session.attachDecoder(caption)
        try await stream.drain()

        // No actor hop while filling all twelve slots. The thirteenth cut
        // fails inside advance(&audio), before its caller can safely reset it.
        for sample in 0...12 {
            caption.beganSpeech(at: sample)
            _ = caption.feed(Data(count: 2), rate: 16_000)
            caption.finalizePause(signalEnd: sample + 1)
            #expect(shutdowns == (sample == 12 ? 1 : 0))
        }
        #expect(errors == 0)
        if replaceBeforeDelivery {
            session.suspendInput()
            let next = LocalCaptionStream(decode: { _ in "" })
            session.attachDecoder(VoiceCaption(engine: .parakeet, injected: next))
            try await next.drain()
        }
        do {
            try await stream.drain()
            Issue.record("An exhausted decoder must not report a successful drain")
        } catch is CancellationError {}
        #expect(shutdowns == 1)
        #expect(errors == (replaceBeforeDelivery ? 0 : 1))
        #expect(ready == (replaceBeforeDelivery ? 2 : 1))
    }

    @Test(arguments: [false, true])
    func heldRealtimeKeepsPausedWordsAcrossNoise(pausedAtRelease: Bool) async throws {
        let session = VoiceSession()
        defer { session.stop() }
        var peers = [CaptionPeer]()
        let host = VoiceCaption.Hosted(profile: UUID(), allowed: { true })
        let caption = VoiceCaption(hosted: host, engine: .apple, injectedLive: { allowed, preview in
            let peer = CaptionPeer(number: peers.count + 1)
            peers.append(peer)
            return LiveTranscription(socket: peer, allowed: allowed, provisional: preview)
        })
        session.start(sample: VoiceSample(rate: 16_000), prepared: caption, permitted: { true })
        var words = [String](), ends = [Int]()
        caption.update = { text, final, _, end in
            if final, let end { words.append(text); ends.append(end) }
        }

        // Only the sample clock advances. Detector decisions are explicit
        // and all three onsets precede the first chance to run a worker.
        func signal(_ count: Int) {
            let span = caption.feed(Data(count: count * 2), rate: 16_000)
            session.observeSpeech(true, samples: span) {}
        }
        let pause = Data(count: LiveSpeechGate.pauseSamples * 2)
        signal(3_200)
        session.consumeHeldPacket(pause, rate: 16_000)
        signal(960) // confirmed onset, too short for a speech cut
        session.consumeHeldPacket(pause, rate: 16_000)
        signal(3_200)
        let lastEnd = session.activity.signalEnd
        if pausedAtRelease { session.consumeHeldPacket(pause, rate: 16_000) }
        else { caption.recoverFinal(signalEnd: lastEnd) }
        var stops = 0
        try await session.drainHeldSpeech { stops += 1 }
        do {
            try await session.drainHeldSpeech { stops += 1 }
            Issue.record("A second release must not claim the same capture")
        } catch is CancellationError {}
        #expect(stops == 1)
        #expect(peers.map(\.commits) == [1, 0, 1])
        #expect(words == ["Turn 1", "Turn 3"])
        #expect(ends == [3_200, lastEnd])
    }

    @Test func heldWatchdogAllowsDecoderWorkAndDelivery() async throws {
        // Bind only. No recorder, recognizer or connection is started.
        let host = VoiceCaption.Hosted(profile: UUID(), allowed: { false })
        let cases: [(VoiceCaption, Duration)] = [
            (VoiceCaption(engine: .apple), .seconds(6)),
            (VoiceCaption(engine: .parakeet, injected: LocalCaptionStream(decode: { _ in "" })), .seconds(22)),
            (VoiceCaption(hosted: host, engine: .parakeet), .seconds(26))
        ]
        for (caption, expected) in cases {
            let session = VoiceSession()
            defer { session.stop() }
            try #require(session.bindDecoder(caption))
            var waits = [Duration]()
            let expired = await session.heldReleaseTimedOut { waits.append($0) }
            #expect(expired && waits == [expected])
        }
    }

    @Test(arguments: [false, true])
    func heldWatchdogAllowsColdStartAndCountsSplitProgress(loads: Bool) async {
        let session = VoiceSession()
        let startup = AsyncStream<Void>.makeStream()
        defer { startup.continuation.finish(); session.stop() }
        let stream = LocalCaptionStream(decode: { pcm in
            if pcm == nil {
                for await _ in startup.stream {}
                return ""
            }
            return "First part"
        })
        let caption = VoiceCaption(engine: .parakeet, injected: stream)
        session.explicitlyAddressed = true
        session.onWords = { _, _ in Issue.record("A split cannot complete a hold") }
        session.attachDecoder(caption)
        var waits = [Duration]()
        let expired = await session.heldReleaseTimedOut { budget in
            waits.append(budget)
            guard loads else { return }
            if waits.count == 1 {
                startup.continuation.finish()
                try await stream.drain()
            } else if waits.count == 2 {
                // A committed split can finish without a final or a retry.
                let span = caption.feed(Data(count: 16_000 * 21), rate: 16_000)
                session.observeSpeech(true, samples: span) {}
                caption.recoverFinal(signalEnd: span.upperBound)
                try await stream.drain()
            }
        }
        let expected: [Duration] = loads ? [.seconds(32), .seconds(22), .seconds(22)] : [.seconds(32)]
        #expect(expired && waits == expected)
    }

    @Test func heldWatchdogRespectsProgressAndInputReplacement() async throws {
        let session = VoiceSession()
        defer { session.stop() }
        let stream = LocalCaptionStream(decode: { _ in "" })
        try #require(session.bindDecoder(VoiceCaption(engine: .parakeet, injected: stream)))
        session.explicitlyAddressed = true
        var delivered = [String]()
        session.onWords = { _, words in delivered.append(words) }
        var waits = [Duration]()
        let expired = await session.heldReleaseTimedOut { budget in
            waits.append(budget)
            if waits.count == 1 {
                session.enqueueCaption("Open Notes", final: true, audio: nil)
                await session.waitForCaptions()
            } else {
                session.suspendInput()
                #expect(session.bindDecoder(VoiceCaption(engine: .apple)))
            }
        }
        #expect(waits == [.seconds(22), .seconds(22)])
        #expect(delivered == ["Open Notes"])
        #expect(!expired)
        let cancelled = await session.heldReleaseTimedOut { _ in throw CancellationError() }
        #expect(!cancelled)
    }

    @Test func heldMissCanReplaceInputDuringRelease() async throws {
        let session = VoiceSession()
        defer { session.stop() }
        let stream = LocalCaptionStream(decode: { _ in "" })
        let first = VoiceCaption(engine: .parakeet, injected: stream)
        first.prepare()
        try await stream.drain()
        let replacement = LocalCaptionStream(decode: { _ in "" })
        var misses = 0, ready = 0
        session.onEmptyResult = { [weak session] in
            misses += 1
            session?.suspendInput()
            session?.onReady = { ready += 1 }
            session?.attachDecoder(VoiceCaption(engine: .parakeet, injected: replacement))
        }
        session.start(sample: VoiceSample(rate: 16_000), prepared: first, permitted: { true })
        let span = first.feed(Data(count: 6_400), rate: 16_000)
        session.observeSpeech(true, samples: span) {}
        do {
            try await session.drainHeldSpeech {}
            Issue.record("Release reported success after its decoder was replaced")
        } catch is CancellationError {}
        try await replacement.drain()
        #expect(misses == 1)
        #expect(ready == 1)
    }

    @Test func expiringAppleCorrectionStillOwnsItsMissDuringTheNextPause() {
        let session = VoiceSession()
        defer { session.stop() }
        // Bind the real session callbacks without starting an Apple analyzer.
        let caption = VoiceCaption(engine: .parakeet, injected: LocalCaptionStream(decode: { _ in "" }))
        session.attachDecoder(caption)
        var misses = 0
        session.onEmptyResult = { misses += 1 }
        var turn = DictationTurn()
        _ = turn.receive("Open Notes instead", samples: 0..<14_400, final: false) { _, _ in true }
        _ = turn.receive("Open Notes", samples: 0..<12_000, final: true) { _, _ in true }
        let firstEnd = 14_400 + LiveSpeechGate.pauseSamples
        for i in 0...32 {
            let start = i * 32_000
            let voice = start + 14_400, end = start + firstEnd
            session.observeSpeech(true, samples: start..<voice) {}
            session.observeSpeech(false, samples: voice..<end) {
                var expired: Int?
                let segment = turn.pause(signalEnd: voice, through: end) { expired = $0 }
                #expect(segment == nil)
                if let expired { caption.empty(expired) }
            }
            #expect(misses == (i == 32 ? 1 : 0))
        }
        // A replay can no longer claim the evicted cut. The next cut remains.
        caption.empty(firstEnd)
        #expect(misses == 1)
        caption.empty(firstEnd + 32_000)
        #expect(misses == 2)
    }
}

/// A closed in-memory transport. Only a real commit can produce a result.
private final class CaptionPeer: TranscriptionSocket {
    private let incoming = AsyncStream<Data>.makeStream()
    private let count = Mutex(0)
    private let number: Int
    var commits: Int { count.withLock { $0 } }

    init(number: Int) { self.number = number }
    private func emit(_ message: String) { incoming.continuation.yield(Data(message.utf8)) }
    func start() { emit(#"{"type":"session.created"}"#) }
    func send(_ text: String) async throws {
        if text.contains("session.update") {
            emit(#"{"type":"session.updated"}"#)
        } else if text.contains("input_audio_buffer.commit") {
            count.withLock { $0 += 1 }
            emit(#"{"type":"input_audio_buffer.committed","item_id":"turn"}"#)
            emit(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"turn","content_index":0,"transcript":"Turn \#(number)"}"#)
        }
    }
    func receive() async throws -> Data {
        var iterator = incoming.stream.makeAsyncIterator()
        guard let data = await iterator.next() else { throw CancellationError() }
        return data
    }
    func close() { incoming.continuation.finish() }
}
#endif
