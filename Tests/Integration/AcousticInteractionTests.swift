#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct AcousticInteractionTests {
    @Test func foregroundEvidenceIsRequiredAfterLaunch() async throws {
        var waits=[Int]()
        let now=try await MacActions.awaitActivation(target:17,front:{17},sleep:{waits.append($0)})
        #expect(now && waits.isEmpty)
        var sequence:[Int32?]=[nil,71,17]
        let eventual=try await MacActions.awaitActivation(target:17,front:{sequence.removeFirst()},sleep:{waits.append($0)})
        #expect(eventual && waits==[12,24])
        let other=try await MacActions.awaitActivation(target:17,front:{71},sleep:{_ in})
        #expect(!other)
    }

    @Test func liveQuestionUsesNoModelOrScreenAndNextRequestWorks() async {
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        _=store.set("spokenStatus","0")
        let composer=ComposerSession(respond:{_,_,_ in Issue.record("Unexpected planner");throw AgentFailure.invalid})
        composer.canRecord={true}
        composer.capture={_ in Issue.record("Unexpected screenshot");throw AgentFailure.invalid}
        var actions=[InstantCommand]()
        composer.runInstant={actions.append($0);return .init("Opened")}
        let input=VoiceSession()
        composer.bindLiveVoice(input,store:store)
        defer {composer.unbindLiveVoice();input.stop()}
        var delivered=[Int]()
        input.onWords={ [weak input] turn,words in
            delivered.append(turn)
            composer.acceptLocalFinal(words,turn:turn,store:store,accepted:input?.acceptedDirective)
        }
        for phrase in ["Can you hear me?", "Hey Cloudy, can you hear me now?", "Are you listening?"] {
            #expect(SpokenInstruction(phrase).microphoneCheck)
            #expect(await !SpeechAudience.shared.soundsPersonal(phrase))
            input.receiveCaption(phrase,final:true)
        }
        #expect(delivered==[1,2,3] && actions.isEmpty && composer.queuedSpeech.isEmpty)
        #expect(VoiceIntent.check("Can you hear me?",requireName:true) == .ignore)
        input.receiveCaption("Open Notes",final:true)
        await composer.waitForTask()
        #expect(delivered==[1,2,3,4] && actions == [.open("Notes")])
        #expect(composer.autoAsk)
    }

    @Test(arguments:["Write can you hear me","Can you hear me and open Notes?",
                     "He said can you hear me","Can you hear me? Play chess.",
                     "“Can you hear me?”","Tell them I'm listening","Can you see me?"])
    func neverExtractACheckFromContent(_ text:String) {
        #expect(!SpokenInstruction(text).microphoneCheck)
    }

    private struct Room {
        var gate=LiveSpeechGate(),levels=SpeechLevels()
        var cursor=0,finals=[Bool]()
        mutating func feed(_ rms:Double,_ ms:Int) {
            let end=cursor+ms*16
            while cursor<end {
                let next=min(end,cursor+gate.windowSamples)
                let result=levels.observe(rms,samples:next-cursor,activity:gate)
                if case let .quiet(_,flush)=gate.hear(result.signal,samples:cursor..<next,confirmedPrefix:levels.confirmedPrefix) {
                    finals.append(flush)
                }
                cursor=next
            }
        }
        mutating func calibrate() {
            for _ in 0..<8 {
                feed(0.010,400)
                gate.emptyPreview(endingAt:cursor)
            }
            finals.removeAll()
        }
    }
    @Test func confirmedBriefWordGetsItsRealDurationButASingleTickDoesNot() {
        for duration in [10,60] {
            var room=Room()
            room.calibrate()
            #expect(room.gate.idle)
            room.feed(0.020,60)
            room.feed(0.010,30)
            room.feed(0.020,duration)
            room.feed(0.010,400)
            #expect(room.finals == [duration==60])
        }
    }
    @Test func quieterChangingRoomRearmsAfterThreeTurns() {
        var room=Room()
        room.calibrate()
        for _ in 0..<3 {room.feed(0.023,300);room.feed(0.010,420)}
        for _ in 0..<50 {room.feed(0.005,10);room.feed(0.007,10)}
        #expect(room.gate.idle)
        room.feed(0.012,280)
        room.feed(0.006,400)
        #expect(room.finals == [true,true,true,true])
    }
}
#endif
