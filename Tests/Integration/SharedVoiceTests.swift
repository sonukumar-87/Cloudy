#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import AssistantCore
@testable import DesktopAssistant

/// Only numeric features and fixed caption fixtures. No recorder, decoder,
/// Keychain, persistent defaults, model, desktop, or session-start cues.
@MainActor struct SharedVoiceTests {
    private final class Defaults: UserDefaults {
        override func data(forKey defaultName: String) -> Data? { nil }
        override func set(_ value: Any?, forKey defaultName: String) {}
    }

    private func vector(_ index: Int) -> VoiceVector {
        var values = [Float](repeating: 0, count: 256)
        values[index] = 1
        return VoiceVector(values)!
    }
    private var owner: VoiceReference { VoiceReference(center: vector(0), enrolled: true) }
    private func features(_ index: Int, end: Int? = nil, seconds: Double = 1.5) -> VoiceFeatures {
        let v = vector(index)
        return VoiceFeatures(whole: v, leading: v, trailing: vector(end ?? index), seconds: seconds)
    }
    private func listen(_ session: ComposerSession, _ store: SettingsStore, saved: Bool = true) -> VoiceSession {
        let voice = VoiceSession()
        session.mode = .recording
        session.bindLiveVoice(voice, store: store, reference: saved ? owner : nil)
        voice.onBarge = {}
        voice.personalSpeech = { _ in false }
        return voice
    }

    @Test func onlyAnExplicitGuestCanReplaceTheOwnerAndSwitchBack() {
        var focus = VoiceFocus(owner)
        let request = "Cloudy open a new tab"
        #expect(focus.assess(request, features: features(1), personal: false) == .otherSpeaker)
        let implicitSwitch = focus.learn(request, features: features(1))
        #expect(!implicitSwitch)
        let switched = focus.setGuest(true)
        #expect(switched)
        #expect(focus.awaitingGuest)
        #expect(focus.assess(request, features: nil, personal: false) == .unclearSpeaker)
        #expect(focus.assess(request, features: features(1, seconds: 0.4), personal: false) == .unclearSpeaker)
        #expect(focus.assess(request, features: features(1, end: 2), personal: false) == .multipleSpeakers)
        #expect(focus.assess("Open a tab", features: features(2), personal: true) == .conversation)
        #expect(focus.assess("Stop listening", features: nil, personal: false) == .pass)
        let locked = focus.learn(request, features: features(1))
        let repeated = focus.setGuest(true)
        let replaced = focus.learn(request, features: features(2))
        #expect(locked && !repeated && !replaced)
        focus.changeInput()
        #expect(focus.reference?.center == vector(1))
        #expect(focus.reference?.enrolled == false)
        #expect(focus.assess(request, features: features(2), personal: false) == .otherSpeaker)
        #expect(focus.assess(request, features: features(0), personal: false) == .otherSpeaker)
        let restored = focus.setGuest(false)
        #expect(restored)
        #expect(focus.reference?.center == owner.center && focus.reference?.enrolled == true)
        #expect(focus.assess(request, features: features(1), personal: false) == .otherSpeaker)
        let fresh = focus.setGuest(true)
        #expect(fresh)
        #expect(focus.reference == nil)
    }

    @Test func oneSessionOnlyAndNoSettingsWrites() {
        let session = ComposerSession()
        let store = SettingsStore(defaults: Defaults())
        let profile = store.profile, revision = store.revision
        session.setNextGuest(true, profile: profile)
        #expect(session.voiceSharing == .next(profile))
        session.setNextGuest(false, profile: profile)
        #expect(session.voiceSharing == .off)
        session.setNextGuest(true, profile: profile)
        let first = listen(session, store)
        #expect(session.voiceSharing == .guest(profile))
        var accepted = [Int]()
        first.onWords = { turn, _ in accepted.append(turn) }
        first.receiveCaption("Open a new tab", final: true, features: features(1))
        first.receiveCaption("Cloudy open a new tab", final: true, features: features(2))
        #expect(accepted == [1])
        session.unbindLiveVoice()
        #expect(session.voiceSharing == .off)
        #expect(!first.setGuest(false))
        let next = listen(session, store)
        defer { session.unbindLiveVoice() }
        #expect(session.voiceSharing == .owner(profile))
        next.onWords = { turn, _ in accepted.append(turn) }
        next.receiveCaption("Open a new tab", final: true, features: features(1))
        next.receiveCaption("Open a new tab", final: true, features: features(0))
        #expect(accepted == [1, 2])
        #expect(store.profile == profile && store.revision == revision)
    }

    @Test func anotherProfileOrAnAbsentOwnerCannotInheritTheSwitch() {
        let store = SettingsStore(defaults: Defaults())
        let session = ComposerSession()
        let other = UUID()
        session.setNextGuest(true, profile: other)
        _ = listen(session, store)
        #expect(session.voiceSharing == .owner(store.profile))
        #expect(!session.setLiveGuest(true, profile: other))
        session.setNextGuest(true, profile: store.profile)
        #expect(session.voiceSharing == .owner(store.profile))
        session.unbindLiveVoice()
        session.mode = .draft
        session.setNextGuest(true, profile: store.profile)
        let automatic = listen(session, store, saved: false)
        defer { session.unbindLiveVoice() }
        #expect(session.voiceSharing == .off)
        #expect(!session.setLiveGuest(true, profile: store.profile))
        #expect(!automatic.setGuest(true))
    }

