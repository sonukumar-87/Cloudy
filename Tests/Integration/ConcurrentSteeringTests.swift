#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct ConcurrentSteeringTests {
    private struct NoCredentials:AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }

    // Keep jobs alive at their first observation, before any planner or input.
    @MainActor private final class HeldWindow:WindowSurface {
        func readWindow() async throws -> WindowSample {
            try await Task.sleep(for:.seconds(60))
            throw CancellationError()
        }
        func press(_ index:Int) async throws {Issue.record("Unexpected press")}
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected edit")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {}
    }

    @MainActor private final class Fixture {
        let chess=WindowWorkspace.Choice(id:1,pid:41,name:"Chess")
        let preview=WindowWorkspace.Choice(id:2,pid:42,name:"Preview · March")
        let store:SettingsStore
        let hub:AgentHub
        let session:ComposerSession
        let voice=VoiceSession()
        let desktop=SimulatedDesktop()
        var actions=[InstantCommand]()
        var duringOpen:(()->Void)?
        var accepted=0

        init(run:ComposerSession.Runner?=nil) {
            let memory=PlannerMemoryDefaults()
            session=ComposerSession(run:run,respond:{_,_,_ in Issue.record("Unexpected planner");throw CancellationError()})
            store=SettingsStore(defaults:memory)
            _=store.set("effectSound","0")
            _=store.set("spokenStatus","0")
            let profiles=AgentProfiles(owner:store.profile,defaults:memory,credentials:NoCredentials())
            hub=AgentHub(store:store,profiles:profiles){_ in HeldWindow()}
            hub.foregroundPID={99}
            hub.runningApps={[]}
            hub.findTarget={_ in Issue.record("Unexpected lookup");throw WindowDispatch.Failure.missing}
            session.hub=hub
            session.injectedWorld=desktop
            session.canRecord={true}
            session.capture={_ in Issue.record("Unexpected capture");throw CancellationError()}
            session.readScreen={_ in Issue.record("Unexpected screen read");throw CancellationError()}
            session.runInstant={ [weak self] action in
                guard let self else {throw CancellationError()}
                actions.append(action)
                if case .open=action {duringOpen?()}
                try Task.checkCancellation()
                return .init("Opened")
            }
            session.bindLiveVoice(voice,store:store,checkAccess:{_ in nil})
            voice.onWords={ [weak self] turn,text in
                guard let self else {return}
                accepted+=1
                session.acceptLocalFinal(text,turn:turn,store:store,accepted:voice.acceptedDirective)
            }
        }
        func say(_ text:String) {
            let before=accepted
            voice.receiveCaption(text,final:true)
            #expect(accepted==before+1,Comment(rawValue:text))
        }
        func close() {
            #expect(desktop.frames==0 && desktop.performed.isEmpty)
            session.unbindLiveVoice()
            hub.shutdown()
        }
    }

    @Test(arguments:[false,true])
    func namedStopRevokesGameBeforeOrDuringLookup(insideResolver:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        let older=try f.hub.submitAutomatic("Read the totals",to:f.preview)
        f.say("After this open a new tab")
        var entered=false
        f.hub.findTarget={ [weak f] request in
            guard let f else {throw CancellationError()}
            entered=true
            #expect(request.game?.deletingPathExtension().lastPathComponent=="Chess")
            f.say("Cancel Chess")
            #expect(Task.isCancelled)
            return f.chess // A late success must not attach a job.
        }
        f.say("Play chess")
        #expect(f.session.mode == .acting)
        f.say("After this go to the previous tab")
        #expect(f.session.queuedSpeech.count==2)
        f.say("Open Calculator")
        if !insideResolver {f.say("Stop the Chess task")}
        await f.session.waitForTask()
        #expect(entered==insideResolver)
        #expect(f.hub.tasks.count==1 && f.hub.controlledTask === older && older.active)
        #expect(f.session.queuedSpeech==["open a new tab"])
        #expect(f.actions == [.open("Calculator")] && f.session.mode == .recording)
    }

    @Test(arguments:["Cancel Chrome","Cancel Google Chrome","Cancel Chess","Cancel the “Chrome” task"])
    func unresolvedStopUsesOnlyTheResolvedAppOrAlias(_ words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let browser=WindowWorkspace.Choice(id:3,pid:43,name:"Google Chrome · Chess",bundle:"com.google.Chrome")
        let cancel=words=="Cancel Chrome" || words=="Cancel Google Chrome"
        f.hub.findTarget={ [weak f] request in
            let target=try request.choose([browser])
            f?.say("Go faster")
            f?.say("Pause")
            f?.say(words)
            return target
        }
        f.say("Open a new tab in Chrome while I work")
        await f.session.waitForTask()
        if cancel {
            #expect(f.hub.tasks.isEmpty && f.session.controlHint=="Stopped")
        } else {
            let job=try #require(f.hub.active(for:browser))
            #expect(job.paused && job.pace == .faster)
        }
        // A miss, pause or stop from that lookup cannot affect the next one.
        let board=f.chess
        f.hub.findTarget={try $0.choose([board])}
        f.say("Read the board in Chess in the background")
        await f.session.waitForTask()
        let game=try #require(f.hub.active(for:board))
        #expect(!game.paused && game.pace == .normal)
        #expect(f.actions.isEmpty && f.session.mode == .recording)
    }

    @Test func namedStopOfLiveSiblingLeavesPendingGameAlone() async throws {
        let f=Fixture()
        defer {f.close()}
        let older=try f.hub.submitAutomatic("Read the totals",to:f.preview)
        f.hub.findTarget={ [weak f] _ in
            guard let f else {throw CancellationError()}
            f.say("Cancel Preview")
            #expect(!older.active && !Task.isCancelled)
            return f.chess
        }
        f.say("Play chess")
        await f.session.waitForTask()
        #expect(f.hub.running==1 && f.hub.controlledTask?.target==f.chess)
        #expect(f.actions.isEmpty && f.session.mode == .recording)
    }

    @Test func resumeDuringLookupLeavesOlderPausedJobAlone() async throws {
        let f=Fixture()
        defer {f.close()}
        let older=try f.hub.submitAutomatic("Read the totals",to:f.preview)
        older.setPaused(true)
        let board=f.chess
        f.hub.findTarget={_ in board}
        f.say("Play chess")
        f.say("Pause")
        f.say("Resume")
        await f.session.waitForTask()
        let game=try #require(f.hub.active(for:board))
        #expect(!game.paused && older.paused && f.actions.isEmpty)
    }

    @Test(arguments:[false,true])
    func resumeReachesOnlyTheControlledGameDuringOpen(pausedBeforeLaunch:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        let older=try f.hub.submitAutomatic("Read the totals",to:f.preview)
        older.setPaused(true)
        let game=try f.hub.submitAutomatic("Play chess",to:f.chess)
        if pausedBeforeLaunch {f.say("Pause")}
        f.duringOpen={ [weak f] in
            guard let f else {return}
            #expect(f.session.mode == .acting && !f.session.agentActive)
            if !pausedBeforeLaunch {f.say("Pause")}
            #expect(game.paused)
            f.say("Resume")
            #expect(!game.paused && older.paused && !Task.isCancelled)
            #expect(f.session.mode == .acting && f.session.controlHint=="Resuming")
        }
        f.say("Open Calculator")
        await f.session.waitForTask()
        #expect(f.actions == [.open("Calculator")] && f.session.answer=="Opened")
        #expect(f.hub.controlledTask === game && !game.paused && older.paused)
        #expect(f.session.mode == .recording && f.session.queuedSpeech.isEmpty)
        // A later shortcut must not inherit the launch exception.
        f.say("Pause")
        f.say("Open a new tab")
        f.say("Resume")
        await f.session.waitForTask()
        #expect(game.paused && f.actions == [.open("Calculator"),.newTab])
    }

    @Test func heldResumeDuringLocalAppLaunchKeepsTheLaunch() async throws {
        var requests=[LocalRequest]()
        let f=Fixture(run:{request in requests.append(request);return .init("Opened locally")})
        defer {f.close()}
        f.session.unbindLiveVoice()
        try #require(f.store.set("localFast","1"))
        let game=try f.hub.submitAutomatic("Play chess",to:f.chess)
        game.setPaused(true)
        f.session.draft="Open Calculator on my Mac"
        f.session.send(f.store)
        #expect(f.session.mode == .acting && f.session.notice=="Opening app")
        f.session.acceptLocalFinal("Resume",turn:1,store:f.store,accepted:.task("Resume"))
        #expect(!game.paused && f.session.mode == .acting)
        await f.session.waitForTask()
        #expect(requests == [.app("Calculator")] && f.actions.isEmpty)
        #expect(f.session.answer=="Opened locally" && f.session.mode == .draft)
    }

    @Test func bareCancelDuringOpenStillTargetsTheForeground() async throws {
        let f=Fixture()
        defer {f.close()}
        let game=try f.hub.submitAutomatic("Play chess",to:f.chess)
        f.duringOpen={ [weak f] in
            f?.say("Cancel")
            #expect(Task.isCancelled && game.active)
        }
        f.say("Open Calculator")
        await f.session.waitForTask()
        #expect(f.actions == [.open("Calculator")] && f.session.answer.isEmpty)
        #expect(f.hub.controlledTask === game && f.session.mode == .recording)
        f.say("Cancel")
        #expect(!game.active && f.hub.running==0)
    }
}
#endif
