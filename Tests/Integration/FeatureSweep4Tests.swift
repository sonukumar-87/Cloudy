#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
import AssistantControl
@testable import DesktopAssistant

/// Text-only F11 → F12 tests. The only planner and desktop are in-process fixtures.
@MainActor struct FeatureSweep4Tests {
    @MainActor private final class Conversation {
        let voice = VoiceSession()
        let world = SimulatedDesktop()
        let store = SettingsStore(defaults: PlannerMemoryDefaults())
        var now = ContinuousClock.now
        var requests = [String]()
        var firstReply: (() -> Void)?

        lazy var session: ComposerSession = {
            let session = ComposerSession(respond: { [weak self] _, trial, emit in
                guard let self else { throw CancellationError() }
                self.requests.append(trial.text)
                if self.requests.count == 1, let firstReply = self.firstReply {
                    firstReply()
                    // Obsolete output arriving after the interruption.
                    emit("move 25,25\nclick\nfinish stale", 0)
                } else {
                    emit("finish [answer] Reviewed", 0)
                }
                return nil
            })
            session.canRecord = { true }
            session.injectedWorld = world
            session.conversationNow = { [weak self] in self?.now ?? .now }
            return session
        }()

        init(requireName: Bool = false) {
            for key in ["localFast", "effectSound", "spokenStatus"] { store.set(key, "0") }
            store.set("addressVoice", requireName ? "1" : "0")
            session.connectVoicePolicy(voice, store: store)
            voice.onBarge = {}
            voice.personalSpeech = { _ in false }
            voice.onWords = { [weak self] id, words in
                guard let self else { return }
                self.session.acceptLocalFinal(words, turn: id, store: self.store, accepted: self.voice.acceptedDirective)
            }
        }

        func finish(_ expected: [String]) async {
            await session.waitForTask()
            #expect(requests.count == expected.count)
            for (trial, goal) in zip(requests, expected) {
                #expect(trial.hasPrefix("Current user request " + String(reflecting: goal)))
            }
            #expect(world.performed.isEmpty)
            #expect(!session.agentActive && session.queuedSpeech.isEmpty)
        }

        func stop() {
            voice.stop()
            session.stop()
        }
    }

    @Test(arguments: [false, true])
    func twoFinalsBeforePlanningEachGetOneFreshObservation(repeatGoal: Bool) async {
        let c = Conversation()
        defer { c.stop() }
        let first = "Explain the column headings"
        let second = repeatGoal ? first : "Compare the row totals"
        c.voice.receiveCaption(first, final: true)
        c.voice.receiveCaption(second, final: false)
        #expect(c.session.queuedSpeech.isEmpty)
        c.voice.receiveCaption(second, final: true)
        #expect(c.session.agentActive && c.session.queuedSpeech == [second])
        await c.finish([first, second])
        #expect(c.world.frames == 2)
    }

    @Test func replacementDuringPlanningRetiresOldOutputAndKeepsTheScheduledRequest() async {
        let c = Conversation()
        defer { c.stop() }
        let first = "Review the agenda"
        let later = "summarize the budget"
        let replacement = "Actually explain the dates"
        c.firstReply = { [unowned c] in
            c.voice.receiveCaption("After this " + later, final: true)
            c.voice.receiveCaption(replacement, final: false)
            #expect(c.session.queuedSpeech == [later])
            c.voice.receiveCaption(replacement, final: true)
            #expect(c.session.queuedSpeech == [replacement, later])
        }
        c.voice.receiveCaption(first, final: true)
        await c.finish([first, replacement, later])
    }

    @Test(arguments: [13, 70, 180])
    func abandonedClauseCannotAuthorizeANewUnaddressedCommand(gap: Int) {
        let c = Conversation(requireName: true)
        defer { c.stop() }
        c.session.draft = "Unsent draft"
        c.voice.receiveCaption("Cloudy, review the", final: true)
        c.now = c.now.advanced(by: .seconds(gap))
        for text in ["Explain the totals", "Actually explain the totals"] {
            #expect(c.voice.reception?(text, false).rejection == .name)
        }
        c.voice.receiveCaption("Explain the totals", final: true)
        #expect(c.session.queuedSpeech.isEmpty)
        // An unrelated rejection cannot consume the original speaker's clause.
        c.voice.receiveCaption("footnotes", final: true)
        #expect(c.session.queuedSpeech == ["Cloudy, review the footnotes"])
    }

    @Test(arguments: ["Actually explain the totals", "Explain the totals"])
    func withAddressOffNewRequestDoesNotInheritAnAbandonedClause(request: String) {
        let c = Conversation()
        defer { c.stop() }
        c.session.draft = "Unsent draft"
        c.voice.receiveCaption("Review the", final: true)
        c.now = c.now.advanced(by: .seconds(70))
        c.voice.receiveCaption(request, final: true)
        #expect(c.session.queuedSpeech == [request])
        #expect(c.session.draft == "Unsent draft")
    }

    @Test func nameRequiredSeparatesDelayedObjectFromFreshAddressAndExpiredClause() async {
        let c = Conversation(requireName: true)
        defer { c.stop() }
        c.session.draft = "Parked draft"
        let prefix = "Cloudy, review the"
        c.voice.receiveCaption(prefix, final: true)
        c.now = c.now.advanced(by: .seconds(70))
        c.voice.receiveCaption("footnotes", final: true)
        c.voice.receiveCaption(prefix, final: true)
        c.now = c.now.advanced(by: .seconds(70))
        let fresh = "Cloudy, explain the totals"
        c.voice.receiveCaption(fresh, final: true)
        c.voice.receiveCaption(prefix, final: true)
        c.now = c.now.advanced(by: .seconds(181))
        c.voice.receiveCaption("Compare the dates", final: true)
        #expect(c.session.queuedSpeech == [prefix + " footnotes", fresh])
        #expect(c.session.controlHint == "Say “Cloudy” before your request")
        #expect(c.session.draft == "Parked draft" && c.requests.isEmpty)
    }
}
#endif
