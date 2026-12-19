#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantCore
@testable import DesktopAssistant

/// Exercise the real turn boundaries with text and sample positions only.
@MainActor struct LongTurnRecoveryTests {
    private let rate = VoiceExcerpt.rate

    @Test(arguments:[false,true])
    func lateEmptyCannotInvalidateANewerFinal(_ duplicate:Bool) async throws {
        let voice=VoiceSession(), caption=VoiceCaption(engine:.apple)
        let store=SettingsStore(defaults:PlannerMemoryDefaults()), session=ComposerSession()
        session.draft="Unsent draft"
        session.canRecord={true}
        session.connectVoicePolicy(voice,store:store)
        voice.personalSpeech={_ in false}
        voice.onWords={ [weak session,weak voice] turn,words in
            session?.acceptLocalFinal(words,turn:turn,store:store,accepted:voice?.acceptedDirective)
        }
        defer {voice.stop();session.stop()}
        try #require(voice.bindDecoder(caption))
        var cuts=[Int]()
        for i in 0..<2 {
            let start=i*rate*4, end=start+rate
            let cut=end+LiveSpeechGate.pauseSamples
            voice.observeSpeech(true,samples:start..<end) {}
            voice.observeSpeech(false,samples:end..<cut) {}
            cuts.append(cut)
            if i==0 && duplicate {caption.empty(cut)}
            if i==1 {caption.update("Review the schedule",true,nil,end)}
        }
        await voice.waitForCaptions()
        try #require(session.queuedSpeech==["Review the schedule"] && session.controlHint==nil)
        for cut in cuts {caption.empty(cut)}
        await voice.waitForCaptions()
        #expect(session.controlHint==nil)
        #expect(session.queuedSpeech==["Review the schedule"])
        let start=8*rate, end=start+rate, cut=end+LiveSpeechGate.pauseSamples
        voice.observeSpeech(true,samples:start..<end) {}
        voice.observeSpeech(false,samples:end..<cut) {}
        caption.empty(cut)
        await voice.waitForCaptions()
        #expect(session.controlHint != nil)
    }


    @Test(.timeLimit(.minutes(1)), arguments: [ComposerFailure.noSpeech, .transcript])
    func interruptedQueueDistinguishesAnEmptyTurnFromDecoderFailure(_ failure: ComposerFailure) async throws {
        let release = AsyncStream<Void>.makeStream()
        let failedTurn = AsyncStream<Void>.makeStream()
        let events = AsyncStream<String>.makeStream()
        let input = HandsFreeInput { stream, _ in
            // These are UTF-8 labels for the injected worker.
            var label = ""
            for await token in stream { label += String(decoding: token, as: UTF8.self) }
            if label == "first" { for await _ in release.stream {} }
            if label == "middle" {
                failedTurn.continuation.finish()
                throw failure
            }
            return label
        }
        defer {
            release.continuation.finish()
            events.continuation.finish()
            input.stop()
        }
        input.heard = { events.continuation.yield($0) }
        input.failed = { error in
            #expect(error as? ComposerFailure == .transcript)
            events.continuation.finish()
        }
        func submit(_ label: String) throws {
            try input.accept(.begin, rate: 16_000)
            try input.accept(.pcm(Data(label.utf8)), rate: 16_000)
            try input.accept(.end, rate: 16_000)
        }
        try submit("first")
        try submit("middle")
        try submit("third")
        for await _ in failedTurn.stream {}
        var results = events.stream.makeAsyncIterator()
        if failure == .transcript {
            let next = await results.next()
            #expect(next == nil)
            #expect(throws: CancellationError.self) { try submit("next") }
            return
        }
        release.continuation.finish()
        for expected in ["first", "", "third"] {
            let next = await results.next()
            try #require(next == expected)
        }
        try submit("next")
        let resumed = await results.next()
        #expect(resumed == "next")
    }

    /// End exactly on the detector's current pause, including a longer breath
    /// when a preview has left the phrase unfinished.
    @discardableResult
    private func pause(_ voice: VoiceSession) -> Int {
        #expect(voice.activity.confirmed)
        let start = voice.activity.submitted
        let cut = start + voice.activity.untilPause
        voice.observeSpeech(false, samples: start..<cut) {}
        #expect(voice.activity.idle)
        return cut
    }

