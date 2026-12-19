#if SWIFT_PACKAGE
import Foundation
import ApplicationServices
import Testing
import AssistantCore
@testable import DesktopAssistant

private final class BackgroundDefaults:UserDefaults {
    override func data(forKey key:String)->Data? {nil}
    override func set(_ value:Any?,forKey key:String) {}
}

@MainActor struct AutomaticBackgroundTests {
    @Test func namedTabUsesTheSameBrowserIdentityAsTheShortcut() throws {
        let browsers:[(pid:pid_t,name:String)] = [(46,"Google Chrome"),(47,"Microsoft Edge"),(48,"Brave Browser")]
        for (text,pid,host) in [("On Chrome, open a new tab",46,NativeShortcut.Host.chrome),
                                ("Open a new tab in Edge",47,.edge),("In Brave, create a tab",48,.brave)] {
            let request=try #require(WindowDispatch(text,automatic:true))
            let scope=try #require(request.independent(in:browsers,front:50,browserTab:true))
            let name=try #require(browsers.first{$0.pid==pid}?.name)
            let choice=WindowWorkspace.Choice(id:11,pid:pid_t(pid),name:name,bundle:host.rawValue)
            #expect(try scope.choose([choice])==choice)
            #expect(request.independent(in:browsers,front:pid_t(pid),browserTab:true)==nil)
            #expect(request.independent(in:browsers+[(49,name)],front:50,browserTab:true)==nil)
            let wrong=WindowWorkspace.Choice(id:11,pid:pid_t(pid),name:name,bundle:"example.other")
            #expect(throws:WindowDispatch.Failure.self) {try scope.choose([wrong])}
        }
    }

    @Test func gameRoutingRespectsAnExplicitDestination() throws {
        let installed=URL(fileURLWithPath:"/System/Applications/Board Game.app")
        func lookup(_ name:String)->URL? {name=="board game" ? installed:nil}
        #expect(WindowDispatch("Play Board Game in Chrome",lookup:lookup)==nil)
        let request=try #require(WindowDispatch("Play Board Game in Safari in the background",lookup:lookup))
        let safari=WindowWorkspace.Choice(id:1,pid:101,name:"Safari",bundle:"com.apple.Safari")
        let game=WindowWorkspace.Choice(id:2,pid:102,name:"Board Game")
        #expect(request.game==nil)
        #expect(throws:WindowDispatch.Failure.self) {try request.choose([game])}
        #expect(try request.choose([game,safari])==safari)
        #expect(WindowDispatch("Play Board Game in the background and win",lookup:lookup)?.game==installed)
    }

    @MainActor private final class Hold:WindowSurface {
        var started=false
        var closed=false
        func readWindow() async throws ->WindowSample {
            started=true
            while !closed {try await Task.sleep(for:.milliseconds(5))}
            throw CancellationError()
        }
        func press(_ index:Int) async throws {Issue.record("Unexpected press")}
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected edit")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {closed=true}
    }
    @Test func gameCategoryAndBackgroundIntentDoNotStealUnrelatedGoals() throws {
        let installed=URL(fileURLWithPath:"/System/Applications/Board Game.app")
        func lookup(_ label:String)->URL? {label=="board game" ? installed:nil}
        #expect(WindowDispatch("Can you play Board Game and win?",lookup:lookup)?.game==installed)
        for text in ["Play the next song","Play Board Game on another website","He said play Board Game","play Board Game in the foreground","Explain this","Open a tab"] {
            #expect(WindowDispatch(text,lookup:lookup)==nil)
        }
        let notes=WindowWorkspace.Choice(id:1,pid:20,name:"Notes · List")
        let other=WindowWorkspace.Choice(id:2,pid:20,name:"Notes · List 2")
        let copy=WindowWorkspace.Choice(id:3,pid:21,name:"Notestack")
        let command=try #require(WindowDispatch("Read Notes in the background"))
        #expect(try command.choose([copy,notes])==notes)
        #expect(throws:WindowDispatch.Failure.self){try command.choose([notes,other])}
        #expect(throws:WindowDispatch.Failure.self){try command.choose([copy])}
    }

