#if SWIFT_PACKAGE
import CoreMedia
import Foundation
import Speech
import Testing
@testable import DesktopAssistant

@MainActor struct VoiceBoundaryStressTests {
    // Advance the sample clock with zeros. Supply detector decisions and Apple
    // callbacks directly, without starting capture, an analyzer or a composer.
    @MainActor private final class Input {
        let voice = VoiceSession()
        var decoder = VoiceCaption(engine: .apple)
        var events = [String]()
        var turns = [Int]()

        init() throws {
            voice.personalSpeech = { _ in false }
            voice.onWords = { [weak self] turn, words in
                self?.turns.append(turn)
                self?.events.append(words)
            }
            voice.onEmptyResult = { [weak self] in self?.events.append("miss") }
            let bound = voice.bindDecoder(decoder)
            try #require(bound)
        }

        @discardableResult func advance(_ count: Int, signal: Bool = true) -> Range<Int> {
            let span = decoder.feed(Data(count: count * 2), rate: 16000)
            voice.observeSpeech(signal, samples: span) {
                self.decoder.recordPause(signalEnd: self.voice.activity.signalEnd)
            }
            return span
        }

        func pause() {
            advance(voice.activity.untilPause, signal: false)
            #expect(voice.activity.idle)
        }

        func timing(_ span: Range<Int>) -> CMTimeRange {
            .init(start: .init(value: Int64(span.lowerBound), timescale: 16000),
                  duration: .init(value: Int64(span.count), timescale: 16000))
        }

        func emit(_ words: String, _ span: Range<Int>, final: Bool = true) {
            decoder.emit(AttributedString(words), range: timing(span), final: final)
        }

        @discardableResult func command(_ words: String) -> Range<Int> {
            let span = advance(4800)
            pause()
            emit(words, span)
            return span
        }
    }

