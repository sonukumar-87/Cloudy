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

    @Test func stopCurrentRetiresPendingRecognitionButKeepsTheNextTurn() async {
        let store=SettingsStore(defaults:Defaults())
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Unexpected network");return nil})
        let voice=listen(session,store,saved:false)
        defer {session.unbindLiveVoice()}
        var words=[String]()
        voice.onWords={_,text in words.append(text)}
        voice.observeSpeech(true,samples:0..<4000,finalize:{})
        voice.enqueueCaption("Open Mail",final:true,audio:nil,endingAt:4000)
        voice.enqueueCaption("Switch to Finder",final:true,audio:nil)
        session.cancelOne(store)
        // A further final from the device can arrive after the UI stop.
        voice.enqueueCaption("Open Calendar",final:true,audio:nil,endingAt:4000)
        await voice.waitForCaptions()
        #expect(words.isEmpty)
        voice.observeSpeech(true,samples:4000..<8200,finalize:{})
        voice.enqueueCaption("Open Notes",final:true,audio:nil,endingAt:8200)
        await voice.waitForCaptions()
        #expect(words==["Open Notes"])
        #expect(session.autoAsk)
    }

    @Test func onlyAcceptedSpeechWarmsTheSelectedLocalRuntimeOrCLI() throws {
        let name="voice.warm."+UUID().uuidString
        let defaults=try #require(UserDefaults(suiteName:name))
        defer {defaults.removePersistentDomain(forName:name)}
        let store=SettingsStore(defaults:defaults)
        let profiles=AgentProfiles(owner:store.profile,defaults:defaults,credentials:AgentVault(),includesLocalModel:true)
        let hub=AgentHub(store:store,profiles:profiles)
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Preview sent to provider");return nil})
        session.hub=hub
        var starts=[AgentProfile]()
        session.prepareVoicePlanner={starts.append($0)}
        defer {session.unbindLiveVoice();hub.shutdown()}
        for choice in [AgentProfile.onDevice,.codex,nil] {
            #expect(profiles.choose(choice,localOnly:choice == .onDevice))
            let voice=listen(session,store)
            let before=starts.count
            voice.receiveCaption("Open Notes",final:false,features:features(1))
            voice.receiveCaption("Stop",final:false,features:features(0))
            voice.receiveCaption("Stop",final:true,features:features(0))
            #expect(starts.count==before)
            voice.receiveCaption("Open Notes",final:false,features:features(0))
            voice.receiveCaption("Open Notes and",final:false,features:features(0))
            #expect(starts.count==before+(choice==nil ? 0:1))
            #expect(session.queuedSpeech.isEmpty && !session.agentActive)
            session.unbindLiveVoice()
            voice.receiveCaption("Open Calendar",final:false,features:features(0))
        }
        #expect(starts == [.onDevice,.codex])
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

    @Test func onlyAnIdleSessionCanRelearnAndTheNextSpeakerIsBoundOnce() async {
        let store=SettingsStore(defaults:Defaults())
        let session=ComposerSession()
        let voice=listen(session,store,saved:false)
        defer {session.unbindLiveVoice()}
        var accepted=[String]()
        voice.onWords={_,words in accepted.append(words)}
        #expect(!session.relearnVoice(profile:store.profile))
        voice.receiveCaption("Open Notes",final:true,features:features(0))
        #expect(session.hasTemporaryVoice)
        voice.receiveCaption("Open Calendar",final:true,features:features(1))
        #expect(accepted==["Open Notes"])
        #expect(!session.relearnVoice(profile:UUID()))
        session.draft="Unsaved"
        #expect(!session.relearnVoice(profile:store.profile))
        session.draft=""
        voice.enqueueCaption("Old pending request",final:true,audio:nil)
        #expect(session.relearnVoice(profile:store.profile))
        await voice.waitForCaptions()
        #expect(session.autoAsk && !session.hasTemporaryVoice && !voice.hasTemporaryVoice)
        #expect(!session.relearnVoice(profile:store.profile))
        voice.receiveCaption("Open Calendar",final:true,features:features(1))
        voice.receiveCaption("Open Notes",final:true,features:features(0))
        #expect(accepted==["Open Notes","Open Calendar"])
        #expect(session.hasTemporaryVoice && voice.hasTemporaryVoice)
        session.unbindLiveVoice()
        #expect(!session.hasTemporaryVoice)
    }

    @Test func explicitVoiceChoicesCannotBeClearedByRelearning() {
        let store=SettingsStore(defaults:Defaults())
        let session=ComposerSession()
        let voice=listen(session,store)
        defer {session.unbindLiveVoice()}
        voice.onWords={_,_ in}
        #expect(!session.hasTemporaryVoice && !voice.forgetTemporaryVoice())
        #expect(!session.relearnVoice(profile:store.profile))
        #expect(session.setLiveGuest(true,profile:store.profile))
        voice.receiveCaption("Open Notes",final:true,features:features(1))
        #expect(!session.hasTemporaryVoice && !voice.forgetTemporaryVoice())
        #expect(!session.relearnVoice(profile:store.profile))
        #expect(session.voiceSharing == .guest(store.profile))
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

    private func turn(_ a:Float, _ b:Float, _ whole:Float) -> VoiceFeatures {
        // Independent unit vectors with known similarities to the reference voice.
        func view(_ score:Float, _ axis:Int) -> VoiceVector {
            var values = [Float](repeating: 0, count: 256)
            values[0] = score
            values[axis] = sqrt(1 - score * score)
            return VoiceVector(values)!
        }
        return .init(whole:view(whole,3),leading:view(a,1),trailing:view(b,2),seconds:2)
    }
    private var variableTone: VoiceFeatures { turn(0.37,0.52,0.58) }

    @Test func changingToneStillNeedsAnEnrolledMatchAtBothEndsAndAcrossTheTurn() {
        let same = variableTone
        #expect((same.consistency ?? 1) < 0.32)
        #expect(owner.compare(same) == .accepted)
        #expect(owner.compare(turn(0.52,0.37,0.58)) == .accepted)
        #expect(owner.compare(turn(0.34,0.90,0.80)) == .mixed)
        #expect(owner.compare(turn(0.38,0.38,0.80)) == .mixed)
        #expect(owner.compare(turn(0.37,0.52,0.43)) == .mixed)
        #expect(VoiceReference(center:vector(0),enrolled:false).compare(same) == .mixed)
        let store = SettingsStore(defaults: Defaults())
        let session = ComposerSession()
        let voice = listen(session,store)
        defer { session.unbindLiveVoice() }
        var delivered = [String](), holds = [Bool]()
        voice.onWords = { _,words in delivered.append(words) }
        voice.holdChanged = { holds.append($0) }
        voice.receiveCaption("Close this tab",final:false,features:features(0))
        voice.receiveCaption("Close this tab",final:true,features:features(0,end:1))
        #expect(holds == [true,false] && delivered.isEmpty)
        #expect(session.controlHint == "Voice match uncertain. Try again.")
        voice.receiveCaption("Open a new tab",final:true,features:same)
        #expect(delivered == ["Open a new tab"])
        #expect(session.voiceSharing == .owner(store.profile))
    }

    @Test func enrolledShortAnswersUseOnlyTwoVerifiedTurnsOnTheCurrentMic() throws {
        let goal="Open Notes"
        var focus=VoiceFocus(owner)
        func sample(_ x:Float,_ y:Float,_ seconds:Double) throws -> VoiceFeatures {
            var values=[Float](repeating:0,count:256)
            values[0]=x;values[1]=y;values[2]=sqrt(max(0,1-x*x-y*y))
            let v=try #require(VoiceVector(values))
            return VoiceFeatures(whole:v,leading:seconds>=1 ? v:nil,trailing:seconds>=1 ? v:nil,seconds:seconds)
        }
        let answer=try sample(0.31,0.7,0.58)
        let first=try sample(0.60,0.80,1.6)
        let second=try sample(0.64,0.76,1.4)
        func assess(_ clip:VoiceFeatures)->VoiceFocus.Result {
            focus.assess("Right",features:clip,personal:false,answering:true)
        }
        #expect(assess(answer) == .otherSpeaker)
        for clip in [first,first,answer,features(1),features(0,end:1)] {
            _=focus.learn(goal,features:clip)
        }
        _=focus.learn("I told him to open Notes",features:second)
        #expect(assess(answer) == .otherSpeaker)
        _=focus.learn(goal,features:second)
        #expect(assess(answer) == .pass)
        #expect(focus.assess("Right",features:answer,personal:false) == .otherSpeaker)
        #expect(focus.assess("Open Notes",features:answer,personal:false,answering:true) == .otherSpeaker)
        #expect(focus.reference?.center == owner.center)
        // Neither the second nor the third match can revoke the baseline.
        let priorMatch=try sample(0.34,0,0.70)
        #expect(assess(priorMatch) == .pass)
        let unrelated=try sample(0.35,0,0.90)
        #expect(assess(unrelated) == .otherSpeaker)
        let wrong=try sample(0.08,0.99,0.58)
        #expect(assess(wrong) == .otherSpeaker)
        #expect(assess(features(0,end:1)) == .multipleSpeakers)
        #expect(focus.assess("Right",features:answer,personal:true,answering:true) == .conversation)
        var handoff=focus
        _=handoff.setGuest(true)
        _=handoff.setGuest(false)
        #expect(handoff.assess("Right",features:answer,personal:false,answering:true) == .otherSpeaker)
        focus.changeInput()
        #expect(assess(answer) == .otherSpeaker)
    }

    @Test func changingToneNeedsTwoClearRequestsAndAgreementAtBothEnds() throws {
        let request="Open a new tab"
        var focus=VoiceFocus()
        let varied=turn(0.51,0.49,0.62)
        func verdict(_ sample:VoiceFeatures)->VoiceFocus.Result {
            focus.assess(request,features:sample,personal:false)
        }
        #expect((varied.consistency ?? 1)<0.32)
        #expect(verdict(varied) == .multipleSpeakers)
        let uncertain=focus.learn(request,features:varied)
        let first=focus.learn(request,features:features(0))
        #expect(!uncertain && first && verdict(varied) == .multipleSpeakers)
        var values=[Float](repeating:0,count:256)
        values[0]=0.96; values[4]=0.28
        let v=try #require(VoiceVector(values))
        let clear=VoiceFeatures(whole:v,leading:v,trailing:v,seconds:1.6)
        _=focus.learn("I told him to open Notes",features:clear)
        _=focus.learn(request,features:features(0))
        _=focus.learn(request,features:features(1))
        _=focus.learn(request,features:varied)
        #expect(verdict(varied) == .multipleSpeakers)
        #expect(verdict(clear) == .pass)
        let changed=focus.learn("Open Notes",features:clear)
        #expect(!changed && focus.reference?.center == vector(0))
        #expect(verdict(varied) == .pass)
        #expect(verdict(turn(0.49,0.51,0.62)) == .pass)
        // First reference alone agrees, the corroborating one does not.
        #expect(verdict(turn(0.451,0.60,0.80)) == .multipleSpeakers)
        #expect(verdict(turn(0.61,0.43,0.88)) == .multipleSpeakers)
        #expect(verdict(turn(0.51,0.49,0.43)) == .multipleSpeakers)
        #expect(verdict(turn(0.45,0.45,0.80)) == .multipleSpeakers)
        let brief=VoiceFeatures(whole:varied.whole,leading:varied.leading,trailing:varied.trailing,seconds:1.01)
        #expect(verdict(brief) == .multipleSpeakers)
        #expect(focus.assess(request,features:varied,personal:true) == .conversation)
        #expect(verdict(features(1)) == .otherSpeaker)
        focus.changeInput()
        _=focus.learn(request,features:features(0))
        #expect(verdict(varied) == .multipleSpeakers)
        var guest=VoiceFocus(owner,guest:true)
        _=guest.learn(request,features:features(0))
        _=guest.learn("Open Notes",features:clear)
        #expect(guest.assess(request,features:varied,personal:false) == .multipleSpeakers)
    }

    @Test func immediateRetryClearsUncertainSessionVoiceWithoutWakeName() async throws {
        let store = SettingsStore(defaults: Defaults())
        try #require(!store.enabled("addressVoice"))
        _ = store.set("effectSound","0")
        _ = store.set("spokenStatus","0")
        let session = ComposerSession()
        session.injectedWorld = SimulatedDesktop()
        session.canRecord = { true }
        var actions = [InstantCommand]()
        session.runInstant = { action in actions.append(action); return .init("Done") }
        let voice = listen(session,store,saved:false)
        defer { session.unbindLiveVoice() }

        // Learn one session voice before connecting the simulated shortcut handler.
        voice.receiveCaption("Open a new tab",final:true,features:features(0))
        try #require(session.voiceFocusTitle == "Session voice")
        var accepted = [String]()
        voice.onWords = { [weak voice] turn,text in
            accepted.append(text)
            session.acceptLocalFinal(text,turn:turn,store:store,accepted:voice?.acceptedDirective)
        }
        let words = "Reset the zoom"
        voice.receiveCaption(words,final:false,features:features(0))
        try #require(session.speaking && session.liveText == words)
        voice.receiveCaption(words,final:true,features:variableTone)
        try #require(accepted.isEmpty && session.controlHint == "Voice match uncertain. Try again.")
        #expect(session.activity.entries.first?.state.rawValue == "Voice match uncertain")
        #expect(session.liveText.isEmpty && !session.speaking && session.listeningStatus == "Listening")

        // Retry before yielding so the hint timer cannot clear the miss for us.
        voice.receiveCaption(words,final:false,features:features(0))
        #expect(session.speaking && session.liveText == words && accepted.isEmpty)
        voice.receiveCaption(words,final:true,features:features(0))
        #expect(accepted == [words] && session.controlHint == nil)
        #expect(session.liveText.isEmpty && !session.speaking)
        await session.waitForTask()
        #expect(actions == [.shortcut(.resetZoom)])
        #expect(session.autoAsk && session.mode == .recording && session.queuedSpeech.isEmpty)
        #expect(session.listeningStatus == "Listening" && session.controlHint == nil)
        session.expireControlHint()
        #expect(session.controlHint == nil)
        #expect(!session.activity.entries.contains { $0.state == .nameRequired })
    }

    @Test func ordinaryShortcutsReachTheComposerWithoutRequiringAnAddress() {
        let store = SettingsStore(defaults: Defaults())
        let session = ComposerSession()
        let voice = listen(session,store)
        defer { session.unbindLiveVoice() }
        var delivered = [String]()
        voice.onWords = { _,words in delivered.append(words) }
        let requests = ["Page down", "Reset the zoom", "Jump to the address bar"]
        #expect(!store.enabled("addressVoice"))
        for request in requests {
            #expect(NativeShortcut.request(request) != nil)
            #expect(voice.reception?(request,true).rejection == .background)
            voice.receiveCaption(request,final:true,features:features(0))
        }
        #expect(delivered == requests)
        #expect(session.controlHint == nil)
        voice.receiveCaption("I saw a film yesterday",final:true,features:features(0))
        #expect(session.controlHint == "Try a direct request")
        #expect(session.activity.entries.first?.state.tip?.contains("Cloudy") == false)
        voice.receiveCaption("She said page down",final:true,features:features(0))
        voice.receiveCaption("Page down",final:true,features:features(1))
        voice.receiveCaption("Jump to the address bar",final:true,features:features(0),personal:true)
        #expect(delivered == requests)
        #expect(store.set("addressVoice","1"))
        voice.receiveCaption("Page down",final:true,features:features(0))
        #expect(session.controlHint == "Say “Cloudy” before your request")
        #expect(delivered == requests)
        voice.receiveCaption("Cloudy, page down",final:true,features:features(0))
        #expect(delivered == requests + ["Cloudy, page down"])
    }

    @Test func onlyTheMatchedFinalReachesTheShortcutHandler() async {
        let store = SettingsStore(defaults: Defaults())
        _ = store.set("effectSound","0")
        _ = store.set("spokenStatus","0")
        let session = ComposerSession(respond:{ _,_,_ in
            Issue.record("A supported shortcut should not need a planner")
            return nil
        })
        let world = SimulatedDesktop()
        session.injectedWorld = world
        session.canRecord = { true }
        var actions = [InstantCommand]()
        session.runInstant = { action in actions.append(action); return .init("Done") }
        let voice = listen(session,store)
        defer { session.unbindLiveVoice() }
        voice.onWords = { [weak voice] turn,text in
            session.acceptLocalFinal(text,turn:turn,store:store,accepted:voice?.acceptedDirective)
        }
        let words = "Reset the zoom"
        voice.receiveCaption(words,final:false,features:features(0))
        voice.receiveCaption(words,final:true,features:features(0,end:1))
        await session.waitForTask()
        #expect(actions.isEmpty && !session.speaking)
        voice.receiveCaption(words,final:true,features:features(0))
        await session.waitForTask()
        #expect(actions == [.shortcut(.resetZoom)])
        #expect(world.frames == 0 && world.performed.isEmpty)
        #expect(session.mode == .recording && session.queuedSpeech.isEmpty)
    }
}
#endif
