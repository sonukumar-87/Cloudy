#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
import AssistantControl
@testable import DesktopAssistant

@MainActor struct ComposerFlowTests {
    @Test func recentActivityKeepsParallelJobsSeparateAndCalculatesMonotonicTimes() {
        final class Clock { var time = ContinuousClock.now }
        let clock=Clock()
        let work=RecentWork(now:{clock.time})
        let foreground=UUID(), background=UUID()
        work.begin(background,.window)
        work.begin(foreground,.desktop)
        work.pauseWindow(background,paused:true)
        clock.time += .milliseconds(154)
        work.action(foreground,step:1,captureMS:28)
        work.voiceMiss(.overlap)
        clock.time += .milliseconds(501)
        work.action(foreground,step:2,captureMS:13)
        work.finish(foreground,.finished,steps:2,calls:1)
        work.finish(foreground,.failed)
        work.action(foreground,step:5,captureMS:3)
        let item=work.entries.first{$0.id==foreground}
        #expect(item?.totalMS == 655 && item?.firstActionMS == 154 && item?.captureMS == 28)
        #expect(item?.steps == 2 && item?.calls == 1 && item?.state == .finished)
        #expect(work.entries.first?.state == .overlap)
        work.clearFinished()
        #expect(work.entries.map(\.id) == [background])
        #expect(work.entries.first?.waiting == true)
        work.pauseWindow(background,paused:false)
        work.finish(background,.stopped)
        #expect(work.entries.first?.waiting == false)
        #expect(work.entries.first?.state == .stopped)
        work.clearFinished()
        #expect(work.entries.isEmpty)
    }

    @Test func aBusyOfficeDoesNotEvictAnActiveTaskOrCountHandoffs() {
        let work=RecentWork()
        let id=UUID(),pass=UUID()
        work.begin(id,.window)
        work.begin(id,.window)
        work.begin(pass,.shortcut)
        work.handoff(pass)
        #expect(work.entries.count == 1)
        for _ in 0..<200 {work.voiceMiss(.mismatch)}
        #expect(work.entries.count == 60)
        #expect(work.entries.last?.id == id)
        work.finish(id,.question)
        #expect(work.entries.last?.state.needsAttention == true)
        work.clearFinished()
        #expect(work.entries.isEmpty)
    }

    @Test func statusAvoidsEdgesAndClearsAfterTerminalStates() {
        for height in [38.0,74.0,138.0] {
            let underBar = CursorCue.placement(compact:false,editorHeight:height,extra:0)
            #expect(underBar.x == 0 && underBar.y > height)
            let beside = CursorCue.placement(compact:true,editorHeight:height,extra:0)
            #expect(beside.x > 110 && beside.x+97 < 252)
            let answer = CursorCue.placement(compact:false,editorHeight:height,extra:300)
            #expect(answer.y+68 < 510)
        }
        #expect(CursorCue.listening.lifetime == nil)
        #expect(CursorCue.thinking.lifetime == nil)
        #expect(CursorCue.done.lifetime != nil)
        #expect(CursorCue.missing.lifetime != nil)
        #expect(CursorCue.error("No network").lifetime != nil)
    }

    @Test func noRelayoutDuringHover() {
        let session = ComposerSession()
        var layouts = 0
        var tips:[String?] = []
        session.relayout = { layouts += 1 }
        session.showHint = { tips.append($0) }
        for _ in 0..<100 {
            session.hint("Voice")
            session.hint("Voice")
            session.hint("Speed")
            session.hint(nil)
        }
        #expect(layouts == 0 && tips.count == 300)
        session.mode = .recording
        session.hint("Voice")
        #expect(session.hoverTip == nil)
    }
    private func isolated(_ body:(SettingsStore) async -> Void) async {
        let name = "local.desktopassistant.composer." + UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let store = SettingsStore(defaults:defaults)
        _ = store.set("effectSound","0")
        _ = store.set("localFast","1")
        await body(store)
    }

    @Test func typedActionSkipsNetworkAndOpensOnlyOnce() async {
        await isolated { store in
            var count = 0
            let session = ComposerSession(run:{ request in
                count += 1
                #expect(request == .app("Calculator"))
                return .init("Opened Calculator")
            },respond:{ _,_,_ in Issue.record("Unexpected network path"); return nil })
            session.draft = "Open Calculator"
            var states:[CursorCue?] = []
            session.cue = { states.append($0) }
            session.send(store)
            #expect(session.typedProgress && session.mode == .acting)
            #expect(session.activity.entries.first?.state == .running)
            session.send(store)
            await session.waitForTask()
            #expect(session.activity.entries.count == 1)
            #expect(session.activity.entries.first?.state == .finished)
            #expect(count == 1)
            #expect(session.draft.isEmpty && session.mode == .draft)
            #expect(session.actionSummary == "Opened Calculator")
            #expect(session.timing.contains("ms"))
            #expect(states == [.working,.done])
            session.clearTray()
            #expect(states == [.working,.done,nil])
        }
    }