    @Test(arguments: [false, true])
    func retiredCallbacksCannotInterruptResumedSpeech(replaceInput: Bool) async throws {
        let voice = VoiceSession()
        defer { voice.stop() }
        voice.personalSpeech = { _ in false }
        let original = VoiceCaption(engine: .apple)
        try #require(voice.bindDecoder(original))
        let lateWords = original.update, lateEmpty = original.empty, lateFailure = original.failed
        var words = [String](), holds = [Bool](), misses = 0
        voice.onWords = { _, text in words.append(text) }
        voice.onEmptyResult = { misses += 1 }
        voice.onError = { Issue.record("Old input failed the replacement: \($0)") }
        voice.holdChanged = { holds.append($0) }

        voice.observeSpeech(true, samples: 0..<rate) {}
        original.update("Cancel", false, nil, rate)
        await voice.waitForCaptions()
        #expect(holds == [true])
        // Retire a queued final, a queued miss, and an open turn on the
        // same actor tick, before any of their verification jobs can run.
        let first = pause(voice)
        original.update("Cancel", true, nil, rate)
        voice.observeSpeech(true, samples: first..<(first + rate)) {}
        let second = pause(voice)
        original.empty(second)
        voice.observeSpeech(true, samples: second..<(second + rate)) {}
        let decoder: VoiceCaption
        if replaceInput {
            voice.suspendInput()
            decoder = VoiceCaption(engine: .apple)
            try #require(voice.bindDecoder(decoder))
        } else {
            voice.retirePendingSpeech()
            decoder = original
        }
        #expect(holds == [true, false])
        let cut = voice.activity.submitted
        let start = replaceInput ? 0 : cut + 120 * rate
        voice.observeSpeech(false, samples: cut..<start) {}
        let end = start + rate
        voice.observeSpeech(true, samples: start..<end) {}
        decoder.update("Actually review the totals", false, nil, end)
        await voice.waitForCaptions()
        // The new decoder can own exactly the same sample numbers.
        lateWords("Stop everything", true, nil, rate)
        lateEmpty(rate)
        lateEmpty(first)
        lateEmpty(second)
        if replaceInput { lateFailure() }
        voice.recoverPreview(at: .now.advanced(by: .seconds(90)))
        #expect(holds == [true, false, true])
        pause(voice)
        decoder.update("Actually review the totals", true, nil, end)
        await voice.waitForCaptions()
        #expect(words == ["Actually review the totals"])
        #expect(misses == 0 && holds == [true, false, true, false])
        #expect(voice.activity.idle)
    }

    @Test func repeatedQuietGapsAndShortOnsetsDoNotManufactureMisses() throws {
        let voice = VoiceSession()
        defer { voice.stop() }
        let decoder = VoiceCaption(engine: .apple)
        try #require(voice.bindDecoder(decoder))
        var turns = [Int](), misses = 0, cuts = [Int]()
        voice.onWords = { id, _ in turns.append(id) }
        voice.onEmptyResult = { misses += 1 }
        // Cross the pause history limit during an hour of sample-clock time.
        for index in 0..<48 {
            let start = (index + 1) * 75 * rate
            voice.observeSpeech(false, samples: voice.activity.submitted..<start) {}
            voice.recoverPreview(at: .now.advanced(by: .seconds(75 * (index + 1))))
            voice.observeSpeech(true, samples: start..<(start + rate / 12)) {}
            let noise = pause(voice)
            decoder.empty(noise)
            let end = noise + rate
            voice.observeSpeech(true, samples: noise..<end) {}
            cuts.append(pause(voice))
            voice.receiveCaption("Review the selection", final: true, endingAt: end)
        }
        decoder.empty(cuts[0])
        #expect(turns == Array(stride(from: 2, through: 96, by: 2)))
        #expect(voice.activity.idle && misses == 0)
    }

