#if SWIFT_PACKAGE
import AssistantCore
import Foundation
import Testing
@testable import DesktopAssistant

/// Pure policy and protocol fixtures. No recorder, key, socket or playback.
@MainActor struct VoiceRepliesTests {
    @Test func returningToASavedPaidVoiceStillRequiresExplicitConsent() throws {
        let preferences=PlannerMemoryDefaults()
        let store=SettingsStore(defaults:preferences)
        let session=ComposerSession()
        let profiles=AgentProfiles(owner:store.profile,defaults:preferences,credentials:AgentVault())
        session.hub=AgentHub(store:store,directory:URL(string:"memory://spoken-status"),profiles:profiles)
        try #require(session.hub?.profiles.choose(nil,localOnly:false)==true)
        #expect(ReplyActivation.choice(enabling:true,store:store,session:session) == .system)
        try #require(store.set("speechReply","Realtime API"))
        #expect(ReplyActivation.choice(enabling:true,store:store,session:session) == .confirmPaid)
        #expect(!store.enabled("spokenStatus"))
        #expect(ReplyActivation.choice(enabling:false,store:store,session:session) == .off)
    }

    @Test func releasedPushToTalkAcknowledgesWithoutASecondLiveSession() throws {
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        let session=ComposerSession()
        session.canRecord={true}
        var spoken=[String]()
        session.playSystemReply={spoken.append($0)}
        let prompt="Can you hear me?"
        session.acceptLocalFinal(prompt,turn:1,store:store,accepted:.task(prompt))
        #expect(spoken.isEmpty)
        try #require(store.set("spokenStatus","1"))
        session.acceptLocalFinal(prompt,turn:2,store:store,accepted:.task(prompt))
        #expect(spoken==["Yes, I can hear you."] && !session.autoAsk)
        session.canRecord={false}
        session.acceptLocalFinal(prompt,turn:3,store:store,accepted:.task(prompt))
        #expect(spoken.count==1)
    }

    @Test func replyModelsAndVoicesStaySeparateFromInputAndPlanner() throws {
        let name="Cloudy.Reply.Options."+UUID().uuidString
        let prefs=try #require(UserDefaults(suiteName:name))
        defer {prefs.removePersistentDomain(forName:name)}
        let store=SettingsStore(defaults:prefs)
        let planner=store.value("agent")
        #expect(RealtimeReplyOptions(store) == RealtimeReplyOptions())
        for model in RealtimeReplyModel.allCases {
            for voice in RealtimeVoice.allCases {
                #expect(store.set("replyModel",model.rawValue))
                #expect(store.set("replyVoice",voice.rawValue))
                let choice=RealtimeReplyOptions(SettingsStore(defaults:prefs))
                #expect(choice.model==model && choice.voice==voice)
                #expect(choice.endpoint.absoluteString=="wss://api.openai.com/v1/realtime?model="+model.rawValue)
                let raw=try ReplyAudio.message("Done.",voice:choice.voice)
                let json=try #require(try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:Any])
                let response=try #require(json["response"] as? [String:Any])
                let audio=try #require(response["audio"] as? [String:Any])
                let output=try #require(audio["output"] as? [String:Any])
                #expect(output["voice"] as? String == voice.rawValue)
                #expect(store.value("agent")==planner && store.value("speechInput")=="On this Mac")
                #expect(!store.enabled("spokenStatus") && store.value("speechReply")=="On this Mac")
            }
        }
        #expect(!store.set("replyModel","unlisted") && !store.set("replyVoice","unknown"))
    }

    @Test func explicitWelcomeRestartKeepsOtherProfilesAndNormalResume() throws {
        let name="Cloudy.Welcome."+UUID().uuidString
        let prefs=try #require(UserDefaults(suiteName:name))
        defer {prefs.removePersistentDomain(forName:name)}
        let first=UUID(),second=UUID()
        prefs.set(4,forKey:WelcomeProgress.key(for:first))
        prefs.set(3,forKey:WelcomeProgress.key(for:second))
        #expect(WelcomeProgress.start(profile:first,restart:false,defaults:prefs)==4)
        #expect(WelcomeProgress.start(profile:first,restart:true,defaults:prefs)==0)
        #expect(WelcomeProgress.start(profile:first,restart:false,defaults:prefs)==0)
        #expect(WelcomeProgress.start(profile:second,restart:false,defaults:prefs)==3)
    }

