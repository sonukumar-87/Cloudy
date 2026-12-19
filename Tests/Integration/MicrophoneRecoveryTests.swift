#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantPermissions
@testable import AssistantCore
@testable import DesktopAssistant

/// Exercise the caption and device-failure boundaries without opening a recorder.
@MainActor struct MicrophoneRecoveryTests {
    private func bind(_ session:ComposerSession,_ store:SettingsStore)->VoiceSession {
        session.canRecord={true}
        session.mode = .recording
        let input=VoiceSession()
        session.bindLiveVoice(input,store:store)
        input.onBarge={}
        input.onWords={ [weak session,weak input] turn,text in
            session?.acceptLocalFinal(text,turn:turn,store:store,accepted:input?.acceptedDirective)
        }
        return input
    }

    @Test func stallRetryIsLimitedToOnePerFifteenSeconds() {
        var recovery=ComposerSession.InputRecovery()
        let start=ContinuousClock.now
        let retries=[0,14999,15000].map {recovery.retry(at:start.advanced(by:.milliseconds($0)))}
        #expect(retries==[true,false,true])
    }

    @Test(arguments:[false,true])
    func deviceLossOrMuteKeepsProgressAndDrainsAcceptedTurnsExactlyOnce(_ mute:Bool) async {
        await AgentLoopTests().usingStore { store in
            let world=SimulatedDesktop()
            var requests=[String](),shortcuts=[InstantCommand]()
            let session=ComposerSession(respond:{ _,trial,emit in
                requests.append(trial.text)
                emit(requests.count==1 ? "move 30,25\ninspect" : "finish [answer] Reviewed",0)
                return nil
            })
            session.injectedWorld=world
            session.taskDuration = .seconds(3)
            session.runInstant={command in shortcuts.append(command);return .init("Done")}
            let input=bind(session,store)
            defer {session.stop()}
            world.afterCommand={ [weak session] _,_ in
                guard let session else {return}
                input.receiveCaption("After this open a new tab",final:true)
                input.receiveCaption("After this explain the selection",final:true)
                input.receiveCaption("Cloudy, stop",final:false)
                #expect(session.speaking && session.agentActive)
                let expected=["open a new tab","explain the selection"]
                #expect(session.queuedSpeech==expected)
                if mute {session.voice(store)}
                else {session.inputRecoveryFailed(input,permission:nil)}
                #expect(session.agentActive && session.mode == .acting)
                #expect(!session.speaking && !session.autoAsk && session.liveText.isEmpty)
                #expect(session.queuedSpeech==expected && shortcuts.isEmpty)
                // Neither a delayed final nor another failure can replay or cancel work.
                input.receiveCaption("Stop everything",final:true)
                session.inputRecoveryFailed(input,permission:nil)
            }
            input.receiveCaption("Describe the schedule",final:true)
            await session.waitForTask()
            #expect(world.performed.map(\.kind)==[.move])
            #expect(requests.count==3)
            #expect(requests.prefix(2).allSatisfy{$0.hasPrefix("Current user request \"Describe the schedule\"")})
            #expect(requests.last?.hasPrefix("Current user request \"explain the selection\"")==true)
            #expect(shortcuts==[.newTab] && session.queuedSpeech.isEmpty)
            #expect(session.mode == .draft && !session.autoAsk)
        }
    }