    @Test(arguments: [32, 33])
    func rejectedOnsetWithLatePaddingStaysRejected(count: Int) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        var firstCut = 0
        for index in 0..<count {
            input.advance(1600) // 100 ms, below the 120 ms minimum
            input.pause()
            if index == 0 { firstCut = input.voice.activity.submitted }
            input.advance(640, signal: false) // keep the discarded intervals disjoint
        }
        // The extra 10 ms is entirely silent. No word has fresh timing.
        input.emit("Open Mail", 0..<(firstCut + 160))
        input.command("Open Notes")
        await input.voice.waitForCaptions()
        #expect(input.events == ["Open Notes"])
        #expect(input.turns == [count + 1])
    }

    @Test(arguments: [31, 32], [false, true])
    func previewOnlyMiddleSurvivesPauseEviction(laterPauses: Int, held: Bool) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        input.voice.explicitlyAddressed = held
        let first = held ? "Open Notes" : "Open"
        input.command(first)
        let middle = input.advance(4800)
        input.emit("Actually wait", middle, final: false)
        input.pause()
        await input.voice.waitForCaptions()
        try #require(input.events == [first])

        // Only the middle has a draft. The analyzer falls behind while
        // detector pauses continue. The last of these carries the next final.
        var last = middle
        for _ in 0..<laterPauses {
            last = input.advance(3200)
            input.pause()
        }
        input.emit("Open Mail", last)
        let complete = held && input.decoder.retireApple(through: input.voice.activity.submitted)
        await input.voice.waitForCaptions()
        if held {
            // Either a failed drain or an explicit miss rejects a broken hold.
            #expect(!complete || input.events.contains("miss"))
        } else {
            #expect(input.events == ["Open", "miss", "Open Mail"])
        }
    }

    @Test(arguments: [false, true])
    func discardedWordsCannotReturnThroughUnusableTiming(future: Bool) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        let rejected = input.advance(1600)
        input.pause()
        let current = input.advance(4800)
        var stale = AttributedString("Stop")
        stale.audioTimeRange = input.timing(rejected)
        let ahead = input.voice.activity.submitted + 16000
        let range = future ? input.timing(ahead..<(ahead + 1600)) : CMTimeRange.invalid
        // Even when the outer range is unusable, this word carries explicit
        // timing inside a discarded clip. It cannot own the current turn.
        var holds = [Bool]()
        input.voice.holdChanged = { holds.append($0) }
        input.decoder.emit(stale, range: range, final: false)
        await input.voice.waitForCaptions()
        input.decoder.emit(stale, range: range, final: true)
        input.pause()
        input.emit("Open Notes", current)
        await input.voice.waitForCaptions()
        #expect(holds.isEmpty)
        #expect(input.events == ["Open Notes"])
        #expect(input.turns == [2])
    }

    @Test(arguments: [false, true])
    func freshWordCannotAuthorizeARetiredTail(manualStop: Bool) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        let old = input.advance(1600)
        if manualStop { input.voice.retirePendingSpeech() }
        else { input.pause() }
        let fresh = input.advance(4800)
        input.pause()
        var prefix = AttributedString("Type ")
        var current = AttributedString("Open Notes")
        var tail = AttributedString(" and open Mail")
        prefix.audioTimeRange = input.timing(old)
        current.audioTimeRange = input.timing(fresh)
        tail.audioTimeRange = input.timing(old)
        // The first fresh run is valid, but the last run points back into
        // the rejected clip. A clean correction follows at the same end.
        input.decoder.emit(prefix + current + tail,
                           range: input.timing(old.lowerBound..<fresh.upperBound), final: true)
        input.emit("Open Notes", fresh)
        await input.voice.waitForCaptions()
        #expect(input.events == ["Open Notes"])
    }

    @Test(arguments: [false, true])
    func freshTimedWordsRecoverFromMissingOrPaddedOuterRange(padded: Bool) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        input.advance(1600)
        input.pause()
        let current = input.advance(4800)
        input.pause()
        let split = current.lowerBound + 2400
        var verb = AttributedString("Open")
        var target = AttributedString("Notes")
        verb.audioTimeRange = input.timing(current.lowerBound..<split)
        target.audioTimeRange = input.timing(split..<current.upperBound)
        let end = input.voice.activity.submitted
        let outer = padded ? input.timing(current.lowerBound..<(end + 160)) : CMTimeRange.invalid
        input.decoder.emit(verb + AttributedString(" ") + target, range: outer, final: true)
        await input.voice.waitForCaptions()
        try #require(input.events == ["Open Notes"] && input.turns == [2])
        // A corrected envelope for the same words is a duplicate. A new
        // utterance with exactly the same words must still get its own turn.
        input.emit("Open Notes", current)
        input.emit("Stop", (end + 160)..<(end + 320))
        input.command("Open Notes")
        await input.voice.waitForCaptions()
        #expect(input.events == ["Open Notes", "Open Notes"])
        #expect(input.turns == [2, 3])
    }

    @Test(arguments: [false, true])
    func expiredDraftAfterCompleteCommandOnlyInvalidatesTheHold(held: Bool) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        input.voice.explicitlyAddressed = held
        input.command("Open Notes")
        input.emit("Actually wait", input.advance(4800), final: false)
        input.pause()
        for _ in 0..<32 {
            input.advance(3200)
            input.pause()
        }
        // Key-up can be the first evidence that no later final is coming.
        if held {
            let complete = input.decoder.retireApple(through: input.voice.activity.submitted)
            #expect(!complete)
        } else {
            input.command("Open Calendar")
        }
        await input.voice.waitForCaptions()
        #expect(input.events == (held ? ["Open Notes"] : ["Open Notes", "Open Calendar"]))
    }

    @Test(arguments: [false, true])
    func terminalCallbackDuringAMissStopsTheSameAppleDelivery(replace: Bool) async throws {
        let input = try Input()
        defer { input.voice.stop() }
        for _ in 0..<40 {
            let span = input.command("Open Notes")
            input.emit("Stop", span, final: false)
            input.emit("Open Notes", span)
        }
        await input.voice.waitForCaptions()
        try #require(input.turns == Array(1...40))
        try #require(input.events == Array(repeating: "Open Notes", count: 40))

        input.command("Open")
        let middle = input.advance(4800)
        input.emit("Actually wait", middle, final: false)
        input.pause()
        await input.voice.waitForCaptions()
        let original = input.decoder
        let failed = original.failed, ready = original.ready, late = original.update
        let missing = try #require(original.appleMissing)
        var failures = 0, starts = 0, misses = 0
        input.voice.onDecoderFailure = { _ in failures += 1 }
        input.voice.onReady = { starts += 1 }
        input.voice.onEmptyResult = { [weak voice = input.voice] in
            misses += 1
            if replace { voice?.suspendInput() }
            else { failed() }
        }
        // The miss and the new final are in one native delivery. Its first
        // callback retires this decoder before the second can publish.
        let last = input.command("Open Mail")
        var resumed: Range<Int>?
        if replace {
            input.decoder = VoiceCaption(engine: .apple)
            let bound = input.voice.bindDecoder(input.decoder)
            try #require(bound)
            let span = input.advance(4800)
            resumed = span
            input.emit("Open Calendar", span, final: false)
            await input.voice.waitForCaptions()
        }
        // Keep the old callback source alive to exercise the identity checks.
        withExtendedLifetime(original) {
            ready()
            failed()
            missing(input.voice.activity.submitted)
            late("Stop", true, nil, last.upperBound)
        }
        await input.voice.waitForCaptions()
        #expect(failures == (replace ? 0 : 1) && starts == 0 && misses == 1)
        #expect(input.events.count == 41 && input.events.last == "Open")
        if let resumed {
            #expect(input.voice.activity.confirmed && input.voice.hasNewerPreview(than: 41))
            input.pause()
            input.emit("Open Calendar", resumed)
            await input.voice.waitForCaptions()
            #expect(input.events.count == 42 && input.events.last == "Open Calendar")
        }
        #expect(input.voice.activity.idle && !input.voice.hasNewerPreview(than: 0))
    }
}
#endif
