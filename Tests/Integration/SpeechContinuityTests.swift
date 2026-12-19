#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct SpeechContinuityTests {
    private enum Event: Equatable {
        case interrupt, hold(Bool), dispatch(Int, VoiceIntent.Directive), empty, declined
    }

    /// One continuous sample clock. Bind the real caption callbacks without
    /// starting a recognizer. Only scalar levels and fixed text enter the fixture.
    @MainActor private final class Input {
        let voice = VoiceSession()
        let decoder = VoiceCaption(engine: .parakeet)
        private var levels = SpeechLevels()
        private(set) var cursor = 0
        private(set) var cuts = [Int]()
        var events = [Event]()

        init() {
            let bound = voice.bindDecoder(decoder)
            #expect(bound)
            voice.personalSpeech = { _ in false }
            voice.reception = { words, background in
                let directive = VoiceIntent.check(words, background: background)
                return .init(accept: directive != .ignore,
                             hold: SpokenInstruction(words).holdDuringSpeech,
                             directive: directive)
            }
            voice.onBarge = { [weak self] in self?.events.append(.interrupt) }
            voice.holdChanged = { [weak self] held in self?.events.append(.hold(held)) }
            voice.onEmptyResult = { [weak self] in self?.events.append(.empty) }
            voice.onDeclined = { [weak self] _, _ in self?.events.append(.declined) }
            voice.onWords = { [weak self] turn, words in
                guard let self, let directive = self.voice.acceptedDirective else {
                    Issue.record("Dispatched a final without its intent")
                    return
                }
                if case .task(let request) = directive { #expect(words == request) }
                self.events.append(.dispatch(turn, directive))
            }
        }

        func feed(_ db: Double, ms: Int) {
            let rms = pow(10.0, db / 20)
            let limit = cursor + ms * VoiceExcerpt.rate / 1000
            while cursor < limit {
                let next = min(limit, cursor + voice.activity.windowSamples)
                let reading = levels.observe(rms, samples: next - cursor, activity: voice.activity)
                voice.observeSpeech(reading.signal, samples: cursor..<next) { self.cuts.append(next) }
                cursor = next
            }
        }

        func endTurn(_ turn: Int, pauseMS: Int = 295) throws -> Int {
            try #require(voice.activity.speaking == turn)
            #expect(voice.activity.signalEnd == cursor)
            let previous = cuts.count
            feed(-70, ms: pauseMS)
            try #require(cuts.count == previous + 1)
            #expect(cuts.last == cursor && voice.activity.idle)
            return cursor
        }

        func acceptThreeRequests() async throws {
            feed(-70, ms: 300)
            for (index, words) in ["Open Notes", "Open Calendar", "Open Mail"].enumerated() {
                feed(-22, ms: 600)
                let cut = try endTurn(index + 1)
                decoder.update(words, true, nil, cut)
                await voice.waitForCaptions()
                try #require(events == [.interrupt, .dispatch(index + 1, .task(words))])
                events.removeAll()
            }
        }
    }

    @Test(arguments: [0, 1_400, 60_000])
    func fastQuieterFourthRequestAndBackloggedRepeats(gapMS: Int) async throws {
        let input = Input()
        defer { input.voice.stop() }
        try await input.acceptThreeRequests()
        input.feed(-70, ms: gapMS)
        let onset = input.cursor
        input.feed(-48, ms: 120)
        #expect(input.voice.activity.latestStart == onset)
        let fourth = try input.endTurn(4)
        input.feed(-17, ms: 980)
        let fifth = try input.endTurn(5)
        input.feed(-43, ms: 180)
        let sixth = try input.endTurn(6)

        // All three cuts exist before the first final arrives. An old callback
        // cannot repeat a command, but the same words at a new cut must work.
        input.decoder.update("Open Notes", true, nil, fourth)
        input.decoder.update("Open Mail", true, nil, fifth)
        input.decoder.update("Open Notes", true, nil, fourth)
        input.decoder.update("Open Notes", true, nil, sixth)
        await input.voice.waitForCaptions()
        #expect(input.events == [
            .interrupt, .dispatch(4, .task("Open Notes")),
            .interrupt, .dispatch(5, .task("Open Mail")),
            .interrupt, .dispatch(6, .task("Open Notes"))
        ])
    }

    @Test func fourthRequestCanResumeLouderAfterABreath() async throws {
        let input = Input()
        defer { input.voice.stop() }
        try await input.acceptThreeRequests()
        let onset = input.cursor
        input.feed(-42, ms: 480)
        let prefix = "Open Notes and"
        let active = input.decoder.inSpeech(prefix, input.cursor)
        try #require(active)
        input.decoder.update(prefix, false, nil, input.cursor)
        await input.voice.waitForCaptions()
        input.feed(-70, ms: 1_000)
        #expect(input.cuts.count == 3 && input.voice.activity.speaking == 4)
        #expect(input.events == [.interrupt])

        input.feed(-19, ms: 420)
        #expect(input.voice.activity.latestStart == onset)
        let cut = try input.endTurn(4, pauseMS: 1_250)
        let request = "Open Notes and open Calendar"
        input.decoder.update(request, true, nil, cut)
        await input.voice.waitForCaptions()
        #expect(input.events == [.interrupt, .dispatch(4, .task(request))])
    }

    @Test func delayedEmptyCannotReleaseANewerStopOrInterruptTwice() async throws {
        let input = Input()
        defer { input.voice.stop() }
        try await input.acceptThreeRequests()
        input.feed(-32, ms: 360)
        let missing = try input.endTurn(4)
        input.feed(-44, ms: 180)
        let active = input.decoder.inSpeech("Stop", input.cursor)
        try #require(active)
        input.decoder.update("Stop", false, nil, input.cursor)
        await input.voice.waitForCaptions()
        #expect(input.events == [.interrupt, .hold(true)])

        input.decoder.empty(missing)
        input.decoder.update("Open Mail", true, nil, missing)
        input.decoder.update("Stop", false, nil, input.cursor)
        await input.voice.waitForCaptions()
        #expect(input.events == [.interrupt, .hold(true), .empty])
        let stop = try input.endTurn(5)
        input.decoder.update("Stop", true, nil, stop)
        input.decoder.update("Stop", true, nil, stop)
        await input.voice.waitForCaptions()
        #expect(input.events == [.interrupt, .hold(true), .empty, .dispatch(5, .cancel), .hold(false)])

        input.events.removeAll()
        input.feed(-24, ms: 240)
        let next = try input.endTurn(6)
        input.decoder.update("Open Calendar", true, nil, next)
        await input.voice.waitForCaptions()
        #expect(input.events == [.interrupt, .dispatch(6, .task("Open Calendar"))])
    }

    @Test func conversationDoesNotInterruptOrBlockTheNextQuietCommand() async throws {
        let input = Input()
        defer { input.voice.stop() }
        try await input.acceptThreeRequests()
        input.feed(-16, ms: 900)
        let fourth = try input.endTurn(4)
        input.voice.receiveCaption("Are we going to lunch", final: true, personal: true, endingAt: fourth)
        input.feed(-42, ms: 200)
        let fifth = try input.endTurn(5)
        input.decoder.update("Open Notes", true, nil, fifth)
        await input.voice.waitForCaptions()
        #expect(input.events == [.declined, .interrupt, .dispatch(5, .task("Open Notes"))])
    }
}
#endif