    @Test func hostedSpeechReadinessIsIndependentOfPlannerAndDisabledOutput() {
        #expect(SpeechKeyUse(live:false,clip:false,replies:false) == nil)
        let use=SpeechKeyUse(live:true,clip:false,replies:true)
        #expect(use?.status(nil).contains("Checking") == true)
        #expect(use?.status(.empty).contains("GPT Live") == true)
        #expect(use?.status(.empty).contains("Replies use System voice") == true)
        #expect(use?.status(.locked).contains("locked") == true)
        #expect(use?.status(.unavailable).contains("unavailable") == true)
        #expect(use?.status(.present) == "Saved in Keychain")
        let clip=SpeechKeyUse(live:false,clip:true,replies:false)
        #expect(clip?.status(.empty).contains("Recorded clip") == true)
        #expect(clip?.status(.empty).contains("System voice") == false)
    }

    @Test func briefReplyFallbackHasAReasonAndStaysInItsProfile() {
        struct Offline:Error {}
        let owner=UUID()
        #expect(VoiceFallback.Reason(CredentialIssue.missing) == .missingKey)
        #expect(VoiceFallback.Reason(CredentialIssue.locked) == .lockedKey)
        #expect(VoiceFallback.Reason(CredentialIssue.unavailable) == .unavailableKey)
        #expect(VoiceFallback.Reason(Offline()) == .service)
        var fallback=VoiceFallback(profile:owner,reason:.service)
        #expect(fallback.caption(for:owner) == "Using System voice")
        #expect(fallback.caption(for:UUID()) == nil)
        fallback.finish()
        #expect(fallback.caption(for:owner) == nil)
        #expect(fallback.message(for:owner)?.contains("System voice") == true)
        #expect(fallback.message(for:owner)?.contains("GPT Realtime was unavailable") == true)
        #expect(fallback.message(for:UUID()) == nil)
    }

    @Test func startsLocalVoicePreparationOnceAndOnlyForEnabledMacReplies() {
        var prep = LocalReplyPreparation()
        var count = 0
        for route in [VoiceReplyRoute.silent, .openAI, .silent] {
            prep.prepare(route) { count += 1 }
        }
        #expect(count == 0)
        prep.prepare(.mac) { count += 1 }
        prep.prepare(.mac) { count += 1 }
        prep.prepare(.openAI) { count += 1 }
        prep.prepare(.mac) { count += 1 }
        #expect(count == 1)
    }

    @Test func bothDefaultsStayLocalAndSpeechIsOptional() throws {
        for id in ["speechInput","speechReply"] {
            let row=try #require(SettingsRegistry.rows[id])
            #expect(row.initial=="On this Mac")
            #expect(row.accepts("OpenAI"))
            #expect(!row.accepts("Unknown"))
        }
        #expect(SettingsRegistry.rows["spokenStatus"]?.initial=="0")
        #expect(VoiceReplyRoute.choose(enabled:false,choice:"OpenAI",hosted:true) == .silent)
        #expect(VoiceReplyRoute.choose(enabled:true,choice:"OpenAI",hosted:false) == .mac)
        #expect(VoiceReplyRoute.choose(enabled:true,choice:"On this Mac",hosted:true) == .mac)
        #expect(VoiceReplyRoute.choose(enabled:true,choice:"",hosted:true) == .mac)
        #expect(VoiceReplyRoute.choose(enabled:true,choice:"OpenAI",hosted:true) == .openAI)
    }

