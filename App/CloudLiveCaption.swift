import AssistantCore
import Foundation

/// The caller supplies both the local VAD boundaries and the live consent
/// predicate. Each utterance gets a single, manually committed API session.
/// No retry, alternate recognizer, audio file or transcript history.
@MainActor final class CloudLiveCaption {
    typealias Consent = @MainActor @Sendable () -> Bool
    typealias Preview = @MainActor @Sendable (String) -> Void
    typealias Factory = @MainActor (@escaping Consent, @escaping Preview) -> LiveTranscription

    var output: (String, Bool, VoiceExcerpt?, Int) -> Void = { _, _, _, _ in }
    var empty: (Int) -> Void = { _ in }
    var failure: (String) -> Void = { _ in }

    @MainActor private final class Turn {
        let start: Int
        var copied: Int
        var sent: Int
        var voiceEnd: Int
        var excerptEnd: Int
        var excerpt: VoiceExcerpt?
        var preview: (words: String, excerpt: VoiceExcerpt?, end: Int)?
        var result: String?
        var sealed = false
        let packets = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(700))
        var worker: Task<Void, Never>?

        init(_ start: Int) {
            self.start = start
            copied = start
            sent = start
            voiceEnd = start
            excerptEnd = start
        }

        func cancel() {
            worker?.cancel()
            packets.continuation.finish()
        }