    @Test func spokenAndTypedJobsCanOverlapAndHaveIndependentStop() async throws {
        let defaults=try #require(BackgroundDefaults(suiteName:UUID().uuidString))
        let store=SettingsStore(defaults:defaults)
        let profiles=AgentProfiles(owner:store.profile,defaults:defaults,credentials:AgentVault())
        let a=Hold(),b=Hold()
        let hub=AgentHub(store:store,profiles:profiles) {target in target.pid==41 ? a:b}
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Foreground prompt");return nil})
        session.hub=hub
        session.canRecord={true}
        let choices=[WindowWorkspace.Choice(id:101,pid:41,name:"Calculator"),
                     WindowWorkspace.Choice(id:102,pid:42,name:"Preview")]
        hub.findTarget={try $0.choose(choices)}
        defer {session.stop();hub.shutdown()}
        session.draft="Read the result in Calculator in the background"
        session.send(store)
        for _ in 0..<100 where !a.started {try await Task.sleep(for:.milliseconds(5))}
        #expect(hub.controlledTask?.target==choices[0] && hub.running==1 && a.started)
        let request="Read Preview in the background"
        session.acceptLocalFinal(request,turn:1,store:store,accepted:.task(request))
        for _ in 0..<100 where !b.started {try await Task.sleep(for:.milliseconds(5))}
        #expect(hub.running==2 && hub.controlledTask?.target==choices[1])
        #expect(!session.agentActive && hub.pinned==nil)
        session.acceptLocalFinal("Pause",turn:2,store:store,accepted:.task("Pause"))
        #expect(hub.controlledTask?.paused==true && hub.active(for:choices[0])?.paused==false)
        session.acceptLocalFinal("Cancel",turn:3,store:store,accepted:.cancel)
        #expect(hub.running==1 && b.closed && !a.closed)
        session.acceptLocalFinal("Stop everything",turn:4,store:store,accepted:.clear)
        #expect(hub.running==0 && a.closed)
    }

    @Test func automaticTargetsOnlyOneExplicitlyQualifiedInactiveApp() throws {
        let main=WindowWorkspace.Choice(id:10,pid:50,name:"Preview · Plan")
        let sameName=WindowWorkspace.Choice(id:11,pid:51,name:"Preview · Another")
        let request=try #require(WindowDispatch("Explain the invoice in Preview",automatic:true))
        let apps:[(pid:pid_t,name:String)]=[(42,"Notes"),(50,"Preview")]
        let scoped=try #require(request.independent(in:apps,front:42))
        #expect(try scoped.choose([sameName,main])==main)
        #expect(request.independent(in:apps,front:50)==nil)
        #expect(request.independent(in:apps+[(51,"Preview")],front:42)==nil)
        #expect(request.independent(in:apps,front:nil)==nil)
        for goal in ["Read this","Type Hello in Preview","In Preview, type Hello","Inside Preview, close the document",
                     "Compare Notes in Preview","Explain Preview","Summarize this in Preview then save"] {
            let item=try #require(WindowDispatch(goal,automatic:true))
            #expect(item.independent(in:apps,front:42)==nil)
        }
    }

    @Test func missingExplicitDestinationCannotFallBackToAControlName() throws {
        let decoy=WindowWorkspace.Choice(id:3,pid:42,name:"Contacts")
        let target=WindowWorkspace.Choice(id:4,pid:43,name:"Ledger")
        for text in ["Press Contacts in Ledger in the background","Inside Ledger, press Contacts while I work"] {
            let request=try #require(WindowDispatch(text))
            #expect(throws:WindowDispatch.Failure.self) {try request.choose([decoy])}
            #expect(throws:WindowDispatch.Failure.self) {try request.choose([decoy,target])}
            #expect(try request.choose([target])==target)
        }
        #expect(WindowDispatch("Type \"in the background\"")==nil)
    }

