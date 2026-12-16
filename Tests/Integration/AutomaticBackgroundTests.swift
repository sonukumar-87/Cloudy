#if SWIFT_PACKAGE
import Foundation
import NaturalLanguage
import ApplicationServices
import Testing
import AssistantCore
@testable import DesktopAssistant

private final class BackgroundDefaults:UserDefaults {
    override func data(forKey key:String)->Data? {nil}
    override func set(_ value:Any?,forKey key:String) {}
}

@MainActor struct AutomaticBackgroundTests {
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

    @Test func localWindowLayoutWorksWithTheInstalledEmbeddingAndNoAPI() async throws {
        guard NLEmbedding.sentenceEmbedding(for:.english) != nil else {
            print("No installed sentence embedding for English")
            return
        }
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
