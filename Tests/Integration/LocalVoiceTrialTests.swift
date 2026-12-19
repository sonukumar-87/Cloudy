#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct LocalVoiceTrialTests {
    private final class Defaults:UserDefaults {
        override func data(forKey key:String)->Data? {nil}
        override func set(_ value:Any?,forKey key:String) {}
    }
    @Test func separatesFailuresAndAllowsTheNextCommand() async {
        let store=SettingsStore(defaults:Defaults())
        let trial=LocalVoiceTrial(),voice=VoiceSession()
        trial.bind(voice,store:store)
        defer {voice.stop()}
        voice.onReady()
        voice.meter(0.1)
        #expect(trial.signal && trial.ready && trial.count==0)
        voice.onLocalSpeech()
        voice.receiveCaption("Open Chess",final:false)
        #expect(trial.count==0)
        for phrase in ["Open Chess","Play chess","Faster","Open a new tab"] {
            voice.receiveCaption(phrase,final:true)
        }
        voice.receiveCaption("Open Notes",final:true)
        voice.receiveCaption("I saw a film yesterday",final:true)
        voice.receiveCaption("Can you open",final:true)
        voice.receiveCaption("Discuss it later",final:true,personal:true)
        voice.onEmptyResult()
        #expect(trial.accepted==5 && trial.partial==1 && trial.empty==1)
        #expect(trial.intent==2 && trial.count==9)
        voice.receiveCaption("Open a new tab",final:true)
        #expect(trial.accepted==6 && trial.count==10)
        #expect(!trial.summary.lowercased().contains("tab"))
        voice.receiveCaption("Stop listening",final:true)
        #expect(trial.ended && trial.count==10)
        voice.onWords(12,"Open Notes")
        voice.onEmptyResult()
        #expect(trial.accepted==6 && trial.count==10)
    }
    @Test func countdownStartsOnceAtReadinessAndMeterTracksCurrentInput() throws {
        let voice=VoiceSession(),trial=LocalVoiceTrial()
        trial.bind(voice,store:SettingsStore(defaults:Defaults()))
        defer {voice.stop()}
        #expect(trial.secondsLeft(at:.now)==nil)
        voice.meter(.nan)
        #expect(!trial.signal && trial.level==0)
        voice.meter(0.1)
        #expect(trial.signal && trial.level>0 && trial.level<=100)
        voice.meter(0)
        #expect(trial.signal && trial.level==0 && trial.count==0)
        voice.onReady()
        let start=try #require(trial.readyAt)
        voice.onReady()
        #expect(trial.readyAt==start)
        #expect(trial.secondsLeft(at:start)==60)
        #expect(trial.secondsLeft(at:start.advanced(by:.milliseconds(59_999)))==1)
        #expect(trial.secondsLeft(at:start.advanced(by:.seconds(60)))==0)
        #expect(trial.secondsLeft(at:start.advanced(by:.seconds(70)))==0)
    }
    @Test func endOfTrialKeepsDistinctReasonsWithoutWords() {
        let voice=VoiceSession(),trial=LocalVoiceTrial()
        trial.bind(voice,store:SettingsStore(defaults:Defaults()))
        defer {voice.stop()}
        voice.onReady()
        voice.onDeclined(.conversation,nil)
        voice.onDeclined(.pass,.indirect)
        voice.onDeclined(.pass,.name)
        voice.onDeclined(.pass,.incomplete)
        voice.onEmptyResult()
        voice.onWords(9,"Open "+String(repeating:"x",count:7800)+" and")
        #expect(trial.accepted==0 && trial.count==6)
        #expect(trial.partial==1 && trial.intent==3)
        #expect(trial.outcomes[.tooLong]==1)
        #expect(trial.summary.contains("Final captions 5"))
        for reason in trial.outcomes.keys {
            #expect(trial.summary.contains(reason.rawValue))
        }
        voice.onError("PrivateFixture")
        voice.onWords(10,"Open PrivateFixture")
        #expect(trial.failed && trial.count==6 && trial.accepted==0)
        #expect(!trial.summary.contains("PrivateFixture"))
        #expect(!trial.last.contains("PrivateFixture"))
    }
    @Test func wakeSettingIsRespectedAndTheCheckDoesNotSendOrChangeIt() {
        let store=SettingsStore(defaults:Defaults())
        #expect(store.set("addressVoice","1"))
        let voice=VoiceSession(),trial=LocalVoiceTrial()
        trial.bind(voice,store:store)
        defer {voice.stop()}
        voice.receiveCaption("Open Chess",final:true)
        #expect(trial.accepted==0 && trial.outcomes[.name]==1)
        #expect(trial.listeningMessage(seconds:5,requireName:true).contains("Wake name required"))
        voice.receiveCaption("Cloudy, open Chess",final:true)
        #expect(trial.accepted==1 && trial.intent==1 && store.enabled("addressVoice"))
        #expect(store.set("addressVoice","0"))
        voice.receiveCaption("Play chess",final:true)
        #expect(trial.accepted==2 && trial.intent==1 && !store.enabled("addressVoice"))
    }
    @Test func disablingWakeNameClearsTheReminderBeforeTheNextOfThirtyTwoTurns() {
        final class Memory:UserDefaults {
            var saved:Data?
            override func data(forKey key:String)->Data? {saved}
            override func set(_ value:Any?,forKey key:String) {saved=value as? Data}
        }
        let memory=Memory()
        let store=SettingsStore(defaults:memory)
        for key in ["spokenStatus","addressVoice"] { #expect(store.set(key,key=="spokenStatus" ? "0":"1")) }
        let voice=VoiceSession(),trial=LocalVoiceTrial()
        trial.bind(voice,store:store)
        defer {voice.stop()}
        voice.receiveCaption("Open Chess",final:true)
        #expect(trial.outcomes[.name]==1 && trial.accepted==0)
        #expect(store.set("addressVoice","0"))
        let changed=trial.listeningMessage(seconds:55,requireName:store.enabled("addressVoice"))
        #expect(changed.contains("Wake name optional") && changed.contains("Ready for the next request"))
        #expect(!changed.contains("Wake name required") && !changed.contains("Start with"))
        let commands=["Open Chess","Play chess","Open a new tab","Open Notes"]
        for index in 0..<32 {
            voice.receiveCaption(commands[index % commands.count],final:true)
            #expect(trial.accepted == index+1)
        }
        #expect(trial.count==33 && trial.outcomes[.name]==1)
        let restored=SettingsStore(defaults:memory)
        #expect(!restored.enabled("addressVoice") && !restored.enabled("spokenStatus"))
    }
    @Test func diagnosticOwnsMicrophoneUntilCancellation() async throws {
        let composer=ComposerSession(),store=SettingsStore(defaults:Defaults())
        let pending=VoiceDiagnostics.startCheck(session:composer) {}
        let task=try #require(pending)
        composer.canRecord={true}
        composer.voice(store)
        #expect(!composer.mayChangeVoiceInput && !composer.preparingVoice && !composer.busy)
        composer.cancelMicrophoneCheck?()
        #expect(task.isCancelled)
        await task.value
        #expect(composer.cancelMicrophoneCheck==nil)
        #expect(composer.mayChangeVoiceInput)

        let next=VoiceDiagnostics.startCheck(session:composer) {}
        let voluntary=try #require(next)
        await voluntary.value
        #expect(!voluntary.isCancelled)
        #expect(composer.cancelMicrophoneCheck==nil)
        #expect(composer.mayChangeVoiceInput)
    }
}
#endif