    @Test func automaticClipsRequireExplicitInputConsentAndOriginalProfile() {
        let owner=UUID(),other=UUID()
        let clip=VoiceClipConsent(profile:owner,automatic:true)
        #expect(clip.permits(owner:owner,current:owner,hosted:true,input:"OpenAI"))
        for input in ["On this Mac","","Unknown"] {
            #expect(!clip.permits(owner:owner,current:owner,hosted:true,input:input))
        }
        for automatic in [true,false] {
            let request=VoiceClipConsent(profile:owner,automatic:automatic)
            #expect(!request.permits(owner:owner,current:owner,hosted:false,input:"OpenAI"))
            #expect(!request.permits(owner:nil,current:owner,hosted:true,input:"OpenAI"))
            #expect(!request.permits(owner:other,current:owner,hosted:true,input:"OpenAI"))
            #expect(!request.permits(owner:owner,current:other,hosted:true,input:"OpenAI"))
        }
        let manual=VoiceClipConsent(profile:owner,automatic:false)
        #expect(manual.permits(owner:owner,current:owner,hosted:true,input:"On this Mac"))
    }

    @Test func releaseAndStopCannotSubmitTwiceOrReviveRevokedConsent() {
        let owner=UUID()
        let consent=VoiceClipConsent(profile:owner,automatic:true)
        var pending:VoiceClipConsent?=consent
        func claim(_ enabled:Bool)->VoiceClipConsent? {
            VoiceClipConsent.claim(&pending,owner:owner,current:owner,hosted:enabled,input:"OpenAI")
        }
        #expect(claim(true)==consent)
        #expect(claim(true)==nil)
        pending=consent
        #expect(claim(false)==nil)
        #expect(claim(true)==nil)
    }

    @Test func replyRequestContainsOnlyBoundedText() throws {
        #expect(VoiceReplyRoute.excerpt("   ") == nil)
        #expect(VoiceReplyRoute.excerpt("API key: example") == nil)
        #expect(VoiceReplyRoute.excerpt(String(repeating:"x",count:115))?.count == 100)
        let line="Saved “Friday”\nDone."
        let message=try ReplyAudio.message(line)
        let json=try #require(try JSONSerialization.jsonObject(with:Data(message.utf8)) as? [String:Any])
        let response=try #require(json["response"] as? [String:Any])
        let input=try #require(response["input"] as? [[String:Any]])
        let content=try #require(input.first?["content"] as? [[String:String]])
        #expect(ReplyAudio.endpoint.scheme == "wss")
        #expect(ReplyAudio.endpoint.host == "api.openai.com")
        #expect(json["type"] as? String == "response.create")
        #expect(response["conversation"] as? String == "none")
        #expect(response["output_modalities"] as? [String] == ["audio"])
        #expect(input.count == 1)
        #expect(content == [["type":"input_text","text":line]])
        #expect(response["tools"] == nil)
    }

    @Test func incompleteOrChangedSpeechCannotPlay() throws {
        for (status,text) in [("cancelled","Done"),("incomplete","Done"),("failed","Done"),("completed","Something else")] {
            var audio=ReplyAudio()
            _=try audio.receive(Data(#"{"type":"response.output_audio.delta","delta":"AQI="}"#.utf8),expected:"Done")
            let transcript=try JSONSerialization.data(withJSONObject:["type":"response.output_audio_transcript.done","transcript":text])
            _=try audio.receive(transcript,expected:"Done")
            let done=try JSONSerialization.data(withJSONObject:["type":"response.done","response":["status":status]])
            #expect(throws:ReplyAudio.Failure.self) {
                _=try audio.receive(done,expected:"Done")
            }
        }
    }

    @Test func onlyCompletedMatchingReplyIsFramedForPlayback() throws {
        var audio=ReplyAudio()
        for event in [#"{"type":"response.output_audio.delta","delta":"AQI="}"#,
                      #"{"type":"response.output_audio.done"}"#,
                      #"{"type":"response.output_audio_transcript.done","transcript":"Done."}"#] {
            let result=try audio.receive(Data(event.utf8),expected:"Done")
            #expect(result == nil)
        }
        let done=Data(#"{"type":"response.done","response":{"status":"completed"}}"#.utf8)
        let result=try audio.receive(done,expected:"Done")
        let bytes=try #require(result)
        #expect(bytes.count == 46)
        #expect(bytes.starts(with:Data("RIFF".utf8)))
        #expect(bytes.suffix(2) == Data([1,2]))
    }
}
#endif