    @Test func quotedContentCannotSelectAnInactiveApp() throws {
        let apps:[(pid:pid_t,name:String)]=[(42,"Notes"),(50,"Preview")]
        for text in ["Find \"in Preview\"","Read “in Preview”","In Preview's guide explain this","In Preview"] {
            let request=try #require(WindowDispatch(text,automatic:true))
            #expect(request.independent(in:apps,front:42)==nil)
        }
        for text in ["Please read this in Preview.","Could you read this in Preview please?","In Preview, read this."] {
            let request=try #require(WindowDispatch(text,automatic:true))
            #expect(request.independent(in:apps,front:42)?.expectedProcess==50)
        }
    }

    @Test func liveVoiceCanGiveIndependentOrdersDuringADeferredJobAndAfterSilence() async throws {
        let defaults=try #require(BackgroundDefaults(suiteName:UUID().uuidString))
        let store=SettingsStore(defaults:defaults)
        #expect(store.value("workMode")=="Foreground")
        let hold=Hold()
        let hub=AgentHub(store:store,profiles:AgentProfiles(owner:store.profile,defaults:defaults,credentials:AgentVault())){_ in hold}
        let choice=WindowWorkspace.Choice(id:9,pid:45,name:"Chess")
        hub.findTarget={try $0.choose([choice])}
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Unexpected model request");return nil})
        session.hub=hub
        session.canRecord={true}
        let voice=VoiceSession()
        let now=ContinuousClock.now
        var elapsed=0
        session.conversationNow={now.advanced(by:.seconds(elapsed))}
        var actions=[InstantCommand]()
        session.runInstant={action in actions.append(action);return .init("Shortcut sent")}
        session.bindLiveVoice(voice,store:store)
        voice.onWords={n,text in session.acceptLocalFinal(text,turn:n,store:store,accepted:voice.acceptedDirective)}
        defer {session.stop();hub.shutdown()}
        voice.receiveCaption("Play chess",final:true)
        await session.waitForTask()
        let match=try #require(hub.controlledTask)
        #expect(match.target==choice && hub.pinned==nil)
        voice.receiveCaption("Go fast, fast",final:true)
        #expect(match.pace == .faster)
        #expect(LocalChess.searchMilliseconds(match.pace)<LocalChess.searchMilliseconds(.normal))
        voice.receiveCaption("After this, open a new tab",final:true)
        #expect(session.queuedSpeech.count==1)
        for phrase in ["And also open the new tab","Now open a tab","Go to the previous tab"] {
            elapsed+=75
            voice.receiveCaption(phrase,final:true)
            await session.waitForTask()
            #expect(match.active && !match.paused)
            #expect(session.mode == .recording)
        }
        #expect(actions == [.newTab,.newTab,.previousTab])
        #expect(session.queuedSpeech.count==1)
        match.finish(true,"Done")
        for _ in 0..<60 where actions.count<4 {try await Task.sleep(for:.milliseconds(5))}
        #expect(actions == [.newTab,.newTab,.previousTab,.newTab])
        #expect(session.queuedSpeech.isEmpty && !session.agentActive)
    }

