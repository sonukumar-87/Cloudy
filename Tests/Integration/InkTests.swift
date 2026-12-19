#if SWIFT_PACKAGE
import Testing
import AppKit
import SwiftUI
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct InkTests {
    private static let illustration = ##"{"summary":"Star","marks":[{"kind":"fill","points":[[500,260],[570,430],[740,430],[610,550],[660,730],[500,620],[340,730],[390,550],[260,430],[430,430]],"color":"#FFDB36","width":null,"text":null},{"kind":"line","points":[[430,510],[500,550],[570,510]],"color":"#262626","width":5,"text":null}]}"##
    private static let wireframe = #"{"summary":"Pyramid","vertices":[[0,1,0],[-1,-1,0],[1,-1,0],[0,-1,1]],"edges":[[0,1],[0,2],[0,3],[1,2],[2,3],[3,1]]}"#

    private func settings()->SettingsStore {
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        for key in ["effectSound","spokenStatus","motionFX"] {_=store.set(key,"0")}
        return store
    }

    private func drawingSession(_ world:SimulatedDesktop,respond:@escaping ComposerSession.Responder)->ComposerSession {
        let session=ComposerSession(run:{_ in Issue.record("Unexpected app action");throw CancellationError()},respond:respond)
        session.injectedWorld=world
        session.canRecord={true}
        session.capture={_ in Issue.record("Unexpected capture");throw CancellationError()}
        session.readScreen={_ in Issue.record("Unexpected screen reading");throw CancellationError()}
        session.runInstant={_ in Issue.record("Unexpected shortcut");throw CancellationError()}
        session.yieldFocus={Issue.record("Unexpected desktop handoff")}
        return session
    }

    private func submit(_ text:String,spoken:Bool,to session:ComposerSession,store:SettingsStore) async {
        if spoken {
            session.mode = .transcribing
            session.acceptTranscript(text,ask:true,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
        } else {
            session.draft=text
            session.send(store)
        }
        await session.waitForTask()
    }

    @Test func routing() {
        #expect(InkIntent.parse("Play stone paper scissors") == .face)
        #expect(InkIntent.parse("Draw me a crown on my face") == .face)
        #expect(InkIntent.parse("Draw a melon") == .sketch)
        #expect(InkIntent.parse("Make a dot") == .basic("dot","yellow"))
        #expect(InkIntent.parse("Draw a red circle on my screen") == .basic("circle","red"))
        #expect(InkIntent.parse("Draw a cartoon with a red hat") == .sketch)
        #expect(InkIntent.parse("Show a 3D cube") == .cube)
        #expect(InkIntent.parse("Make a 3D model of this video") == .solid(true))
        #expect(InkIntent.parse("Explain this diagram") == .screen)
        #expect(InkIntent.parse("Write Hello on my screen") == .words("Hello"))
        #expect(InkIntent.parse("What is the capital of India?") == nil)
        #expect(LocalRequest.parse("Open the webcam") == .app("Photo Booth"))
        #expect(LocalRequest.parse("Open report.pdf") == nil)
        #expect(LocalRequest.publicHomepage("amazon-.com",name:"Amazon") == nil)
    }

    @Test func standaloneNeedsACompleteIndependentRequest() {
        #expect(InkIntent.standalone("Hey Cloudy, could you draw me a purple triangle, please?") == .basic("triangle","purple"))
        #expect(InkIntent.standalone("Show a 3D cube") == .cube)
        #expect(InkIntent.standalone("Draw a melon on my screen.") == .sketch)
        #expect(InkIntent.standalone("Draw a picture of a cup of water") == .sketch)
        #expect(InkIntent.standalone("Create a diagram of the water cycle") == .sketch)
        #expect(InkIntent.standalone("Sketch a wireframe pyramid") == .solid(false))
        for goal in ["Explain this diagram","How do I draw a cube?","Is there a star on my screen?",
                     "Draw what you see","Draw this","Draw something","Draw it again","Draw the same cat",
                     "Draw me a crown on my face","Make a 3D model of this video","Draw my window",
                     "Draw a star next to the selected text","Draw a line under the heading",
                     "Draw a diagram of the data on my screen","Draw a sketch of the image",
                     "Draw a bar chart of column B","Sketch rows 3 through 5","Draw a pie chart of sales",
                     "Draw a diagram of B12","Draw a histogram of expenses","Sketch the values in Sheet1",
                     "Draw a circle around Submit","Draw an arrow pointing to Save","Sketch a cat in Preview",
                     "Draw a cube using Blender","In Notes draw a cube","Open Figma and draw a cube","Draw a cat with Photoshop",
                     "Draw a star and open Finder","Draw a star; click Save","Draw a dog\npress return",
                     "Draw conclusions","Don't draw a cube","He said draw a cube","Write Hello on my screen"] {
            #expect(InkIntent.standalone(goal)==nil,Comment(rawValue:goal))
        }
    }

    @Test func aDrawingAdditionKeepsPriorGeometryWithoutReadingTheDisplay() async throws {
        let store=settings(),world=SimulatedDesktop()
        let hat=##"{"summary":"Hat","marks":[{"kind":"line","points":[[420,360],[500,280],[580,360]],"color":"#FF5555"}]}"##
        var calls=0
        let session=drawingSession(world) {_,trial,emit in
            calls+=1
            #expect(trial.drawing == .diagram && trial.orderedImages.isEmpty)
            #expect(trial.text.contains("Draw a circle") && trial.text.contains("Add a hat to it"))
            #expect(trial.text.contains("ellipse [360,360][640,640]"))
            emit(hat,0)
            return nil
        }
        await submit("Draw a circle",spoken:false,to:session,store:store)
        await submit("Add a hat to it",spoken:true,to:session,store:store)
        #expect(session.answer=="Hat" && calls==1 && world.frames==0 && world.performed.isEmpty)
        let combined=try InkScene.basic("circle","yellow").adding(InkDocument.decode(hat,solid:false))
        #expect(combined.marks.count==2 && combined.isotropic)
        #expect(!InkIntent.addsToDrawing("Add a hat to it in Preview"))
        #expect(!InkIntent.addsToDrawing("Add a chart to it"))
    }

    @Test func defaultShapesAndRepeatsNeverReadOrPlan() async {
        let store=settings()
        #expect(!store.enabled("localFast"))
        for spoken in [false,true] {
            let world=SimulatedDesktop()
            let session=drawingSession(world) {_,_,_ in Issue.record("Unexpected model call");throw CancellationError()}
            for (goal,answer) in [("Draw a star","Yellow star"),("Make a dot","Yellow dot"),
                                  ("Draw a red circle on my screen","Red circle"),("Draw a blue square","Blue square"),
                                  ("Draw a triangle","Yellow triangle"),("Draw a green line","Green line"),
                                  ("Draw a cube","Wireframe cube"),("Show a 3D cube","Wireframe cube"),
                                  ("Do that again","Wireframe cube")] {
                await submit(goal,spoken:spoken,to:session,store:store)
                #expect(session.answer==answer && session.notice.isEmpty && session.draft.isEmpty,Comment(rawValue:goal))
                #expect(!session.drawing && !session.busy && !session.agentActive)
                #expect(session.activity.entries.first?.path == .drawing)
                #expect(session.activity.entries.first?.calls == 0)
            }
            #expect(world.frames==0 && world.prepares==0 && world.performed.isEmpty)
        }
    }

    @Test func newIllustrationsOnlySendTheCurrentTextAndReplayValidatedInk() async {
        let store=settings()
        for spoken in [false,true] {
            for solid in [false,true] {
                let world=SimulatedDesktop()
                let goal=solid ? "Draw a 3D pyramid":"Draw a cartoon star with a face"
                let reply=solid ? Self.wireframe:Self.illustration
                var calls=0
                let session=drawingSession(world) {profile,trial,emit in
                    calls+=1
                    #expect(profile==store.profile && trial.model==store.value("agent"))
                    #expect(trial.text==goal && trial.agentInstructions==nil && !trial.homepageLookup)
                    #expect(trial.image==nil && trial.earlierImages.isEmpty)
                    #expect(trial.drawing == (solid ? .solid:.diagram))
                    let payload=try #require(JSONSerialization.jsonObject(with:trial.body()) as? [String:Any])
                    let format=try #require((payload["text"] as? [String:Any])?["format"] as? [String:Any])
                    #expect(payload["input"] as? String == goal && format["strict"] as? Bool == true)
                    #expect(format["name"] as? String == (solid ? "wireframe":"display_ink"))
                    emit(String(reply.prefix(20)),1)
                    emit(String(reply.dropFirst(20)),2)
                    return "fast"
                }
                await submit("Draw a star",spoken:spoken,to:session,store:store)
                await submit(goal,spoken:spoken,to:session,store:store)
                let expected=solid ? "Pyramid":"Star"
                #expect(session.answer==expected && session.notice.isEmpty && session.draft.isEmpty)
                #expect(session.activity.entries.first?.calls==1 && session.activity.entries.first?.state == .finished)
                await submit("Again",spoken:spoken,to:session,store:store)
                #expect(session.answer==expected && session.activity.entries.first?.calls==0)
                #expect(calls==1 && world.frames==0 && world.prepares==0 && world.performed.isEmpty)
            }
        }
    }

    private struct NoCredentials:AgentCredentialStore {
        func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
        func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
        func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
    }

    @Test func selectedTextOnlyRouteAndLocalPolicyApplyBeforeAndAfterDispatch() async throws {
        let store=settings(),world=SimulatedDesktop()
        let profiles=AgentProfiles(owner:store.profile,defaults:PlannerMemoryDefaults(),credentials:NoCredentials())
        let hub=AgentHub(store:store,profiles:profiles)
        hub.foregroundPID={42}
        hub.runningApps={[]}
        let local=AgentProfile(name:"Fixture",baseURL:"http://127.0.0.1:1234/v1",model:"vectors",vision:false)
        try await profiles.save(local,newKey:nil)
        profiles.select(local.id)
        let context=hub.route.context
        var calls=0
        let session=drawingSession(world) {id,trial,emit in
            calls+=1
            #expect(id==context && trial.model==local.model && trial.drawing == .diagram)
            #expect(trial.agentInstructions==InkDocument.instructions(solid:false))
            #expect(trial.image==nil && trial.earlierImages.isEmpty && trial.text=="Draw a smiling star")
            if calls==2 {profiles.select(nil)}
            emit(Self.illustration,1)
            return nil
        }
        session.hub=hub
        await submit("Draw a smiling star",spoken:false,to:session,store:store)
        #expect(session.answer=="Star" && calls==1)
        await submit("Draw a smiling star",spoken:true,to:session,store:store)
        #expect(session.answer.isEmpty && !session.notice.isEmpty && calls==2)
        try #require(profiles.setLocalOnly(true))
        try #require(profiles.selected==nil)
        await submit("Draw a melon",spoken:false,to:session,store:store)
        #expect(session.notice==WindowPlanError.localOnly.errorDescription && calls==2)
        #expect(session.activity.entries.first?.calls==0)
        await submit("Draw a cube",spoken:false,to:session,store:store)
        #expect(session.answer=="Wireframe cube" && calls==2 && world.frames==0 && world.performed.isEmpty)
        hub.foregroundPID={43}
        await submit("Again",spoken:true,to:session,store:store)
        #expect(session.notice=="Name the app and request again." && calls==2 && world.frames==0)
    }

    @Test func scopedModesCannotUseTheIndependentOverlay() async throws {
        for mode in ["Guide","Private","Background"] {
            let store=settings(),world=SimulatedDesktop()
            try #require(store.set("workMode",mode))
            try #require(store.set("localFast","1"))
            let session=drawingSession(world) {_,_,_ in Issue.record("Unexpected dispatch");throw CancellationError()}
            for goal in ["Draw a cube","Draw a star","Sketch a fox"] {
                await submit(goal,spoken:false,to:session,store:store)
                #expect(!session.notice.isEmpty && session.answer.isEmpty && !session.busy)
            }
            #expect(session.activity.entries.isEmpty && world.frames==0 && world.performed.isEmpty)
        }
    }

    @Test func anchoredAndAppDrawingRequestsStillObserve() async {
        let store=settings()
        for goal in ["Draw a cat in Preview","Draw a circle around this button","How do I draw a cube?",
                     "Draw a bar chart of column B"] {
            let world=SimulatedDesktop()
            let session=ComposerSession(respond:{_,trial,emit in
                #expect(trial.drawing==nil && trial.image != nil && trial.agentInstructions != nil)
                emit("finish [answer] Observed\n",0)
                return nil
            })
            session.injectedWorld=world
            session.canRecord={true}
            await submit(goal,spoken:false,to:session,store:store)
            #expect(session.answer=="Observed" && world.frames==1)
        }
    }

    @Test func aSpokenDrawingInterruptingPausedWorkKeepsTheAgentContext() async {
        let store=settings(),world=SimulatedDesktop()
        let session=ComposerSession(respond:{_,trial,emit in
            #expect(trial.drawing==nil && trial.image != nil)
            #expect(trial.text.contains("Describe the receipt") && trial.text.contains("Draw a star"))
            emit("finish [answer] Observed\n",0)
            return nil
        })
        session.injectedWorld=world
        session.canRecord={true}
        session.draft="Describe the receipt"
        session.send(store)
        session.pauseControl()
        session.acceptLocalFinal("Draw a star",turn:2,store:store,accepted:.task("Draw a star"))
        await session.waitForTask()
        #expect(session.answer=="Observed" && session.pausedRequest==nil && world.frames==1)
    }

    @Test func mixedOrInvalidDrawingRepliesFailWithoutVisualRetry() async {
        let store=settings(),valid=Self.illustration
        for reply in ["click 10,10\nfinish Done",valid+"\npress return",
                      valid.replacingOccurrences(of:#""summary""#,with:#""action":"open Finder","summary""#),
                      valid.replacingOccurrences(of:#""kind":"line""#,with:#""kind":"line","command":"click""#),
                      valid.replacingOccurrences(of:"Star",with:#"Star\npress return"#),
                      valid.replacingOccurrences(of:"line",with:"click"),valid.replacingOccurrences(of:"740",with:"1001"),
                      valid+String(repeating:" ",count:InkDocument.byteLimit)] {
            let world=SimulatedDesktop()
            var calls=0
            let session=drawingSession(world) {_,trial,emit in
                calls+=1
                #expect(trial.image==nil && trial.drawing == .diagram)
                emit(reply,0)
                return nil
            }
            await submit("Sketch a fox",spoken:false,to:session,store:store)
            #expect(session.answer.isEmpty && !session.notice.isEmpty && session.draft=="Sketch a fox")
            #expect(!session.busy && !session.drawing && session.activity.entries.first?.state == .failed)
            #expect(calls==1 && world.frames==0 && world.performed.isEmpty)
        }
    }

    @Test func voicePauseHoldsTheDrawingUntilResumeWithoutASecondCall() async {
        let store=settings(),world=SimulatedDesktop()
        @MainActor final class Source { weak var session:ComposerSession? }
        let source=Source()
        var calls=0
        let session=drawingSession(world) {_,_,emit in
            calls+=1
            source.session?.acceptLocalFinal("Pause",turn:2,store:store)
            emit(Self.illustration,0)
            return nil
        }
        source.session=session
        session.draft="Sketch a fox"
        session.send(store)
        for _ in 0..<100 where calls==0 {await Task.yield()}
        try? await Task.sleep(for:.milliseconds(80))
        #expect(calls==1 && session.drawing && session.answer.isEmpty && session.notice.contains("paused"))
        session.acceptLocalFinal("Resume",turn:3,store:store)
        if session.notice.contains("paused") {session.cancelOne(store)}
        await session.waitForTask()
        #expect(calls==1 && !session.drawing && session.answer=="Star" && world.frames==0)
    }

    @Test func cancellationDiscardsEvenACompleteLateDrawing() async {
        @MainActor final class Source { weak var session:ComposerSession? }
        let store=settings()
        for spoken in [false,true] {
            let world=SimulatedDesktop()
            let source=Source()
            var calls=0
            let session=drawingSession(world) {_,trial,emit in
                calls+=1
                #expect(trial.drawing == .diagram && trial.orderedImages.isEmpty)
                emit(Self.illustration,1)
                #expect(source.session?.drawing==true && source.session?.answer.isEmpty==true)
                source.session?.cancelOne(store)
                await Task.yield()
                #expect(Task.isCancelled)
                return nil
            }
            source.session=session
            await submit("Draw a cartoon with a red hat",spoken:spoken,to:session,store:store)
            #expect(calls==1 && world.frames==0 && world.prepares==0 && world.performed.isEmpty)
            #expect(!session.busy && !session.drawing && session.answer.isEmpty)
            #expect(session.activity.entries.first?.state == .stopped)
        }
    }
    @Test func editorStaysAnchoredAndOnlyGrowsVertically() {
        let session = ComposerSession()
        let bounds = CGRect(x:-1810,y:72,width:1810,height:908)
        let frame = ShortcutPanel.envelope(visible:bounds,gap:12)
        var count = 0
        session.relayout = { count += 1 }
        let w = session.fieldWidth
        for n in 1...350 {
            session.draft.append("W")
            session.measureText(CGFloat(18 * (1 + n/20)))
            #expect(session.fieldWidth == w)
            #expect(ShortcutPanel.envelope(visible:bounds,gap:12) == frame)
        }
        #expect(count <= 8)
        #expect(session.editorHeight == 175)
        session.draft = ""
        #expect(session.editorHeight == 38)
        #expect(frame.midX == bounds.midX)
    }
    @Test func overlayRasterHasInkAndAClearBackground() throws {
        let page = InkPage()
        page.motion = false
        let cube = InkScene(marks:SolidInk.cube(),summary:"Cube",isotropic:true)
        let request = try FaceInk.nameScene("Cloudy",face:CGRect(x:360,y:465,width:130,height:190),size:CGSize(width:900,height:540))
        let generated=try InkDocument.decode(Self.illustration,solid:false,standalone:true)
        let solid=try InkDocument.decode(Self.wireframe,solid:true)
        #expect(generated.isotropic && solid.isotropic && solid.marks.count==6)
        for sample in [cube,request,InkScene.basic("star","red"),generated,solid,nil] {
            page.scene = sample
            page.text = sample == nil ? "A visible answer" : ""
            let renderer = ImageRenderer(content:InkSurface(page:page).frame(width:900,height:540))
            let image = try #require(renderer.cgImage)
            let rep = NSBitmapImageRep(cgImage:image)
            var pixels = 0
            for row in stride(from:0,to:540,by:3) {
                for col in stride(from:0,to:900,by:3) {
                    if let alpha = rep.colorAt(x:col,y:row)?.alphaComponent,alpha > 0.4 { pixels += 1 }
                }
            }
            #expect(pixels > 50 && pixels < 12000)
            #expect(rep.colorAt(x:3,y:2)?.alphaComponent == 0)
        }
    }
    @Test func boundedScene() throws {
        let valid = ##"{"summary":"There","marks":[{"kind":"arrow","points":[[25,50],[680,890]],"color":"#eeee77"},{"kind":"label","points":[[10,10]],"color":"#ffffff","text":"Here"}]}"##
        #expect(try InkDocument.decode(valid,solid:false).marks.count == 2)
        for fail in [valid.replacingOccurrences(of:"890",with:"1001"),valid.replacingOccurrences(of:"arrow",with:"open"),valid.replacingOccurrences(of:"#eeee77",with:"oops"),"{}","Open Finder"] {
            #expect(throws: InkDecodingError.self) { try InkDocument.decode(fail,solid:false) }
        }
        let object = #"{"summary":"A triangle","vertices":[[0,0,0],[0,0,1],[0,1,0]],"edges":[[0,1],[1,2],[2,0]]}"#
        #expect(try InkDocument.decode(object,solid:true).marks.count == 3)
    }
    @Test func handsFreeCommitsAfterAPauseExactlyOnce() {
        var gate = SpeechPause(pauseTicks:12)
        for _ in 0..<12 { #expect(gate.advance(level:0.4) == false) }
        for _ in 0..<11 { #expect(gate.advance(level:0) == false) }
        #expect(gate.advance(level:0.5) == false)
        for _ in 0..<11 { #expect(gate.advance(level:0) == false) }
        #expect(gate.advance(level:0) == true)
        #expect(gate.advance(level:0) == false)
    }
    @Test func oneShotAndCancellation() async {
        let name = "cloudy.offline." + UUID().uuidString
        let prefs = UserDefaults(suiteName:name)!
        defer { prefs.removePersistentDomain(forName:name) }
        let settings = SettingsStore(defaults:prefs)
        _ = settings.set("effectSound","0")
        let session = ComposerSession(run:{ _ in Issue.record("No app route"); throw CancellationError() },respond:{ _,input,emit in
            #expect(input.agentInstructions != nil && input.image != nil)
            emit("label 20,10 #ffffff : ",1)
            emit("Star\nfinish Star",2)
            return "ultrafast"
        })
        let world = SimulatedDesktop()
        session.injectedWorld = world
        session.draft = "Draw a cartoon star with a face next to the selected text"
        session.send(settings)
        await session.waitForTask()
        #expect(session.answer == "Star")
        #expect(!session.drawing && session.notice.isEmpty)
        #expect(world.performed.first?.kind == .label)
        _ = settings.set("localFast","1")
        session.draft = "Draw a cube"
        session.send(settings)
        await session.waitForTask()
        #expect(session.answer == "Wireframe cube")
        session.draft = "Clear drawings"
        session.send(settings)
        #expect(session.answer == "" && !session.busy)
        session.canRecord = { true }
        session.mode = .transcribing
        session.acceptTranscript("Stop listening.",ask:true,preferences:settings,start:0)
        #expect(!session.busy && session.draft.isEmpty)
    }
    @Test func longAnswersCanBeReadInFull() {
        let words = String(repeating:"उदाहरण 👨‍👩‍👧‍👦\nHello, world! ",count:300)
        let all = ComposerSession.paginate(words,size:CGSize(width:1024,height:768))
        #expect(all.count > 1)
        #expect(all.joined() == words)
        #expect(ComposerSession.paginate(words,size:CGSize(width:1024,height:768),firstOnly:true) == Array(all.prefix(1)))
    }

    @Test func paginationKeepsGraphemesWhitespaceAndPageBounds() {
        let size = CGSize(width:360,height:360)
        let lines = "  e\u{301}\tक्षि 👩🏽‍🚀 🇮🇳\r\n\tFirst\tcolumn\t2\t\t\n\nمرحبا 世界\u{2028}"
        for text in ["", " \t\r\n ", String(repeating:lines,count:5),
                     String(repeating:"👨‍👩‍👧‍👦e\u{301}🇯🇵",count:36), String(repeating:"\r\n",count:17)] {
            let pages = ComposerSession.paginate(text,size:size)
            #expect(ComposerSession.paginate(text,size:size,firstOnly:true) == Array(pages.prefix(1)))
            #expect(pages.joined().utf8.elementsEqual(text.utf8))
            #expect(pages.flatMap { Array($0) } == Array(text))
            for page in pages {
                #expect(!page.isEmpty && page.count <= 1450)
                let bounds = (page as NSString).boundingRect(with:.init(width:size.width*0.59,height:100000),
                    options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:NSFont.systemFont(ofSize:22,weight:.semibold)])
                #expect(bounds.height*1.24 <= size.height-180)
            }
        }
    }

    @Test func previewHonorsTheSameWordBoundaryAndCharacterCapAsCompletion() {
        let size = CGSize(width:1440,height:4000)
        let accent = "e\u{301}"
        let prefix = String(repeating:accent,count:1445)+" "
        let suffix = "👩🏽‍🚀launch now"
        let text = prefix+suffix
        #expect(ComposerSession.paginate(text,size:size,firstOnly:true) == [prefix])
        #expect(ComposerSession.paginate(text,size:size) == [prefix,suffix])
        let full = String(repeating:accent,count:1450)
        #expect(ComposerSession.paginate(full,size:size) == [full])
        #expect(ComposerSession.paginate(full+accent,size:size) == [full,accent])
    }

}
#endif