    private func connect(_ voice: VoiceSession, to session: ComposerSession) {
        let store = SettingsStore(defaults: PlannerMemoryDefaults())
        _ = store.set("localFast", "0")
        _ = store.set("effectSound", "0")
        _ = store.set("spokenStatus", "0")
        if session.injectedWorld == nil { session.injectedWorld = SimulatedDesktop() }
        session.canRecord = { true }
        session.connectVoicePolicy(voice, store: store)
        voice.onBarge = {}
        voice.personalSpeech = { _ in false }
        voice.onWords = { [weak voice, weak session] turn, text in
            session?.acceptLocalFinal(text, turn: turn, store: store, accepted: voice?.acceptedDirective)
        }
    }

    @Test(arguments: [false, true])
    func appleMissingTailInvalidatesOnlyItsOwnPrefix(verifyFirst: Bool) async throws {
        let voice = VoiceSession(), session = ComposerSession()
        connect(voice, to: session)
        defer { voice.stop(); session.stop() }
        session.draft = "Unsent draft"
        let caption = VoiceCaption(engine: .apple)
        try #require(voice.bindDecoder(caption))
        let report = voice.onEmptyResult
        var hints = [String?]()
        voice.onEmptyResult = {
            report()
            hints.append(session.controlHint)
        }

        var turn = DictationTurn()
        voice.observeSpeech(true, samples: 0..<rate) {}
        let cut = pause(voice)
        _ = turn.pause(signalEnd: rate, through: cut, onset: 0)
        // The first final ends 75 ms before the last voiced sample, inside
        // Apple's tolerance. An ordinary empty for that pause is redundant.
        let split = rate - rate * 75 / 1000
        let prefix = turn.receive("Draft the", samples: 0..<split, final: true, inSpeech: caption.inSpeech)
        try #require(prefix.committed.count == 1)
        caption.publishApple(prefix)
        caption.empty(cut)
        if verifyFirst {
            await voice.waitForCaptions()
            #expect(!session.liveText.isEmpty && hints.isEmpty)
        }

        // The next segment starts inside the first phrase and overruns its
        // pause by 150 ms. DictationTurn cannot safely split those words.
        let nextEnd = cut + rate
        voice.observeSpeech(true, samples: cut..<nextEnd) {}
        let overlap = turn.receive("revised version", samples: split..<(cut + rate * 150 / 1000),
                                   final: true, inSpeech: caption.inSpeech)
        guard case let .missing(end)? = overlap.events.first, end == cut else {
            Issue.record("Expected a missing segment at the first pause")
            return
        }
        caption.publishApple(overlap)
        caption.publishApple(overlap)
        caption.empty(cut)
        await voice.waitForCaptions()
        #expect(hints == ["Missed part. Repeat the request."])
        #expect(session.liveText.isEmpty && session.queuedSpeech.isEmpty)

        let nextCut = pause(voice)
        _ = turn.pause(signalEnd: nextEnd, through: nextCut, onset: cut)
        let retry = "Cloudy, review the schedule"
        caption.publishApple(turn.receive(retry, samples: cut..<nextEnd, final: true, inSpeech: caption.inSpeech))
        caption.publishApple(overlap)
        caption.empty(nextCut)
        await voice.waitForCaptions()
        #expect(hints.count == 1 && session.controlHint == nil)
        #expect(session.queuedSpeech == [retry])
    }

