#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
import AssistantPermissions
import AssistantShortcutKit
@testable import DesktopAssistant

@MainActor struct WindowFollowUpTests {
    private final class Memory:UserDefaults {
        override func data(forKey key:String)->Data? {nil}
        override func set(_ value:Any?,forKey key:String) {}
    }
    private struct NoCredentials:AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }
    // Keep each observation pending until the test completes or cancels its job.
    // No window, desktop input, model, or credential is needed.
    @MainActor private final class Held:WindowSurface {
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
        let preview=WindowWorkspace.Choice(id:11,pid:21,name:"Preview",bundle:"com.apple.Preview")
        let chrome=WindowWorkspace.Choice(id:12,pid:22,name:"Google Chrome",bundle:"com.google.Chrome")
        let safari=WindowWorkspace.Choice(id:13,pid:23,name:"Safari",bundle:"com.apple.Safari")
        let original="Read the invoice in Preview in the background"
        let tab="Open a new tab in Chrome while I work"
        let related="And search for orchids in that tab"
        let store:SettingsStore
        let hub:AgentHub
        let session=ComposerSession(respond:{_,_,emit in emit("finish [answer] Ready",0);return nil})
        var voice=VoiceSession()
        let desktop=SimulatedDesktop()
        var shortcuts=[InstantCommand]()
        var accepted=0
        var missingPermission:Capability?
        init() {
            let memory=Memory()
            store=SettingsStore(defaults:memory)
            _=store.set("effectSound","0")
            _=store.set("spokenStatus","0")
            let profiles=AgentProfiles(owner:store.profile,defaults:memory,credentials:NoCredentials())
            hub=AgentHub(store:store,profiles:profiles){_ in Held()}
            let windows=[preview,chrome,safari]
            hub.foregroundPID={24}
            hub.runningApps={windows.map{($0.pid,$0.name)}}
            hub.findTarget={try $0.choose(windows)}
            session.hub=hub
            session.injectedWorld=desktop
            session.capture={_ in Issue.record("Unexpected capture");throw CancellationError()}
            session.readScreen={_ in Issue.record("Unexpected screen read");throw CancellationError()}
            session.runInstant={ [weak self] action in self?.shortcuts.append(action);return .init("Done") }
            session.canRecord={true}
            bindVoice()
        }
        func bindVoice() {
            session.bindLiveVoice(voice,store:store,reference:nil,checkAccess:{ [weak self] _ in self?.missingPermission })
            voice.onWords={ [weak self] n,text in
                guard let self else {return}
                accepted+=1
                session.acceptLocalFinal(text,turn:n,store:store,accepted:voice.acceptedDirective)
            }
        }
        func say(_ text:String) async {
            let before=accepted
            voice.receiveCaption(text,final:true)
            await session.waitForTask()
            #expect(accepted==before+1,Comment(rawValue:text))
        }
        func pair() async throws -> (WindowAgent,WindowAgent) {
            await say(original)
            await say(tab)
            let a=try #require(hub.active(for:preview))
            let b=try #require(hub.active(for:chrome))
            #expect(hub.running==2 && session.mode == .recording)
            return (a,b)
        }
        // Wait for the composer's completion observer. It drains the queue
        // on the same actor turn, before a dependent task can start running.
        func finish(_ job:WindowAgent,success:Bool=true) async {
            let (results,signal)=AsyncStream<Bool>.makeStream()
            session.onTaskEnd={ ok,_,_ in signal.yield(ok) }
            defer {signal.finish();session.onTaskEnd={_,_,_ in}}
            job.finish(success,success ? "Done":"Stopped")
            var events=results.makeAsyncIterator()
            let completed=await events.next()
            #expect(completed==success)
            await session.waitForTask()
        }
        func close() {hub.shutdown();session.unbindLiveVoice()}
    }

    @Test(arguments:["Cancel the Ledger Pro task","Stop the job in Ledger Pro","Cloudy, stop Ledger Pro"])
    func namedStopCancelsOnlyTheMatchingJob(_ words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let ledger=WindowWorkspace.Choice(id:31,pid:41,name:"Ledger Pro · March")
        let first=try f.hub.submitAutomatic("Read the totals",to:ledger)
        await f.say("After this open a new tab")
        await f.say(f.original)
        let latest=try #require(f.hub.active(for:f.preview))
        await f.say("After this go to the previous tab")
        await f.say(words)
        #expect(!first.active && first.status=="Stopped")
        #expect(f.session.controlHint=="Stopped · Ledger Pro")
        try #require(latest.active && !latest.paused && latest.request==f.original)
        #expect(f.session.queuedSpeech==["go to the previous tab"] && f.shortcuts.isEmpty)
        await f.finish(latest)
        #expect(f.shortcuts == [.previousTab] && f.desktop.frames==0)
    }

    @Test(arguments:["Cancel the Ledger task","Stop the March job","Cancel the Ledger Plus task",
                     "Cancel the “Preview” task","Cancel the Ledger and Preview tasks"])
    func uncertainNamedStopNeverCancelsTheLatestJob(_ words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let one=try f.hub.submitAutomatic("Read",to:.init(id:31,pid:41,name:"Ledger · March"))
        let two=try f.hub.submitAutomatic("Read",to:.init(id:32,pid:42,name:"Ledger · April"))
        await f.say(f.original)
        let latest=try #require(f.hub.active(for:f.preview))
        await f.say(words)
        #expect(one.active && two.active && latest.active && !f.session.notice.isEmpty)
        await f.say("Stop")
        #expect(one.active && two.active && !latest.active && f.hub.running==2)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0)
    }

    @Test func namedStopRespectsPinAndBrowserAlias() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        f.hub.pinned=tab.target
        await f.say("Cancel the Preview task")
        #expect(older.active && tab.active && f.hub.pinnedTask === tab)
        await f.say("Cancel the Chrome task")
        #expect(older.active && !tab.active && f.hub.pinned==tab.target)
    }

    @Test(arguments:["success","browser","missing","ambiguous","sameProcess"])
    func independentlyAddressedClosePreservesRunningWindow(_ outcome:String) async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let first=try #require(f.hub.active(for:f.preview))
        let target=outcome=="browser" ? f.safari : WindowWorkspace.Choice(
            id:31,pid:outcome=="sameProcess" ? f.preview.pid:41,name:"Ledger")
        let other=WindowWorkspace.Choice(id:32,pid:42,name:"Ledger")
        let choices:[WindowWorkspace.Choice]=outcome=="missing" ? [] : outcome=="ambiguous" ? [target,other]:[target]
        var lookups=0
        f.hub.findTarget={ request in
            lookups+=1
            return try request.choose(choices)
        }
        let goal=outcome=="browser" ? "Close the tab in Safari in the background" :
            "Close the sidebar in Ledger in the background"
        await f.say(goal)
        #expect(lookups==1 && first.active && !first.paused && first.request==f.original)
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty)
        if outcome=="success" || outcome=="browser" {
            #expect(f.hub.running==2 && f.hub.active(for:target)?.request==goal)
        } else {
            #expect(f.hub.running==1 && !f.session.notice.isEmpty)
        }
    }

    @Test(arguments:["And also open the new tab","Now open a tab"])
    func independentSpeechDuringFirstWindowLookup(_ words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let preview=f.preview
        f.hub.findTarget={ [weak f] request in
            let choice=try request.choose([preview])
            f?.voice.receiveCaption(words,final:true)
            return choice
        }
        f.voice.receiveCaption(f.original,final:true)
        await f.session.waitForTask()
        #expect(f.accepted==2 && f.hub.active(for:preview)?.request==f.original)
        #expect(f.shortcuts == [.newTab] && f.session.queuedSpeech.isEmpty && f.desktop.frames==0)
        #expect(f.session.mode == .recording)
    }

    @Test func windowConstraintBypassesRecentDeferredSpeech() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let job=try #require(f.hub.active(for:f.preview))
        await f.say("After this open a new tab")
        await f.say("Wait, only read the total")
        #expect(job.request==f.original+" Wait, only read the total")
        #expect(f.session.queuedSpeech==["open a new tab"] && f.shortcuts.isEmpty)
        await f.finish(job)
        #expect(f.shortcuts == [.newTab] && f.session.queuedSpeech.isEmpty && f.desktop.frames==0)
    }

    @Test func splitRequestKeepsItsDestinationDuringWindowWork() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let job=try #require(f.hub.active(for:f.preview))
        await f.say("Open Notes and.")
        f.voice.receiveCaption("and write a shopping list.",final:true)
        #expect(f.session.draft=="Open Notes and write a shopping list.")
        await f.session.waitForTask()
        #expect(job.active && job.request==f.original && f.desktop.frames==1 && f.shortcuts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)),arguments:[false,true])
    func relativeTurnDuringLookupKeepsItsOriginalWindow(intervening:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        let windows=[f.chrome,f.preview]
        let followUp="search for orchids in that tab"
        f.hub.findTarget={ [weak f] request in
            let target=try request.choose(windows)
            if let f,target==f.chrome {f.voice.receiveCaption("Then "+followUp,final:true)}
            return target
        }
        f.voice.receiveCaption(f.tab,final:true)
        await f.session.waitForTask()
        let tab=try #require(f.hub.active(for:f.chrome))
        try #require(f.accepted==2 && f.session.queuedSpeech==[followUp])
        if intervening {await f.say(f.original)}
        await f.finish(tab)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0 && f.session.queuedSpeech.isEmpty)
        #expect(f.hub.running==1)
        if intervening {
            #expect(f.hub.active(for:f.preview)?.request==f.original)
            #expect(f.session.notice=="The target changed. Name the window again.")
        } else {
            #expect(f.hub.active(for:f.chrome)?.request==followUp)
        }
    }

    @Test(.timeLimit(.minutes(1)),arguments:["complete","cancel","revoked","hidden"])
    func decoderFailureLeavesAcceptedTurnsWithTheirOwner(_ outcome:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let decoder=VoiceCaption(engine:.apple)
        try #require(f.voice.bindDecoder(decoder))
        await f.say(f.original)
        let job=try #require(f.hub.active(for:f.preview))
        await f.say("After this open a new tab")
        let pending=["open a new tab"]
        try #require(f.session.queuedSpeech==pending)
        f.voice.receiveCaption("Cancel everything",final:false)
        if outcome=="revoked" {f.missingPermission = .screen}
        if outcome=="hidden" {f.session.canRecord={false}}
        let fail=decoder.failed
        fail()
        let authorized=outcome=="complete" || outcome=="cancel"
        #expect(!f.session.autoAsk && !f.session.speaking && f.session.liveText.isEmpty)
        #expect(f.session.permissionNeeded==f.missingPermission)
        #expect(f.session.queuedSpeech==(authorized ? pending : []))
        if authorized {#expect(f.session.notice==decoder.failureReason)}
        fail()
        f.voice.receiveCaption("Stop everything",final:true)
        try #require(job.active && f.shortcuts.isEmpty)
        await f.finish(job,success:outcome != "cancel")
        #expect(f.shortcuts==(outcome=="complete" ? [.newTab] : []))
        #expect(f.session.queuedSpeech.isEmpty && f.desktop.frames==0)
    }

    @Test(.timeLimit(.minutes(1)),arguments:[false,true])
    func deferredNamePromptRespectsCurrentSetting(disable:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let job=try #require(f.hub.active(for:f.preview))
        try #require(f.store.set("addressVoice","1"))
        f.voice.receiveCaption("Page down",final:true)
        try #require(f.session.activity.entries.first?.state == .nameRequired)
        try #require(f.session.controlHint == "Background · Preview")
        // The timer can fire before the panel observes the settings change.
        if disable {try #require(f.store.set("addressVoice","0"))}
        f.session.expireControlHint()
        #expect(f.session.controlHint == (disable ? nil : "Say “Cloudy” before your request"))
        #expect(f.accepted == 1 && f.shortcuts.isEmpty && job.active && !job.paused)
    }

    @Test func disablingNameClearsOnlyTheReminder() throws {
        let f=Fixture()
        defer {f.close()}
        try #require(f.store.set("addressVoice","1"))
        f.voice.receiveCaption("Page down",final:true)
        try #require(f.session.controlHint == "Say “Cloudy” before your request")
        try #require(f.store.set("addressVoice","0"))
        f.session.clearNamePrompt()
        #expect(f.session.controlHint == nil)
        let receipt=try #require(f.session.activity.entries.first)
        #expect(receipt.state == .nameRequired)
        #expect(receipt.state.rawValue.contains("was required"))
        #expect(receipt.state.tip?.contains("Cloudy") != true)
        #expect(f.voice.reception?("Page down",false).accept == true)
        f.voice.onEmptyResult()
        f.session.clearNamePrompt()
        #expect(f.session.controlHint == "Didn’t catch that")
        #expect(f.accepted == 0 && f.shortcuts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)),arguments:["automatic","pinned","completed","retry"])
    func backgroundBannerPreservesUnverifiedShortTurnFeedback(_ outcome:String) async throws {
        let f=Fixture()
        defer {f.close()}
        if outcome=="pinned" {f.hub.pinned=f.preview}
        let owner=try #require(VoiceVector([1]+[Float](repeating:0,count:255)))
        let features=VoiceFeatures(whole:owner,leading:owner,trailing:owner,seconds:2)
        f.voice.receiveCaption(f.original,final:true,features:features)
        await f.session.waitForTask()
        let job=try #require(f.hub.active(for:f.preview))
        let banner=outcome=="pinned" ? "Working in background":"Background · Preview"
        try #require(f.session.voiceFocusTitle=="Session voice" && f.session.controlHint==banner)
        // A short final may have text but no usable speaker excerpt.
        f.voice.receiveCaption("Pause",final:true)
        #expect(f.accepted==1 && !job.paused && f.session.controlHint==banner)
        if outcome=="completed" {
            await f.finish(job)
            #expect(f.session.controlHint=="Done")
        } else if outcome=="retry" {
            f.voice.receiveCaption("Pause",final:true,features:features)
            #expect(job.paused && f.accepted==2)
        }
        f.session.expireControlHint()
        #expect(f.session.controlHint==(outcome=="retry" ? nil:"Couldn’t hear clearly"))
        f.session.expireControlHint()
        #expect(f.session.controlHint==nil && f.session.queuedSpeech.isEmpty)
    }

    @Test(arguments:[false,true])
    func relatedWordsStayWithTheirWindowAcrossCompletion(finished:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        if finished {tab.finish(true,"Done")}
        await f.say(f.related)
        let next=try #require(f.hub.active(for:f.chrome))
        #expect((next === tab) != finished)
        #expect(next.request.contains("orchids") && !next.request.contains("invoice"))
        if finished {#expect(!next.request.contains("Open a new tab"))}
        #expect(older.active && older.request==f.original)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0 && f.session.mode == .recording)
    }

    @Test(arguments:["Search for orchids in that tab","Now search for orchids in that tab",
                     "Then search for orchids in that tab","And search for orchids there",
                     "Search for orchids in that window","Search for orchids there",
                     "In that tab, search for orchids","Search for orchids in the same tab",
                     "Search for orchids in that tab and read the headlines","Search for orchids there and compare prices",
                     "Inside that window, search for orchids","Search for orchids within the same app",
                     "On that tab, search for “orchids in this garden”",
                     "Search for 'orchids in that app' in that window"])
    func relatedPhrasingDoesNotSelectAnOlderLiveJob(words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        tab.finish(true,"Done")
        await f.say(words)
        let next=try #require(f.hub.active(for:f.chrome))
        #expect(next.request.contains("orchids") && !next.request.contains("Open a new tab"))
        #expect(older.active && older.request==f.original && f.session.queuedSpeech.isEmpty)
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty && f.session.mode == .recording)
    }

    @Test(arguments:[false,true])
    func longWindowReferencePreservesTheEntireRequest(_ period:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        tab.finish(true,"Done")
        let query="Search for orchids in low light and compare watering schedules for indoor plants in a small apartment with a north facing window in that tab"
        #expect(query.count==140)
        let words=query+(period ? ".":"")
        await f.say(words)
        #expect(f.hub.active(for:f.chrome)?.request==words)
        #expect(older.active && older.request==f.original && f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test func immediateCompoundFollowUpKeepsBothJobs() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        let words="Now search for orchids in that tab and read the headlines"
        await f.say(words)
        #expect(f.hub.active(for:f.chrome) === tab && tab.request.hasSuffix(words))
        #expect(older.active && older.request==f.original && f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test func quotedLocationDoesNotOverrideANamedDestination() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        let words="Search for “a guide in that tab about plants” in Safari while I work"
        await f.say(words)
        #expect(f.hub.active(for:f.safari)?.request==words)
        #expect(older.active && older.request==f.original && tab.active && tab.request==f.tab)
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test(arguments:["Search in this tab","Search for \"a guide in that tab about plants\"",
                     "And search for ‘a guide in the same window about plants’",
                     "Now search for “a guide inside that app about plants”"])
    func standaloneSearchKeepsWindowJobsSeparate(_ words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        await f.say(words)
        #expect(tab.active && tab.request==f.tab && older.active && older.request==f.original)
        #expect(f.desktop.frames>0 && f.shortcuts.isEmpty)
    }

    @Test func locationTextCannotOverrideControlOrDictation() {
        for text in ["Stop","Cancel everything","Now stop in that tab and open Safari",
                     "Actually, open Safari instead","Now close that window and work in the same tab",
                     "Type in that tab","Write the words in the same window","Dictate inside that app",
                     "He said search for orchids in that tab","Find 'the text in that tab below'",
                     "Search for in \"that\" tab","Find in-that-tab.txt","Search in the next tab"] {
            #expect(!SpokenInstruction(text).followsWindow,Comment(rawValue:text))
        }
    }

    @Test(arguments:["exit","stopAll","cancel"])
    func cancelledWindowDropsDependentCommands(_ reason:String) async throws {
        let f=Fixture()
        defer {f.close()}
        if reason=="exit" {f.hub.pinned=f.preview}
        await f.say(f.original)
        let job=try #require(f.hub.active(for:f.preview))
        await f.say("After this open a new tab")
        #expect(f.session.queuedSpeech.count==1)
        switch reason {
        case "exit": f.hub.processDidExit(pid:f.preview.pid,bundle:nil,launched:nil,isRunning:{_ in false})
        case "stopAll": f.hub.shutdown()
        default: job.stop()
        }
        #expect(!job.active && f.session.queuedSpeech.isEmpty)
        if reason=="exit" {
            // The old capture belonged to the pin. Only a fresh one may target the desktop.
            #expect(f.hub.pinned == nil && !f.session.autoAsk)
            let before=f.accepted
            f.voice.receiveCaption("Open a new tab",final:true)
            #expect(f.accepted==before && f.shortcuts.isEmpty)
            f.voice=VoiceSession()
            f.bindVoice()
        }
        await f.say("Go to the previous tab")
        #expect(f.shortcuts==[.previousTab] && f.hub.running==0 && f.desktop.frames==0)
    }

    @Test(arguments:["edit","ask","stop"])
    func pinExitPreservesOnlyEditTranscription(action:String) {
        let f=Fixture(),s=f.session
        let ask=action=="ask",edit=action=="edit"
        s.unbindLiveVoice()
        defer {s.stopAll()}
        f.hub.pinned=f.preview
        _=s.beginClipTranscription(ask:ask)
        if action=="stop" {s.stopAll()}
        else {f.hub.processDidExit(pid:f.preview.pid,bundle:nil,launched:nil,isRunning:{_ in false})}
        #expect(f.hub.pinned == nil && s.mode == (edit ? .transcribing : .draft))
        s.acceptTranscript("Open a new tab",ask:ask,preferences:f.store,start:DispatchTime.now().uptimeNanoseconds)
        #expect(s.draft == (edit ? "Open a new tab" : "") && s.mode == .draft)
        #expect(f.shortcuts.isEmpty && f.hub.tasks.isEmpty && f.desktop.frames==0)
    }

    @Test func stopAllDuringLookupRevokesThePendingWindowToo() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let older=try #require(f.hub.active(for:f.preview))
        let target=f.chrome
        f.hub.findTarget={ [weak hub=f.hub] _ in
            hub?.shutdown()
            return target
        }
        await f.say(f.tab)
        #expect(!older.active && f.hub.running==0 && f.hub.active(for:target)==nil)
        await f.say("Go to the previous tab")
        #expect(f.shortcuts==[.previousTab] && f.desktop.frames==0)
    }

    @Test func repeatUsesTheCompletedWindowEvenBeforeItsObserverRuns() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say("Close the tab")
        await f.say(f.tab)
        let job=try #require(f.hub.active(for:f.chrome))
        job.finish(true,"Done")
        await f.say("Do that again")
        let repeated=try #require(f.hub.active(for:f.chrome))
        #expect(repeated !== job && repeated.request==f.tab)
        #expect(f.shortcuts==[.closeTab] && f.desktop.frames==0)
    }

    @Test func foregroundFollowUpNeverEditsTheRemainingJob() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let job=try #require(f.hub.active(for:f.preview))
        await f.say("Open a new tab")
        await f.say(f.related)
        #expect(job.active && job.request==f.original && f.shortcuts==[.newTab])
        #expect(f.desktop.frames>0 && f.session.mode == .recording)
    }

    @Test(arguments:["Open a new tab in Safari instead","Actually, open another tab in Safari",
                     "Open a new tab in Safari in the background instead","In Safari instead","On Safari, create a tab instead"])
    func namedCorrectionOnlyReplacesItsOwnWindow(words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        await f.say(words)
        let new=try #require(f.hub.active(for:f.safari))
        #expect(!tab.active && older.active && older.request==f.original)
        #expect(!new.request.contains("Chrome") && !new.request.contains("invoice"))
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test func correctedBrowserOwnsTheNextFollowUpAfterCompletion() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        await f.say("In Safari instead")
        let safari=try #require(f.hub.active(for:f.safari))
        safari.finish(true,"Done")
        await f.say("Then search for orchids in that tab")
        let next=try #require(f.hub.active(for:f.safari))
        #expect(next !== safari && next.request.contains("orchids"))
        #expect(!next.request.contains("Chrome") && !next.request.contains("open a new tab"))
        #expect(!tab.active && older.active && older.request==f.original)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0 && f.session.queuedSpeech.isEmpty)
        #expect(f.session.mode == .recording)
    }

    @Test func ordinaryCommandsAndLateCompletionLeaveIndependentJobsAlone() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        await f.say("Open a new tab")
        tab.finish(true,"Done")
        await f.say("Do that again")
        #expect(older.active && older.request==f.original && f.hub.running==1)
        #expect(f.shortcuts==[.newTab,.newTab] && f.desktop.frames==0)
        await f.say("Pause")
        #expect(older.paused)
        await f.say("Resume")
        #expect(!older.paused)
    }

    @Test(arguments:["Resume","Continue","After this, open a new tab"])
    func unsuccessfulWindowDoesNotTurnALifecycleCommandIntoDesktopWork(_ phrase:String) async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let job=try #require(f.hub.controlledTask)
        job.finish(false,"The window is unavailable.")
        await f.say(phrase)
        #expect(!f.session.notice.isEmpty && f.session.queuedSpeech.isEmpty)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0 && f.hub.running==0)
        await f.say("Open a new tab")
        #expect(f.shortcuts==[.newTab] && f.session.mode == .recording)
    }

    @Test func pinningAnAutomaticJobRetainsAnExplicitlyDeferredCommand() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        let job=try #require(f.hub.controlledTask)
        f.hub.pinned=job.target
        f.session.resetDestination()
        await f.say("After this, describe the button")
        try #require(f.session.queuedSpeech.count==1)
        await f.finish(job)
        let next=try #require(f.hub.pinnedTask)
        #expect(next !== job && next.target==job.target)
        #expect(next.request=="describe the button" && f.session.queuedSpeech.isEmpty)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0)
    }

    @Test func failedLookupPreservesBothJobsAndDoesNotUseTheDesktop() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        f.hub.findTarget={_ in throw WindowDispatch.Failure.choose}
        await f.say("Open a new tab in Safari instead")
        #expect(older.active && tab.active && f.hub.running==2)
        #expect(!f.session.notice.isEmpty && f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test(arguments:["cancelled","completed","pinned","removed"])
    func pendingTargetChangeRechecksTheOriginalJob(change:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        let hub=f.hub,safari=f.safari
        hub.findTarget={ [weak hub] request in
            await Task.yield()
            switch change {
            case "pinned": hub?.pinned=older.target
            case "cancelled": tab.stop()
            case "completed": tab.finish(true,"Done")
            default: hub?.remove(tab)
            }
            return try request.choose([safari])
        }
        await f.say("In Safari instead")
        #expect(hub.active(for:safari)==nil && older.active && older.request==f.original)
        #expect(tab.active == (change=="pinned"))
        #expect(!f.session.notice.isEmpty && f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test(arguments:["In Atlantis instead","In Preview instead","Open a new tab in Atlantis instead"])
    func unknownOrNonbrowserDestinationPreservesBothJobs(words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        await f.say(words)
        #expect(older.active && older.request==f.original && tab.active && tab.request==f.tab)
        #expect(!f.session.notice.isEmpty && f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test func completedCorrectionDoesNotCancelTheRemainingJob() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        tab.finish(true,"Done")
        await f.say("In Safari instead")
        let new=try #require(f.hub.active(for:f.safari))
        #expect(new.request.contains("tab") && !new.request.contains("Chrome"))
        #expect(older.active && older.request==f.original && f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test(arguments:["removed","expired","stopped","changedMode"])
    func staleOwnerNeverRebindsToAnOlderTask(reason:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        if reason=="stopped" {tab.stop()} else {tab.finish(true,"Done")}
        if reason=="removed" {f.hub.remove(tab)}
        if reason=="expired" {f.session.conversationNow={.now.advanced(by:.seconds(181))}}
        if reason=="changedMode" {_=f.store.set("workMode","Background")}
        await f.say(f.related)
        #expect(older.active && older.request==f.original && f.hub.running==1)
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty && !f.session.notice.isEmpty)
        await f.say("Pause")
        #expect(older.paused)
    }

    @Test func explicitlyNamedTabStillRequiresTheRightBrowser() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        let impostor=WindowWorkspace.Choice(id:17,pid:26,name:"Safari",bundle:"example.unrelated")
        f.hub.findTarget={try $0.choose([impostor])}
        await f.say("Actually, open another tab in Safari")
        #expect(older.active && older.request==f.original && tab.active && tab.request==f.tab)
        #expect(f.hub.active(for:impostor)==nil && f.shortcuts.isEmpty && f.desktop.frames==0)
        await f.say(f.related)
        #expect(tab.request.contains("orchids") && older.request==f.original)
    }

    @Test(arguments:["missing","unsupported","completedDuringLookup"])
    func unsuccessfulRetargetNeverRepeatsTheOldBrowser(reason:String) async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        if reason=="completedDuringLookup" {
            let safari=f.safari
            f.hub.findTarget={ request in tab.finish(true,"Done");return try request.choose([safari]) }
        } else {
            tab.finish(true,"Done")
            f.hub.findTarget={_ in throw WindowDispatch.Failure.choose}
        }
        await f.say(reason=="unsupported" ? "In Atlantis instead":"In Safari instead")
        await f.say("Do that again")
        #expect(older.active && older.request==f.original && f.hub.running==1)
        #expect(f.hub.tasks.count==2 && !f.session.notice.isEmpty)
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty)
    }

    @Test(arguments:["again","In Safari instead","And search for orchids in that tab","Then search for orchids there",
                     "In that tab, search for orchids","Search for orchids in the same app and read the headlines"])
    func failedLookupDoesNotLoseScope(words:String) async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.original)
        await f.say("Open a new tab")
        f.hub.findTarget={_ in throw WindowDispatch.Failure.missing}
        await f.say(f.tab)
        await f.say(words)
        #expect(f.hub.active(for:f.preview)?.request==f.original && !f.session.notice.isEmpty)
        #expect(f.shortcuts==[.newTab] && f.desktop.frames==0 && f.session.queuedSpeech.isEmpty)
        await f.say("Open a new tab")
        #expect(f.shortcuts==[.newTab,.newTab] && f.session.mode == .recording)
    }

    @Test func relatedTurnQueuedBeforeLookupFailsStaysOffDesktop() async {
        let f=Fixture()
        defer {f.close()}
        f.hub.findTarget={ [weak f] _ in
            if let f {f.session.receiveSpokenTurn(f.related,store:f.store,turn:2)}
            throw WindowDispatch.Failure.choose
        }
        await f.say(f.tab)
        #expect(f.session.queuedSpeech.isEmpty && f.session.mode == .recording)
        #expect(f.desktop.frames==0 && f.shortcuts.isEmpty && !f.session.notice.isEmpty)
    }

    @Test(arguments:[false,true])
    func deferredAgainBelongsToTheOriginalWindow(intervening:Bool) async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.tab)
        let tab=try #require(f.hub.active(for:f.chrome))
        await f.say("After this, do that again")
        try #require(f.session.queuedSpeech.count==1)
        if intervening {await f.say("Open a new tab")}
        tab.finish(true,"Done")
        for _ in 0..<100 where !f.session.queuedSpeech.isEmpty {await Task.yield()}
        await f.session.waitForTask()
        #expect(f.session.queuedSpeech.isEmpty && f.desktop.frames==0)
        #expect(f.shortcuts==(intervening ? [.newTab]:[]))
        if intervening {#expect(f.hub.running==0 && !f.session.notice.isEmpty)}
        else {#expect(f.hub.active(for:f.chrome)?.request==f.tab)}
    }

    @Test(arguments:["unverified","thrown","expired","different","missing","duringDelivery"])
    func repeatRequiresARecentVerifiedRecipient(reason:String) async {
        let f=Fixture()
        defer {f.close()}
        let hub=f.hub
        f.session.runInstant={ [weak f,weak hub] action in
            f?.shortcuts.append(action)
            if reason=="duringDelivery" {hub?.foregroundPID={25}}
            if reason=="thrown" {throw WindowPlanError.expired}
            return .init("Result",problem:reason=="unverified")
        }
        await f.say("New tab")
        if reason=="expired" {f.session.conversationNow={.now.advanced(by:.seconds(181))}}
        if reason=="different" {hub.foregroundPID={25}}
        if reason=="missing" {hub.foregroundPID={nil}}
        await f.say("Again")
        #expect(f.shortcuts==[.newTab] && f.desktop.frames==0)
        #expect(!f.session.notice.isEmpty && f.session.mode == .recording)
    }

    @Test func anUnverifiedWindowCannotBeRepeated() async throws {
        let f=Fixture()
        defer {f.close()}
        await f.say(f.tab)
        let tab=try #require(f.hub.active(for:f.chrome))
        tab.finish(false,"Unverified")
        await f.say("Again")
        #expect(f.hub.tasks.count==1 && f.hub.running==0 && !f.session.notice.isEmpty)
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0)
    }

    @Test(arguments:["handoff","fallback","closed","noRecipient","route","pinnedDuringHandoff"])
    func repeatChecksTheRecipientThroughDispatch(reason:String) async {
        let f=Fixture()
        defer {f.close()}
        if reason=="noRecipient" {f.hub.foregroundPID={nil}}
        await f.say(reason=="closed" ? "Close the tab":"New tab")
        if reason=="handoff" {f.session.yieldFocus={ [weak hub=f.hub] in hub?.foregroundPID={25} }}
        if reason=="pinnedDuringHandoff" {f.session.yieldFocus={ [weak f] in f?.hub.pinned=f?.preview }}
        if reason=="fallback" {f.session.runInstant={_ in throw InstantCommand.Fallback.needsAgent}}
        if reason=="route" {_=f.store.set("workMode","Background")}
        await f.say("Do that again")
        #expect(f.shortcuts.count==1 && f.desktop.frames==0 && f.hub.tasks.isEmpty)
        #expect(!f.session.notice.isEmpty && f.session.mode == .recording)
    }

    @Test func repeatedSuccessfulShortcutsStayLocalAndExpireFromTheLastSuccess() async {
        let f=Fixture()
        defer {f.close()}
        let start=ContinuousClock.now
        var elapsed=0
        f.session.conversationNow={start.advanced(by:.seconds(elapsed))}
        await f.say("Go back")
        for seconds in [100,200,380] {
            elapsed=seconds
            await f.say("Again")
        }
        #expect(f.shortcuts==[.back,.back,.back] && f.desktop.frames==0)
        #expect(!f.session.notice.isEmpty)
    }

    @Test func failedCorrectionCannotArmRepeatWhenTheOriginalLaterFinishes() async throws {
        let f=Fixture()
        defer {f.close()}
        let (older,tab)=try await f.pair()
        f.hub.findTarget={_ in throw WindowDispatch.Failure.choose}
        await f.say("In Safari instead")
        #expect(tab.active && older.active)
        tab.finish(true,"Done")
        await f.say("Again")
        await f.say(f.related)
        #expect(older.active && older.request==f.original && f.hub.tasks.count==2)
        #expect(!f.session.notice.isEmpty && f.shortcuts.isEmpty && f.desktop.frames==0)
    }

    @Test func desktopRepeatRequiresTheSameRecipient() async {
        let f=Fixture()
        defer {f.close()}
        await f.say("Describe the screen")
        let first=f.desktop.frames
        #expect(first>0)
        await f.say("Again")
        let second=f.desktop.frames
        #expect(second>first)
        f.hub.foregroundPID={25}
        await f.say("Again")
        #expect(f.desktop.frames==second && f.shortcuts.isEmpty && !f.session.notice.isEmpty)
    }

    @Test func backgroundTakesPriorityOverFocusedShortcuts() async throws {
        let f=Fixture()
        defer {f.close()}
        try #require(f.store.set("workMode","Background"))
        f.hub.foregroundPID={22}
        await f.say("Open a new tab in Chrome")
        #expect(f.hub.active(for:f.chrome) != nil && f.shortcuts.isEmpty)
        await f.say("Open a new tab")
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0 && !f.session.notice.isEmpty)
    }

    @Test func backgroundModifiersUseTheSameMenuAndRejectAmbiguity() throws {
        let chrome=WindowWorkspace.Choice(id:12,pid:22,name:"Google Chrome",bundle:"com.google.Chrome")
        let tab=LiveMenu.Item(pid:22,indices:[2,2],path:["File","New Tab"],binding:.init("t",modifiers:0),checked:false,identity:12,enabled:true)
        for suffix in ["in the background","in background","while I work","while I keep working","without taking over","as a background task"] {
            let goal="Open another tab in Chrome "+suffix
            let request=try #require(WindowDispatch(goal))
            #expect(try request.choose([chrome])==chrome)
            let json=try #require(WindowMenuSurface.menuPlan(goal:goal,target:chrome,catalog:[tab],offered:[tab]))
            #expect(try WindowPlan.parse(json).actions == [.press(4001)])
            #expect(WindowMenuSurface.menuPlan(goal:goal,target:chrome,catalog:[tab,tab],offered:[tab])==nil)
        }
    }

    @Test func menuRejectsWrongHostDisabledAndUnofferedItems() throws {
        let chrome=WindowWorkspace.Choice(id:12,pid:22,name:"Google Chrome",bundle:"com.google.Chrome")
        let item=LiveMenu.Item(pid:22,indices:[2,2],path:["File","New Tab"],binding:.init("t",modifiers:0),checked:false,identity:12,enabled:true)
        let disabled=LiveMenu.Item(pid:22,indices:[2,2],path:item.path,binding:item.binding,checked:false,identity:12,enabled:false)
        let goal="Open a new tab in Chrome while I keep working"
        #expect(WindowMenuSurface.menuPlan(goal:goal,target:chrome,catalog:[disabled],offered:[disabled])==nil)
        #expect(WindowMenuSurface.menuPlan(goal:goal,target:chrome,catalog:[item],offered:[])==nil)
        #expect(WindowMenuSurface.menuPlan(goal:"Open a new tab in Safari",target:chrome,catalog:[item],offered:[item])==nil)
    }

    @Test func unrelatedWindowCannotConfirmAChangedTabCount() async throws {
        let before=try #require(BrowserTabState(pid:22,window:12,count:2,selected:0))
        var reads=0
        let verified=try await before.verify(.newTab,read:{pid in
            reads+=1
            return BrowserTabState(pid:pid,window:reads==1 ? 13:12,count:3,selected:1)
        },check:{})
        #expect(!verified && reads==1)
    }

    @Test func delayedTabReadbackRequiresAnExactCountChange() async throws {
        let before=try #require(BrowserTabState(pid:22,window:12,count:2,selected:0))
        var reads=0
        let verified=try await before.verify(.newTab,read:{pid in
            reads+=1
            return BrowserTabState(pid:pid,window:12,count:reads==1 ? 2:3,selected:1)
        },check:{})
        #expect(verified && reads==2)
    }

    // Leave the child installed for this actor turn, but decline capture in
    // its canRecord check. The normal follow-up watcher handles the early exit.
    private func startFollowUp(_ f:Fixture) {
        let s=f.session
        guard s.busy,!s.autoAsk else {Issue.record("Expected an active request");return}
        s.canRecord={ [weak s] in s?.followUpMic == nil }
        defer {s.canRecord={true}}
        s.beginHeldSpeech(f.store)
        #expect(s.followUpMic?.preparingVoice == false)
    }

    @Test func windowStopStillOwnsLookupDuringFollowUp() async throws {
        let f=Fixture(),s=f.session
        s.unbindLiveVoice()
        defer {s.stopAll()}
        let older=try f.hub.submitAutomatic(f.original,to:f.preview)
        var entered=false
        f.hub.findTarget={ [weak f] _ in
            guard let f else {throw CancellationError()}
            entered=true
            startFollowUp(f)
            f.hub.shutdown()
            #expect(f.session.followUpMic == nil && !f.session.busy)
            return f.chrome
        }
        s.draft=f.tab
        s.send(f.store)
        await s.waitForTask()
        #expect(entered && !older.active && f.hub.tasks.count==1 && f.hub.running==0)
    }

    @Test(.timeLimit(.minutes(1)))
    func failedForegroundWaitsForTheFollowUpBeforeDequeuing() async throws {
        let f=Fixture(),s=f.session
        s.unbindLiveVoice()
        defer {s.stopAll()}
        f.desktop.failedObservations=[.sensitive]
        var held=false
        s.onTaskEnd={ [weak f] ok,_,_ in
            guard let f,!ok,!held else {return}
            startFollowUp(f)
            held=f.session.followUpMic != nil
        }
        s.receiveSpokenTurn("Explain the visible paragraph",store:f.store,turn:1)
        s.acceptLocalFinal("After this open a new tab",turn:2,store:f.store)
        try #require(s.queuedSpeech.count==1)
        let (starts,signal)=AsyncStream<Bool>.makeStream()
        s.onTaskStart={ [weak s] in signal.yield(s?.followUpMic == nil) }
        defer {signal.finish()}
        await s.waitForTask()
        try #require(held)
        var events=starts.makeAsyncIterator()
        let releasedBeforeStart=await events.next()
        #expect(releasedBeforeStart == true)
        await s.waitForTask()
        #expect(s.followUpMic == nil && s.queuedSpeech.isEmpty)
        #expect(f.shortcuts == [.newTab])
    }

    @Test func pinExitDiscardsAnUnfinishedHeldCommand() async throws {
        let f=Fixture(),s=f.session
        s.unbindLiveVoice()
        defer {s.stopAll()}
        f.hub.pinned=f.preview
        s.acceptLocalFinal("Open a",turn:1,store:f.store,accepted:.task("Open a"))
        try #require(!s.liveText.isEmpty)
        f.hub.processDidExit(pid:f.preview.pid,bundle:nil,launched:nil,isRunning:{_ in false})
        #expect(f.hub.pinned == nil && s.liveText.isEmpty)
        s.acceptLocalFinal("Go to the previous tab",turn:2,store:f.store)
        await s.waitForTask()
        #expect(f.shortcuts == [.previousTab] && f.desktop.frames==0)
    }

    @Test func globalEscapeProtectsTheQueueAcrossWindowCompletion() async throws {
        let f=Fixture(),s=f.session
        defer {f.close()}
        let (older,newer)=try await f.pair()
        await f.say("After this open a new tab")
        try #require(s.queuedSpeech.count==1)
        s.unbindLiveVoice()
        let keys=ShortcutController(plan:ShortcutPlan())
        keys.onEscapePending={s.deferQueueForEscape(f.store)}
        keys.onEmergencyStop={s.stopAll()}
        keys.handleEscape(.init(escape:true,down:true,time:10))
        keys.handleEscape(.init(escape:true,down:false,time:10.01))
        newer.finish(true,"Done")
        // Trigger a synchronous queue check before the second global key.
        s.receiveSpokenTurn("Go to the previous tab",store:f.store,turn:4)
        #expect(s.queuedSpeech.count==2 && older.active)
        keys.handleEscape(.init(escape:true,down:true,time:10.35))
        await s.waitForTask()
        #expect(!older.active && s.queuedSpeech.isEmpty && f.shortcuts.isEmpty)
    }

    @Test(arguments:[false,true])
    func inputChangeCannotCarryAnAddressAcrossDevices(reconnect:Bool) async throws {
        let f=Fixture(),s=f.session
        s.unbindLiveVoice()
        defer {s.unbindLiveVoice();s.stopAll()}
        try #require(f.store.set("addressVoice","1"))
        // Only handsFree owns this input. Release it synchronously so the
        // queued reopen's weak input is nil before this actor can yield.
        weak var retired:VoiceSession?
        do {
            let input=VoiceSession()
            retired=input
            s.bindLiveVoice(input,store:f.store,reference:nil)
            s.acceptLocalFinal(reconnect ? "Cloudy open a":"Cloudy",turn:1,store:f.store)
            try #require(!s.liveText.isEmpty)
            s.switchInput("fixture",reconnect:reconnect)
            s.unbindLiveVoice()
        }
        try #require(retired == nil)
        s.acceptLocalFinal(reconnect ? "new tab":"Open a new tab",turn:2,store:f.store)
        await s.waitForTask()
        #expect(f.shortcuts.isEmpty && f.desktop.frames==0)
        s.acceptLocalFinal("Cloudy go to the previous tab",turn:3,store:f.store)
        await s.waitForTask()
        #expect(f.shortcuts == [.previousTab])
    }
}
#endif