    @Test(arguments:[false,true])
    func acceptedRedirectWaitsForHandoffAndStillHonorsStop(_ stop:Bool) async {
        await AgentLoopTests().usingStore { store in
            var requests=[String]()
            let session=ComposerSession(respond:{ _,trial,emit in
                requests.append(trial.text)
                emit("finish [answer] Reviewed",0)
                return nil
            })
            session.injectedWorld=SimulatedDesktop()
            let input=bind(session,store)
            defer {session.stop()}
            // Stay on the same actor turn until the cancelled task's handoff
            // owns the replacement. Recovery must not run it a second way.
            session.receiveSpokenTurn("Review the chart",store:store)
            let replacement="Actually explain the selection"
            input.receiveCaption(replacement,final:true)
            session.inputRecoveryFailed(input,permission:nil)
            #expect(requests.isEmpty && session.queuedSpeech==[replacement])
            if stop {session.stop()}
            await session.waitForTask()
            #expect(requests.count==(stop ? 0:1))
            if !stop {#expect(requests.first?.hasPrefix("Current user request \"Actually explain the selection\"")==true)}
            #expect(session.queuedSpeech.isEmpty && !session.busy)
        }
    }

    @Test(arguments:[false,true])
    func failedReopenOrMuteCannotResumeAPausedCheckpoint(_ mute:Bool) async {
        await AgentLoopTests().usingStore { store in
            _=store.set("steps","2.0")
            let world=SimulatedDesktop()
            var requests=[String]()
            let session=ComposerSession(respond:{ _,trial,emit in
                requests.append(trial.text)
                emit(requests.count<=2 ? "inspect" : "finish [answer] Reviewed",0)
                return nil
            })
            session.injectedWorld=world
            let input=bind(session,store)
            defer {session.stop()}
            session.receiveSpokenTurn("Keep reviewing the moves",store:store)
            await session.waitForTask()
            input.receiveCaption("After this explain the selection",final:true)
            let label=session.pauseLabel
            if mute {session.voice(store)}
            else {
                input.suspendInput()
                session.inputRecoveryFailed(input,permission:nil)
            }
            await session.waitForTask()
            #expect(session.pausedRequest=="Keep reviewing the moves" && session.pauseLabel==label)
            #expect(session.queuedSpeech==["explain the selection"] && requests.count==2)
            #expect(!session.autoAsk && !session.agentActive && session.mode == .draft)
            session.resumeControl(store)
            await session.waitForTask()
            #expect(requests.count==4)
            #expect(requests.dropFirst(2).first?.contains("Previous batches: 2")==true)
            #expect(requests.last?.hasPrefix("Current user request \"explain the selection\"")==true)
            #expect(session.pausedRequest==nil && session.queuedSpeech.isEmpty)
        }
    }

    @Test func incompleteReplacementStaysPausedAndCannotJoinTheNextInput() async {
        await AgentLoopTests().usingStore { store in
            let session=ComposerSession()
            session.injectedWorld=SimulatedDesktop()
            let input=bind(session,store)
            defer {session.stop()}
            session.receiveSpokenTurn("Review the chart",store:store)
            input.receiveCaption("Close it and open the",final:true)
            #expect(session.pausedRequest=="Review the chart" && !session.liveText.isEmpty)
            session.inputRecoveryFailed(input,permission:nil)
            #expect(session.pausedRequest=="Review the chart" && session.pauseLabel != "Listening")
            #expect(session.liveText.isEmpty && session.queuedSpeech.isEmpty && !session.agentActive)
            let replacement=bind(session,store)
            session.inputRecoveryFailed(input,permission:.microphone)
            input.receiveCaption("Resume",final:true)
            replacement.receiveCaption("Friday",final:true)
            #expect(session.autoAsk && session.permissionNeeded==nil)
            #expect(session.pausedRequest=="Review the chart" && session.queuedSpeech.isEmpty)
        }
    }

    @Test(arguments:["revoked","hidden","stop listening"])
    func lossOfAuthorityAndStopStillDiscardTheQueue(_ reason:String) async {
        await AgentLoopTests().usingStore { store in
            let session=ComposerSession()
            session.injectedWorld=SimulatedDesktop()
            let input=bind(session,store)
            session.receiveSpokenTurn("Review the chart",store:store)
            session.receiveSpokenTurn("Describe the selection",store:store)
            #expect(session.agentActive && session.queuedSpeech.count==1)
            switch reason {
            case "revoked":session.inputRecoveryFailed(input,permission:.microphone)
            case "hidden":
                session.canRecord={false}
                session.inputRecoveryFailed(input,permission:nil)
            default:input.receiveCaption("Stop listening",final:true)
            }
            #expect(!session.agentActive && !session.autoAsk && !session.busy)
            #expect(session.pausedRequest==nil && session.queuedSpeech.isEmpty)
            let expected:Capability? = reason=="revoked" ? .microphone:nil
            #expect(session.permissionNeeded==expected)
        }
    }
}
#endif
