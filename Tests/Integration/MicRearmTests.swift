#if SWIFT_PACKAGE
import CoreMedia
import Foundation
import Speech
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct MicRearmTests {
    @MainActor private final class Input {
        let voice = VoiceSession()
        let decoder: VoiceCaption
        let session = ComposerSession()
        let store = SettingsStore(defaults: PlannerMemoryDefaults())
        var actions = [InstantCommand]()
        var finals = [String]()

        init(_ engine: LocalSpeechEngine) throws {
            decoder = VoiceCaption(engine: engine)
            for key in ["effectSound", "spokenStatus", "addressVoice"] { _ = store.set(key, "0") }
            session.injectedWorld = SimulatedDesktop()
            session.canRecord = { true }
            session.conversationNow = { [now = ContinuousClock.now] in now }
            session.runInstant = { [weak self] action in
                self?.actions.append(action)
                return .init("Done")
            }
            session.mode = .recording
            session.bindLiveVoice(voice, store: store, checkAccess: { _ in nil })
            voice.personalSpeech = { _ in false }
            voice.onWords = { [weak self] turn, words in
                guard let self else { return }
                finals.append(words)
                session.acceptLocalFinal(words, turn: turn, store: store, accepted: voice.acceptedDirective)
            }
            let bound = voice.bindDecoder(decoder)
            try #require(bound)
        }

        func drain() async {
            await voice.waitForCaptions()
            await session.waitForTask()
        }

        // Zero-filled buffers advance only Apple's sample clock. Supply the
        // detector decisions and timed results without starting an analyzer.
        func onset(_ samples: Int = 8000) -> Range<Int> {
            let range = decoder.feed(Data(count: samples * 2), rate: 16000)
            voice.observeSpeech(true, samples: range) {}
            return range
        }

        func pause() {
            let gap = decoder.feed(Data(count: voice.activity.untilPause * 2), rate: 16000)
            voice.observeSpeech(false, samples: gap) {
                self.decoder.finalizePause(signalEnd: self.voice.activity.signalEnd)
            }
            #expect(voice.activity.idle)
        }

        func result(_ text: String, _ samples: Range<Int>, final: Bool) {
            let range = CMTimeRange(start: CMTime(value: Int64(samples.lowerBound), timescale: 16000),
                                    duration: CMTime(value: Int64(samples.count), timescale: 16000))
            decoder.emit(AttributedString(text), range: range, final: final)
        }

        func appleFinal(_ words: String) async {
            let span = onset()
            pause()
            result(words, span, final: true)
            await drain()
        }
    }

    @Test(arguments: [0, 180])
    func softFourthCommandAfterThreeExactPauses(extraIdleMS: Int) async throws {
        let input = try Input(.parakeet)
        defer { input.session.unbindLiveVoice() }
        var levels = SpeechLevels(), cursor = 0, cuts = [Int]()
        func feed(_ rms: Double, ms: Int) {
            let limit = cursor + ms * VoiceExcerpt.rate / 1000
            while cursor < limit {
                let next = min(limit, cursor + input.voice.activity.windowSamples)
                let reading = levels.observe(rms, samples: next - cursor, activity: input.voice.activity)
                input.voice.observeSpeech(reading.signal, samples: cursor..<next,
                                          confirmedPrefix: levels.confirmedPrefix) { cuts.append(next) }
                cursor = next
            }
        }
        // No preliminary idle time. Each normal pause has 295 ms of stable
        // room readings, just short of three complete 100 ms noise bands.
        for words in ["Open a new tab", "Go to the previous tab", "Go to the next tab"] {
            feed(0.03, ms: 560)
            feed(0.001, ms: 295)
            try #require(cuts.last == cursor)
            input.decoder.update(words, true, nil, cursor)
            await input.drain()
        }
        try #require(input.actions == [.newTab, .previousTab, .nextTab])
        feed(0.001, ms: extraIdleMS)
        let start = cursor
        for _ in 0..<4 {
            feed(0.0022, ms: 40)
            feed(0.0019, ms: 40)
        }
        #expect(input.voice.activity.latestStart == start && input.voice.activity.speaking == 4)
        feed(0.001, ms: 295)
        try #require(cuts.count == 4 && cuts.last == cursor)
        input.decoder.update("Open a new tab", true, nil, cursor)
        await input.drain()
        #expect(input.actions == [.newTab, .previousTab, .nextTab, .newTab])
        #expect(input.session.mode == .recording && input.session.queuedSpeech.isEmpty)
    }

    @Test(arguments: [false, true])
    func discardedStopCannotHoldTheNextTurn(verifiedBeforePause: Bool) async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        await input.appleFinal("Open a new tab")
        await input.appleFinal("Go to the previous tab")
        try #require(input.actions == [.newTab, .previousTab])
        var holds = [Bool]()
        let changed = input.voice.holdChanged
        input.voice.holdChanged = { holds.append($0); changed($0) }
        let brief = input.onset(1600) // confirmed at 60 ms, discarded below 120 ms
        input.result("Stop", brief, final: false)
        if verifiedBeforePause {
            await input.drain()
            try #require(holds == [true])
        }
        input.pause()
        await input.drain()
        #expect(holds == (verifiedBeforePause ? [true, false] : []))
        #expect(!input.session.speaking && input.session.liveText.isEmpty)
        #expect(!input.voice.hasNewerPreview(than: 2))
        await input.appleFinal("Go to the next tab")
        #expect(input.actions == [.newTab, .previousTab, .nextTab])
    }

    @Test func discardedApplePrefixCannotChangeTheNextCommand() async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        await input.appleFinal("Open a new tab")
        await input.appleFinal("Go to the previous tab")
        try #require(input.actions == [.newTab, .previousTab])
        // A native segment marked final during speech is pending until a
        // pause. The detector rejects this entire 100 ms turn as noise.
        input.result("Type", input.onset(1600), final: true)
        input.pause()
        await input.appleFinal("Go to the next tab")
        #expect(input.finals == ["Open a new tab", "Go to the previous tab", "Go to the next tab"])
        #expect(input.actions == [.newTab, .previousTab, .nextTab])
    }

    @Test func missingAppleMiddleBreaksTheClauseBeforeTheNextFinal() async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        await input.appleFinal("Open")
        try #require(!input.session.liveText.isEmpty && input.actions.isEmpty)
        let middle = input.onset()
        input.result("a private window and then open", middle, final: false)
        input.pause()
        await input.drain()
        // A preview alone cannot prove that the middle was lost. A later
        // final advances Apple's committed cursor beyond that entire pause.
        let suffix = input.onset()
        input.result("a new tab", suffix, final: false)
        await input.drain()
        #expect(input.session.controlHint == "Go on…")
        input.pause()
        input.result("a new tab", suffix, final: true)
        await input.drain()
        #expect(input.actions.isEmpty && input.session.queuedSpeech.isEmpty)
        #expect(input.session.controlHint == "Missed part. Repeat the request.")
        input.result("a private window and then open", middle, final: true)
        await input.appleFinal("Open a new tab")
        #expect(input.actions == [.newTab])
        #expect(input.session.mode == .recording && input.session.liveText.isEmpty)
    }

    @Test func discardedAppleCallbacksCannotConsumeAnOlderFinal() async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        let older = input.onset()
        input.pause()
        let brief = input.onset(1600)
        input.result("Type", brief, final: false)
        input.pause()
        // A late final for the discarded clip must not move the Apple
        // cursor past the earlier pause still waiting for its first final.
        input.result("Type", brief, final: true)
        input.result("Open a new tab", older, final: true)
        await input.drain()
        try #require(input.actions == [.newTab])
        await input.appleFinal("Go to the next tab")
        #expect(input.finals == ["Open a new tab", "Go to the next tab"])
        #expect(input.actions == [.newTab, .nextTab])
    }

    @Test func onlyTimedNewWordsCanCrossADiscardedAppleInterval() async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        let brief = input.onset(1600)
        input.pause()
        let fresh = input.onset()
        input.pause()
        func timing(_ span: Range<Int>) -> CMTimeRange {
            .init(start: .init(value: Int64(span.lowerBound), timescale: 16000),
                  duration: .init(value: Int64(span.count), timescale: 16000))
        }
        let combined = brief.lowerBound..<fresh.upperBound
        input.result("Type Open a new tab", combined, final: true)
        await input.drain()
        try #require(input.finals.isEmpty)
        var old = AttributedString("Type "), new = AttributedString("Open a new tab")
        old.audioTimeRange = timing(brief)
        new.audioTimeRange = timing(fresh)
        input.decoder.emit(old + new, range: timing(combined), final: true)
        await input.drain()
        #expect(input.finals == ["Open a new tab"])
        #expect(input.actions == [.newTab])
    }

    @Test func laterApplePreviewStillAllowsTheMiddleFinalToArrive() async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        input.voice.onEmptyResult = { Issue.record("The earlier final was still in flight") }
        await input.appleFinal("Open")
        let middle = input.onset()
        input.result("a new", middle, final: false)
        input.pause()
        let next = input.onset()
        input.result("Go to the next tab", next, final: false)
        input.result("a new tab", middle, final: true)
        input.pause()
        input.result("Go to the next tab", next, final: true)
        await input.drain()
        #expect(input.actions == [.newTab, .nextTab])
        #expect(input.session.queuedSpeech.isEmpty && input.session.mode == .recording)
    }

    @Test func skippedMiddleCannotSpliceTwoFinalsOnAppleKeyUp() async throws {
        let input = try Input(.apple)
        defer { input.session.unbindLiveVoice() }
        input.voice.explicitlyAddressed = true
        var words = [String]()
        input.voice.onWords = { _, text in words.append(text) }
        await input.appleFinal("Open a new tab")
        let middle = input.onset()
        input.result("Actually wait", middle, final: false)
        input.pause()
        await input.appleFinal("Go to the next tab")
        let complete = input.decoder.retireApple(through: input.voice.activity.submitted)
        #expect(!complete && words == ["Open a new tab", "Go to the next tab"])
        #expect(input.actions.isEmpty)
    }
}
#endif