    @Test func askingAgainDoesNotLoseAnActiveGameOrUnpauseIt() async throws {
        let defaults=try #require(BackgroundDefaults(suiteName:UUID().uuidString))
        let store=SettingsStore(defaults:defaults)
        let hold=Hold()
        let hub=AgentHub(store:store,profiles:AgentProfiles(owner:store.profile,defaults:defaults,credentials:AgentVault())){_ in hold}
        var lookups=0
        let choice=WindowWorkspace.Choice(id:9,pid:45,name:"Chess")
        hub.findTarget={request in lookups+=1;return try request.choose([choice])}
        let session=ComposerSession(respond:{_,_,_ in Issue.record("Unexpected model request");return nil})
        let voice=VoiceSession()
        session.hub=hub
        session.canRecord={true}
        session.runInstant={action in
            #expect(action == .open("Chess"))
            return .init("Opened")
        }
        session.bindLiveVoice(voice,store:store)
        voice.onWords={ [weak session, weak voice] n,text in
            session?.acceptLocalFinal(text,turn:n,store:store,accepted:voice?.acceptedDirective)
        }
        defer {session.stop();hub.shutdown()}
        for phrase in ["Open Chess","Play chess."] {
            voice.receiveCaption(phrase,final:true)
            await session.waitForTask()
        }
        let original=try #require(hub.controlledTask)
        for phrase in ["Play chess","Please play chess.","Pause","Can you play chess?"] {
            voice.receiveCaption(phrase,final:true)
            await session.waitForTask()
            #expect(hub.controlledTask === original)
            #expect(hub.tasks.count==1 && lookups==1 && session.mode == .recording)
        }
        #expect(original.paused)
        voice.receiveCaption("Resume",final:true)
        #expect(!original.paused)
        voice.receiveCaption("Stop",final:true)
        #expect(!original.active && hub.running==0)
        #expect(session.mode == .recording)
    }

    @Test func auxiliaryPanelCannotMasqueradeAsTheTargetDocument() {
        let main=CGRect(x:16,y:728,width:971,height:712)
        let panel=CGRect(x:22,y:734,width:66,height:20)
        func sibling(_ modal:Bool?,_ frame:CGRect,_ subrole:String=kAXDialogSubrole)->Bool {
            WindowWorkspacePolicy.nonmodalSibling(role:kAXWindowRole,subrole:subrole,modal:modal,frame:frame,selected:main)
        }
        #expect(sibling(false,panel))
        #expect(!sibling(nil,panel) && !sibling(true,panel))
        #expect(!sibling(false,main) && !sibling(false,panel,kAXSystemDialogSubrole))
        #expect(!sibling(false,main.offsetBy(dx:1,dy:0)))
    }

    @Test func localWindowLayoutWorksWithoutAnEmbeddingOrAPI() async throws {
        let defaults=try #require(BackgroundDefaults(suiteName:UUID().uuidString))
        let store=SettingsStore(defaults:defaults)
        let profiles=AgentProfiles(owner:store.profile,defaults:defaults,credentials:AgentVault())
        let route=AgentRoute(store:store,profiles:profiles,custom:nil)
        let goal="Make the Chrome tab half of the screen"
        #expect(!AgentEvidence.matchesPlacement("left",goal:goal,app:"Preview"))
        #expect(!AgentEvidence.matchesPlacement("right",goal:goal,app:"Google Chrome"))
        #expect(!AgentEvidence.matchesPlacement("left",goal:"Do not move the window to the left",app:"Google Chrome"))
        let world=SimulatedDesktop()
        world.app="Google Chrome"
        world.workArea=CGRect(x:-1000,y:0,width:1000,height:800)
        world.afterCommand={_,desktop in desktop.windowBounds=CGRect(x:-1000,y:0,width:500,height:800)}
        let loop=AgentLoop(world:world,store:store,limit:1,route:route) {_,_,_ in
            Issue.record("Unexpected primary call for a recognized local layout")
            return nil
        }
        let result=try await loop.run(goal,spoken:true)
        #expect(result.completed && result.calls==0 && world.frames==2)
        #expect(world.performed.map{$0.options["window"]}==["left"])
    }

    @Test func liveRecognitionRespectsRegionAndUserOverride() {
        let locale=Locale(identifier:"en_US@rg=inzzzz")
        #expect(LiveSpeechLocale.preferred("",current:locale).identifier=="en_IN")
        #expect(LiveSpeechLocale.preferred("en_GB",current:locale).identifier=="en_GB")
        #expect(LiveSpeechLocale.preferred("",current:Locale(identifier:"de_DE")).identifier=="de_DE")
    }
}
#endif
