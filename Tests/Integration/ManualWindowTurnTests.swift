#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct ManualWindowTurnTests {
    private struct NoCredentials:AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }

    // Hold the first observation until finish() cancels it. No planner receives a frame.
    @MainActor private final class HeldWindow:WindowSurface {
        func readWindow() async throws -> WindowSample {
            try await Task.sleep(for:.seconds(60))
            throw CancellationError()
        }
        func press(_ index:Int) async throws {Issue.record("Unexpected press")}
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected write")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {}
    }

    @MainActor private final class Fixture {
        let window=WindowWorkspace.Choice(id:11,pid:21,name:"Preview",bundle:"com.apple.Preview")
        let goal="Read the invoice"
        let hub:AgentHub
        let session=ComposerSession(respond:{_,_,emit in emit("finish [answer] Ready\n",0);return nil})
        let desktop=SimulatedDesktop()
        var shortcuts=[InstantCommand]()

        init() {
            let memory=PlannerMemoryDefaults()
            let store=SettingsStore(defaults:memory)
            _=store.set("effectSound","0")
            _=store.set("spokenStatus","0")
            let profiles=AgentProfiles(owner:store.profile,defaults:memory,credentials:NoCredentials())
            hub=AgentHub(store:store,profiles:profiles){_ in HeldWindow()}
            hub.foregroundPID={24}
            hub.runningApps={[]}
            hub.findTarget={_ in Issue.record("Unexpected window lookup");throw WindowDispatch.Failure.missing}
            session.hub=hub
            session.canRecord={true}
            session.injectedWorld=desktop
            session.runInstant={ [weak self] action in self?.shortcuts.append(action);return .init("Done") }
        }
        func start(pinned:Bool) throws -> WindowAgent {
            // Agents → Run task bypasses ComposerSession.send, even for a pinned window.
            try #require(hub.store.value("workMode")=="Foreground") // Automatic
            if pinned {hub.pinned=window}
            return try hub.submit(goal,to:window,using:hub.profiles.selectedID)
        }
        func submit(_ text:String) async {
            session.acceptLocalFinal(text,turn:1,store:hub.store,accepted:.task(text))
            await session.waitForTask()
        }
    }

    @Test(arguments:["Hold on","Resume","Continue","After this, open a new tab","After this, explain the total"])
    func unpinnedControlsCannotTakeOverTheJobOrReachTheDesktop(_ text:String) async throws {
        let f=Fixture()
        defer {f.hub.shutdown()}
        let job=try f.start(pinned:false)
        let paused=text=="Resume" || text=="Continue"
        if paused {job.setPaused(true)}
        await f.submit(text)
        #expect(job.active && job.paused==paused && job.request==f.goal)
        #expect(f.hub.tasks.count==1 && f.hub.pinned==nil && f.hub.controlledTask==nil)
        #expect(f.session.queuedSpeech.isEmpty && !f.session.agentActive)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0)
    }

    @Test func cancelWithOnlyAnUnpinnedManualJobPointsToAgents() throws {
        let f=Fixture()
        defer {f.hub.shutdown()}
        let job=try f.start(pinned:false)
        f.session.mode = .recording
        f.session.acceptLocalFinal("Cancel",turn:1,store:f.hub.store,accepted:.cancel)
        #expect(job.active && job.request==f.goal && f.session.controlHint=="Stop in Agents")
        f.session.acceptLocalFinal("Stop everything",turn:2,store:f.hub.store,accepted:.clear)
        #expect(!job.active && f.session.controlHint=="Stopped")
    }

    @Test(arguments:[true,false])
    func cancelHintNamesOnlyTheStoppedAppWhenAnotherJobRemains(_ multiple:Bool) throws {
        let f=Fixture()
        defer {f.hub.shutdown()}
        let older=multiple ? try f.hub.submitAutomatic(f.goal,to:f.window) : nil
        let notes=WindowWorkspace.Choice(id:12,pid:22,name:"Notes · Sample document")
        let job=try f.hub.submitAutomatic("Read the note",to:notes)
        f.session.acceptLocalFinal("Cancel",turn:1,store:f.hub.store,accepted:.cancel)
        #expect(!job.active && f.hub.controlledTask === older)
        #expect(f.session.controlHint==(multiple ? "Stopped · Notes":"Stopped"))
    }

    @Test(arguments:[true,false])
    func completionHintNamesOnlyTheFinishedAppWhenAnotherJobRemains(_ multiple:Bool) async throws {
        let f=Fixture()
        defer {f.session.onTaskEnd={_,_,_ in};f.hub.shutdown()}
        if multiple {_=try f.start(pinned:false)}
        let notes=WindowWorkspace.Choice(id:12,pid:22,name:"Notes · Sample document")
        f.hub.pinned=notes
        let job=try f.hub.submit("Read the note",to:notes,using:f.hub.profiles.selectedID)
        await withCheckedContinuation { (ended:CheckedContinuation<Void,Never>) in
            f.session.onTaskEnd={_,_,_ in ended.resume()}
            job.finish(true,"Done")
        }
        #expect(f.session.controlHint==(multiple ? "Done · Notes":"Done"))
        #expect(f.hub.running==(multiple ? 1:0))
    }

    @Test func independentShortcutStillRunsBesideAnUnpinnedJob() async throws {
        let f=Fixture()
        defer {f.hub.shutdown()}
        let job=try f.start(pinned:false)
        await f.submit("Open a new tab")
        #expect(f.shortcuts==[.newTab] && f.desktop.frames==0)
        #expect(job.active && !job.paused && job.request==f.goal && f.session.queuedSpeech.isEmpty)
    }

    @Test(arguments:[true,false])
    func pinnedPanelJobReleasesItsFollowUpOnlyOnSuccess(success:Bool) async throws {
        let f=Fixture()
        defer {f.hub.shutdown()}
        let job=try f.start(pinned:true)
        let next="describe the button"
        await f.submit("After this, "+next)
        try #require(f.session.queuedSpeech==[next] && f.hub.tasks.count==1 && job.request==f.goal)
        job.finish(success,success ? "Done":"Could not verify the result")
        // Allow a completion observer to run without a second command waking the queue.
        if success {
            for _ in 0..<100 where f.hub.tasks.count==1 {try await Task.sleep(for:.milliseconds(5))}
            let followUp=try #require(f.hub.pinnedTask)
            #expect(f.hub.tasks.count==2 && followUp.id != job.id)
            #expect(followUp.target==f.window && followUp.request==next)
            followUp.finish(true,"Done")
        } else {
            #expect(f.hub.tasks.count==1 && f.hub.running==0)
        }
        #expect(f.hub.pinned==f.window && f.session.queuedSpeech.isEmpty && f.session.mayChangeDestination)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0)
    }
}
#endif