    @Test func firstRequestMustPassBothSpeakerAndAddressPolicy() {
        let store = SettingsStore(defaults: Defaults())
        #expect(store.set("addressVoice", "1"))
        let session = ComposerSession()
        session.setNextGuest(true, profile: store.profile)
        let voice = listen(session, store)
        defer { session.unbindLiveVoice() }
        var turns = [Int]()
        voice.onWords = { number, _ in turns.append(number) }
        voice.receiveCaption("Open a new tab", final: true, features: features(2))
        voice.receiveCaption("Cloudy open the", final: true, features: features(2))
        voice.receiveCaption("Cloudy open a new tab", final: true, features: features(1, end: 2))
        voice.receiveCaption("Cloudy open a new tab", final: true, features: features(1, seconds: 0.3))
        voice.receiveCaption("Cloudy open a new tab", final: false, features: features(1))
        #expect(turns.isEmpty && session.liveText.isEmpty && !session.speaking)
        voice.receiveCaption("Cloudy open a new tab", final: true, features: features(1))
        voice.receiveCaption("Cloudy open a new tab", final: true, features: features(2))
        voice.receiveCaption("Open Notes", final: true, features: features(1))
        voice.receiveCaption("Cloudy open Notes", final: true, features: features(1))
        voice.receiveCaption("Stop listening", final: true)
        #expect(turns == [5, 8, 9])
        #expect(store.enabled("addressVoice"))
        #expect(session.setLiveGuest(false, profile: store.profile))
        voice.receiveCaption("Cloudy open Notes", final: true, features: features(1))
        voice.receiveCaption("Cloudy open Notes", final: true, features: features(0))
        #expect(turns == [5, 8, 9, 11])
    }

    @Test func unfinishedAddressAndLateCaptionsCannotCrossEitherHandoff() async {
        let store = SettingsStore(defaults: Defaults())
        #expect(store.set("addressVoice", "1"))
        let session = ComposerSession()
        session.canRecord = { true }
        let voice = listen(session, store)
        defer { session.unbindLiveVoice() }
        var turns = [Int]()
        voice.onWords = { number, text in
            if text == "Cloudy open the" {
                session.acceptLocalFinal(text, turn: number, store: store)
            } else { turns.append(number) }
        }
        for (speaker, guest) in [(0, true), (1, false)] {
            if speaker == 1 {
                voice.receiveCaption("Cloudy open a tab", final: true, features: features(1))
            }
            voice.receiveCaption("Cloudy open the", final: true, features: features(speaker))
            #expect(!session.liveText.isEmpty)
            #expect(voice.reception?("Open a tab", false).accept == true)
            voice.receiveCaption("Cloudy open the file", final: false, features: features(speaker))
            #expect(session.speaking)
            // Even a universally permitted late final must be discarded.
            voice.enqueueCaption("Stop listening", final: true, audio: nil)
            #expect(session.setLiveGuest(guest, profile: store.profile))
            #expect(session.liveText.isEmpty && !session.speaking)
            #expect(voice.reception?("Open a tab", false).rejection == .name)
            await Task.yield()
        }
        #expect(turns == [3])
    }

    @Test func taskAndQueueMustBeResolvedBeforeSwitching() {
        let store = SettingsStore(defaults: Defaults())
        let session = ComposerSession()
        session.canRecord = { true }
        _ = listen(session, store)
        defer { session.unbindLiveVoice() }
        for mode in [ComposerSession.Mode.acting, .answering, .waiting, .transcribing] {
            session.mode = mode
            #expect(!session.setLiveGuest(true, profile: store.profile))
        }
        session.mode = .acting
        session.receiveSpokenTurn("Open Notes", store: store)
        session.mode = .recording
        #expect(!session.setLiveGuest(true, profile: store.profile))
        #expect(session.queuedSpeech.count == 1 && session.voiceSharing == .owner(store.profile))
        session.clearLater?()
        #expect(session.setLiveGuest(true, profile: store.profile))
        session.mode = .acting
        #expect(!session.setLiveGuest(false, profile: store.profile))
        #expect(session.voiceSharing == .guest(store.profile))
    }

    @Test func armingIsRecheckedWhenTheMicrophoneSessionBinds() {
        let store = SettingsStore(defaults: Defaults())
        let session = ComposerSession()
        session.canRecord = { true }
        session.setNextGuest(true, profile: store.profile)
        session.mode = .acting
        session.receiveSpokenTurn("Open Notes", store: store)
        #expect(!session.canArmGuest)
        _ = listen(session, store)
        defer { session.unbindLiveVoice() }
        #expect(session.voiceSharing == .owner(store.profile))
        #expect(!session.canSwitchGuest(profile: store.profile))
        #expect(session.queuedSpeech.count == 1)
    }

    @Test func aSpeakerMatchCanStillHaveAnIntentRejection() {
        let store = SettingsStore(defaults: Defaults())
        let session = ComposerSession()
        let voice = listen(session, store)
        defer { session.unbindLiveVoice() }
        #expect(voice.reception?("", false).rejection == .invalid)
        #expect(voice.reception?("Please", false).rejection == .incomplete)
        #expect(voice.reception?("Thanks for watching", false).rejection == .filler)
        #expect(voice.reception?("I saw a film yesterday", false).rejection == .indirect)
        #expect(voice.reception?("I told him to open Notes", false).rejection == .reported)
        #expect(voice.reception?("Open a tab", true).rejection == .background)
        #expect(voice.reception?("Open a tab", false).rejection == nil)
        #expect(store.set("addressVoice", "1"))
        #expect(voice.reception?("Open a tab", false).rejection == .name)
        #expect(voice.reception?("Cloudy open a tab", false).accept == true)
    }
}
#endif