        deinit {
            worker?.cancel()
            packets.continuation.finish()
        }
    }

    private let allowed: Consent
    private let make: Factory
    private var turns: [Turn] = []
    private var active: Turn? { turns.last.flatMap { $0.sealed ? nil : $0 } }
    private var through = 0
    private var stopped = false
    private var error: (any Error)?

    convenience init(profile: UUID, allowed: @escaping @MainActor () -> Bool) {
        self.init(allowed: allowed) { permit, preview in
            LiveTranscription(profile: profile, allowed: permit, provisional: preview)
        }
    }

    // Tests inject a LiveTranscription backed entirely by an in-memory peer.
    init(allowed: @escaping Consent, make: @escaping Factory) {
        self.allowed = allowed
        self.make = make
    }

    func begin(_ sample: Int) {
        guard !stopped, sample >= through, active == nil, permitted() else { return }
        guard turns.count < 4 else { fail(ComposerFailure.tooLarge); return }
        let turn = Turn(sample)
        turns.append(turn)
        let live = make({ [weak self, weak turn] in
            guard let self, let turn, self.turns.contains(where: { $0 === turn }) else { return false }
            return self.permitted()
        }, { [weak self, weak turn] words in
            guard let self, let turn, self.active === turn, self.permitted() else { return }
            // A preceding commit can delay publication while this turn
            // keeps growing. Keep the words with their own speaker evidence.
            turn.preview = (words, turn.excerpt, turn.voiceEnd)
            self.publish()
        })
        let stream = turn.packets.stream
        turn.worker = Task { [weak self, weak turn] in
            do {
                for await bytes in stream {
                    try Task.checkCancellation()
                    try await live.append(bytes, rate: UInt32(VoiceExcerpt.rate))
                    turn?.sent += bytes.count / 2
                }
                try Task.checkCancellation()
                guard turn?.sealed == true else { throw CancellationError() }
                let text = try await live.finish()
                try Task.checkCancellation()
                if let turn { self?.complete(turn, text: text) }
            } catch {
                await live.cancel()
                guard let self, let turn, !Task.isCancelled,
                      self.turns.contains(where: { $0 === turn }) else { return }
                if (error as? ComposerFailure) == .noSpeech {
                    self.complete(turn, text: "")
                } else {
                    self.fail(error)
                }
            }
        }
    }

    func advance(_ audio: inout CaptionAudio, signalEnd: Int, final: Bool = false) {
        guard !stopped, !turns.isEmpty, permitted(), let turn = active else { return }
        let end = audio.end
        guard end >= turn.copied, end - turn.sent <= VoiceExcerpt.rate * 14,
              end - turn.start <= VoiceExcerpt.rate * 45 else {
            fail(ComposerFailure.paused)
            return
        }
        // Copy the onset backlog and each new suffix before excerpt(final:)
        // retires ring samples. The converter accepts at most one second per call.
        while turn.copied < end {
            let next = min(end, turn.copied + VoiceExcerpt.rate)
            guard let data = audio.pcm(turn.copied..<next),
                  data.count == (next - turn.copied) * 2,
                  case .enqueued = turn.packets.continuation.yield(data) else {
                fail(ComposerFailure.paused)
                return
            }
            turn.copied = next
        }
        turn.voiceEnd = max(turn.voiceEnd, min(signalEnd, end))
        let boundary = turn.voiceEnd > turn.start ? turn.voiceEnd : end
        // Keep preview identity work off the 20 ms cadence. The definitive
        // excerpt belongs to this utterance even if the reply arrives much later.
        if final || boundary - turn.excerptEnd >= VoiceExcerpt.rate / 5 {
            turn.excerpt = audio.excerpt(samples: turn.start..<boundary, final: final)
            turn.excerptEnd = boundary
        }
        guard final else { return }
        guard end > turn.start else {
            turns.removeLast()
            turn.cancel()
            return
        }
        through = end
        turn.voiceEnd = boundary
        turn.sealed = true
        turn.preview = nil
        turn.packets.continuation.finish()
    }

    func discard(through end: Int) {
        guard !stopped else { return }
        through = max(through, end)
        // A noise decision cannot cancel an earlier, already committed phrase.
        guard let turn = active, end > turn.start, end >= turn.copied else { return }
        turns.removeLast()
        turn.cancel()
    }

    // Stop current retires both committed requests still awaiting replies
    // and the open turn. Leave the session usable for the next onset.
    func retireSpeech(through end: Int) {
        guard !stopped else { return }
        through = max(through, end)
        let retired = turns.prefix { $0.start < end && $0.copied <= end }
        turns.removeFirst(retired.count)
        for turn in retired { turn.cancel() }
        // A retained successor may already have finished out of order.
        // Its worker will not call complete again to unblock the queue.
        if !retired.isEmpty { publish() }
    }

    private func complete(_ turn: Turn, text: String) {
        guard !stopped, turn.sealed, turn.result == nil,
              turns.contains(where: { $0 === turn }), permitted() else { return }
        turn.result = text
        publish()
    }

    private func publish() {
        // Connections may finish out of order. Retire before invoking code
        // that can synchronously stop the decoder or start another turn.
        while let turn = turns.first, let text = turn.result, permitted() {
            turns.removeFirst()
            // Silence has a position in the turn queue. Report its actual
            // pause cut, including the quiet tail, even if a later turn
            // completed first. Dropping it could join two separate requests.
            if text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                empty(turn.copied)
            } else {
                output(text, true, turn.excerpt, turn.voiceEnd)
            }
        }
        if let turn = active, turns.first === turn, let preview = turn.preview, permitted() {
            turn.preview = nil
            // Match the local decoder's one-second limit. An old preview
            // cannot shorten a later breath or hold the current action.
            if turn.voiceEnd - preview.end < VoiceExcerpt.rate,
               !preview.words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output(preview.words, false, preview.excerpt, preview.end)
            }
        }
    }

    func drain() async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            // The caller seals the last turn on key-up. Never infer a commit
            // just because a stream was cancelled or a device disappeared.
            guard active == nil else { throw ComposerFailure.paused }
            while let worker = turns.first?.worker {
                guard permitted() else { throw CancellationError() }
                await worker.value
                try Task.checkCancellation()
            }
            if let error { throw error }
            if stopped { throw CancellationError() }
        } onCancel: {
            Task { @MainActor [weak self] in self?.stop() }
        }
    }

    private func permitted() -> Bool {
        guard !stopped else { return false }
        guard allowed() else { fail(CancellationError()); return false }
        return true
    }

    private func fail(_ cause: any Error) {
        guard !stopped else { return }
        error = cause
        cancelAll()
        let reason: String
        if cause is CancellationError {
            reason = "Cloud transcription permission changed. Recording stopped."
        } else if let problem = cause as? ComposerFailure {
            reason = problem.localizedDescription
        } else {
            reason = "Cloud transcription stopped. Check your connection and API access."
        }
        // Failure may reset VoiceCaption.audio. Let any inout access finish first.
        Task { @MainActor [weak self] in self?.failure(reason) }
    }

    func stop() {
        cancelAll()
        empty = { _ in }
        output = { _, _, _, _ in }
        failure = { _ in }
    }

    private func cancelAll() {
        stopped = true
        for turn in turns { turn.cancel() }
        turns.removeAll()
    }
}