    @Test(arguments:["Can you open Photo Booth?", "Can you open the webcam?", "Hey Cloudy, could you open PhotoBooth for me, please?", "Can you please open up the Photo Booth app on my Mac?", "Can you open Photo Booth for me?", "Can you open the web cam?", "Can you open Photo Booth on my screen?", "Can you open Photo Booth, please?", "Can you open Photo Booth for me please?", "Can you open photo booth", "Can you open Photo Booth?\n"])
    func photoBoothResolvesInstalledBundle(_ sentence:String) async {
        await isolated { store in
            for spoken in [false,true] {
                var actions:[LocalRequest] = []
                let session = ComposerSession(run:{ action in
                    actions.append(action)
                    if case let .app(name) = action {
                        #expect(InstalledApp.resolve(name).flatMap { Bundle(url:$0)?.bundleIdentifier } == "com.apple.PhotoBooth")
                    }
                    return .init("Opened Photo Booth")
                },respond:{ _,_,_ in Issue.record("Sent a direct launch to text"); return nil })
                session.canRecord = { true }
                if spoken {
                    session.mode = .transcribing
                    session.acceptTranscript(sentence,ask:true,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
                } else {
                    session.draft = sentence
                    session.send(store)
                }
                await session.waitForTask()
                #expect(actions.count == 1)
                #expect(session.draft.isEmpty)
            }
        }
    }

    @Test func spokenActionRunsFromTranscriptWithoutReturn() async {
        await isolated { store in
            var requests:[LocalRequest] = []
            let session = ComposerSession(run:{ action in
                requests.append(action)
                return .init("Opened matching video")
            },respond:{ _,_,_ in Issue.record("Unexpected chatbot"); return nil })
            session.canRecord = { true }
            session.mode = .transcribing
            session.acceptTranscript("Hello, can you hear me? Play Sunrise by Example Studio on YouTube.",ask:true,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
            #expect(session.voiceTask && session.isCompact(store))
            await session.waitForTask()
            #expect(requests == [.youtube("Sunrise by Example Studio",play:true)])
            #expect(session.draft.isEmpty)
        }
    }

    @Test func editAndExistingDraftNeverRunCommands() async {
        await isolated { store in
            for (draft,ask,visible) in [("",false,true),("Notes",true,true),("",true,false)] {
                let session = ComposerSession(run:{ _ in Issue.record("Unexpected action"); throw CancellationError() },
                                              respond:{ _,_,_ in Issue.record("Unexpected model request"); return nil })
                session.canRecord = { visible }
                session.mode = .transcribing
                session.draft = draft
                session.acceptTranscript("Open Calculator",ask:ask,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
                await session.waitForTask()
                #expect(session.mode == .draft)
                #expect(session.draft == (draft.isEmpty ? "" : "Notes ") + "Open Calculator")
            }
        }
    }

    @Test func finalAnswerIsNeverReinterpretedAsAnAction() async {
        await isolated { store in
            let world = SimulatedDesktop()
            let session = ComposerSession(run:{ _ in Issue.record("Reinterpreted reply"); throw CancellationError() },
                respond:{ _,input,delta in
                    #expect(input.image != nil)
                    #expect(input.agentInstructions != nil)
                    delta("finish Open ",15)
                    delta("Calculator",25)
                    return "default"
                })
            session.injectedWorld = world
            session.draft = "What should I type?"
            session.send(store)
            await session.waitForTask()
            #expect(world.performed.isEmpty)
            #expect(session.answer == "Open Calculator" && session.draft.isEmpty)
        }
    }

    @Test func stopCancelsQueuedAction() async {
        await isolated { store in
            let session = ComposerSession(run:{ _ in Issue.record("Action after stop"); throw CancellationError() },
                                          respond:{ _,_,_ in Issue.record("Unexpected model request"); return nil })
            session.draft = "Open Calculator"
            session.send(store)
            session.stop()
            await Task.yield()
            #expect(session.draft == "Open Calculator" && !session.busy)
        }
    }

    @Test func aLocalOnlyRefusalSurvivesForegroundRecoveryWithoutAnotherDispatch() async {
        await isolated { store in
            var attempts = 0
            let session = ComposerSession(respond: { _,_,_ in
                attempts += 1
                throw WindowPlanError.localOnly
            })
            let world = SimulatedDesktop()
            session.injectedWorld = world
            session.draft = "Explain gravity"
            session.send(store)
            await session.waitForTask()
            #expect(attempts == 1 && world.performed.isEmpty)
            #expect(session.notice == WindowPlanError.localOnly.errorDescription)
            #expect(session.mode == .draft && session.draft == "Explain gravity")
        }
    }

    @Test func lostConnectionRetainsTextAndNotice() async {
        await isolated { store in
            let session = ComposerSession(respond:{ _,_,delta in
                delta("click",10)
                throw URLError(.networkConnectionLost)
            })
            let world = SimulatedDesktop()
            session.injectedWorld = world
            session.draft = "Explain gravity"
            session.send(store)
            await session.waitForTask()
            #expect(session.connectionIssue == "Connection lost")
            #expect(session.draft == "Explain gravity")
            session.expand(true)
            #expect(session.answer.isEmpty && !session.notice.isEmpty && world.performed.isEmpty)
        }
    }
}
#endif