    @Test(arguments: [false, true], [false, true])
    func clippedCorrectionAndNextInstructionShareOneDeliveryQueue(pauseFirst: Bool, recovered: Bool) async throws {
        let voice = VoiceSession(), session = ComposerSession()
        connect(voice, to: session)
        defer { voice.stop(); session.stop() }
        session.draft = "Unsent draft" // keep accepted instructions in the queue
        let decoder = VoiceCaption(engine: .apple)
        try #require(voice.bindDecoder(decoder))
        let report = voice.onEmptyResult
        var hints = [String?]()
        voice.onEmptyResult = {
            report()
            hints.append(session.controlHint)
        }
        var turn = DictationTurn()
        func receive(_ words: String, _ range: Range<Int>, final: Bool) {
            decoder.publishApple(turn.receive(words, samples: range, final: final, inSpeech: decoder.inSpeech))
        }
        func closePhrase() {
            let end = pause(voice)
            let segment = turn.pause(signalEnd: voice.activity.signalEnd, through: end, onset: voice.activity.latestStart)
            #expect(segment == nil)
        }

        voice.observeSpeech(true, samples: 0..<rate) {}
        receive("Actually review the chart", 0..<rate, final: false)
        await voice.waitForCaptions()
        if pauseFirst { closePhrase() }
        let split = 3 * rate / 4
        receive("Actually review", 0..<split, final: true)
        if !pauseFirst { closePhrase() }
        await voice.waitForCaptions()
        let later = ContinuousClock.now.advanced(by: .seconds(80))
        voice.recoverPreview(at: later)
        let start = voice.activity.submitted + 80 * rate
        #expect(turn.recoverFinal(through: start, at: later) == nil)
        #expect(session.queuedSpeech.isEmpty && hints.isEmpty)
        voice.observeSpeech(false, samples: voice.activity.submitted..<start) {}
        voice.observeSpeech(true, samples: start..<(start + rate)) {}
        closePhrase()

        // The next cut already exists when the recognizer either completes
        // the correction or advances past it. A replay must do neither.
        if recovered { receive("the chart", split..<rate, final: true) }
        receive("After this explain the totals", start..<(start + rate), final: true)
        receive("the chart", split..<rate, final: true) // late replay
        await voice.waitForCaptions()
        let expected = recovered ? ["Actually review the chart", "explain the totals"] : ["explain the totals"]
        #expect(session.queuedSpeech == expected)
        #expect(hints == (recovered ? [] : ["Didn’t catch that"]))
        #expect(session.controlHint == nil && session.draft == "Unsent draft")
    }

    @Test func idleGapKeepsADeferredObjectButExpiresAnAbandonedClause() {
        let voice = VoiceSession(), session = ComposerSession()
        connect(voice, to: session)
        defer { voice.stop(); session.stop() }
        session.draft = "Unsent draft"
        var clock = ContinuousClock.now
        session.conversationNow = { clock }
        voice.receiveCaption("After this summarize the", final: true)
        clock = clock.advanced(by: .seconds(70))
        voice.receiveCaption("footnotes", final: true)
        voice.receiveCaption("And keep the page numbers", final: true)
        let deferred = "summarize the footnotes And keep the page numbers"
        #expect(session.queuedSpeech == [deferred])
        voice.receiveCaption("Draft a note for", final: true)
        voice.receiveCaption("Actually cancel", final: false)
        clock = clock.advanced(by: .seconds(181))
        voice.recoverPreview(at: clock)
        voice.receiveCaption("Friday", final: true)
        #expect(session.queuedSpeech == [deferred])
        voice.receiveCaption("Compare the totals", final: true)
        #expect(session.queuedSpeech == [deferred, "Compare the totals"])
        #expect(session.controlHint == nil && session.liveText.isEmpty)
    }

    @Test func successiveCorrectionsDuringHandoffKeepDeferredWorkInOrder() async {
        let voice = VoiceSession(), world = SimulatedDesktop()
        var requests = [String]()
        let session = ComposerSession(respond: { _, trial, emit in
            requests.append(trial.text)
            emit("finish [answer] Reviewed", 0)
            return nil
        })
        session.injectedWorld = world
        connect(voice, to: session)
        defer { voice.stop(); session.stop() }
        voice.receiveCaption("Review the itinerary", final: true)
        voice.receiveCaption("After this summarize the expenses", final: true)
        voice.receiveCaption("And include the fees", final: true)
        voice.receiveCaption("After this compare the dates", final: true)
        let deferred = ["summarize the expenses And include the fees", "compare the dates"]
        voice.receiveCaption("Actually cancel everything", final: false)
        #expect(session.queuedSpeech == deferred)
        // Both finals arrive before the first cancelled task can relinquish control.
        voice.receiveCaption("Actually describe the map", final: true)
        let revised = "Actually explain the route"
        voice.receiveCaption(revised, final: true)
        let expected = [revised] + deferred
        #expect(requests.isEmpty && session.queuedSpeech == expected)
        await session.waitForTask()
        #expect(requests.count == expected.count)
        for (request, goal) in zip(requests, expected) {
            #expect(request.hasPrefix("Current user request " + String(reflecting: goal)))
        }
        #expect(world.performed.isEmpty && session.queuedSpeech.isEmpty && !session.agentActive)
    }
}
#endif
