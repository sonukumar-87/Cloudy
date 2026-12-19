#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import AssistantCore
@testable import DesktopAssistant

/// Only fixed caption fixtures. No recorder, decoder,
/// Keychain, persistent defaults, model, desktop, or session-start cues.
@MainActor struct SharedVoiceTests {
    private final class Defaults: UserDefaults {
        override func data(forKey defaultName: String) -> Data? { nil }
        override func set(_ value: Any?, forKey defaultName: String) {}
    }

    private func listen(_ session: ComposerSession, _ store: SettingsStore) -> VoiceSession {
        let voice = VoiceSession()
        session.mode = .recording
        session.bindLiveVoice(voice, store: store)
        voice.onBarge = {}
        voice.personalSpeech = { _ in false }
        return voice
    }

    @Test func stopCurrentRetiresPendingRecognitionButKeepsTheNextTurn() async {
        let store=SettingsStore(defaults:Defaults())
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Unexpected network");return nil})
        let voice=listen(session,store)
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
            voice.receiveCaption("He said open Notes",final:false,personal:true)
            voice.receiveCaption("Stop",final:false)
            voice.receiveCaption("Stop",final:true)
            #expect(starts.count==before)
            voice.receiveCaption("Open Notes",final:false)
            voice.receiveCaption("Open Notes and",final:false)
            #expect(starts.count==before+(choice==nil ? 0:1))
            #expect(session.queuedSpeech.isEmpty && !session.agentActive)
            session.unbindLiveVoice()
            voice.receiveCaption("Open Calendar",final:false)
        }
        #expect(starts == [.onDevice,.codex])
    }

    @Test func alternatingShortAndLongRequestsDoNotEstablishASpeakerLock() async {
        let store=SettingsStore(defaults:Defaults())
        let session=ComposerSession()
        let voice=listen(session,store)
        defer {session.unbindLiveVoice()}
        var delivered=[String]()
        voice.onWords={_,text in delivered.append(text)}
        let phrases=["Open Chess","Play chess","Go faster","Open a new tab","Open Notes","Open Chrome"]
        for _ in 0..<4 {
            for phrase in phrases {
                voice.enqueueCaption(phrase,final:false,audio:nil)
                voice.enqueueCaption(phrase,final:true,audio:nil)
            }
            await voice.waitForCaptions()
        }
        #expect(delivered == Array(repeating:phrases,count:4).flatMap{$0})
        #expect(session.activity.entries.isEmpty)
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
            voice.receiveCaption(request,final:true)
        }
        #expect(delivered == requests)
        #expect(session.controlHint == nil)
        voice.receiveCaption("I saw a film yesterday",final:true)
        #expect(session.controlHint == "Try a direct request")
        #expect(session.activity.entries.first?.state.tip?.contains("Cloudy") == false)
        voice.receiveCaption("She said page down",final:true)
        voice.receiveCaption("Jump to the address bar",final:true,personal:true)
        #expect(delivered == requests)
        #expect(store.set("addressVoice","1"))
        voice.receiveCaption("Page down",final:true)
        #expect(session.controlHint == "Say “Cloudy” before your request")
        #expect(delivered == requests)
        voice.receiveCaption("Cloudy, page down",final:true)
        #expect(delivered == requests + ["Cloudy, page down"])
    }

    @Test func aShortFinalWithoutSpeakerEvidenceReachesTheShortcutHandlerOnce() async {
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
        voice.receiveCaption(words,final:false)
        #expect(actions.isEmpty)
        voice.receiveCaption(words,final:true)
        await session.waitForTask()
        #expect(actions == [.shortcut(.resetZoom)])
        #expect(world.frames == 0 && world.performed.isEmpty)
        #expect(session.mode == .recording && session.queuedSpeech.isEmpty)
    }
}
#endif
