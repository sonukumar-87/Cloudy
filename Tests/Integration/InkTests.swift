#if SWIFT_PACKAGE
import Testing
import AppKit
import SwiftUI
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct InkTests {
    private static let illustration = ##"{"summary":"Star","marks":[{"kind":"fill","points":[[500,260],[570,430],[740,430],[610,550],[660,730],[500,620],[340,730],[390,550],[260,430],[430,430]],"color":"#FFDB36","width":null,"text":null},{"kind":"line","points":[[430,510],[500,550],[570,510]],"color":"#262626","width":5,"text":null}]}"##
    private static let wireframe = #"{"summary":"Pyramid","vertices":[[0,1,0],[-1,-1,0],[1,-1,0],[0,-1,1]],"edges":[[0,1],[0,2],[0,3],[1,2],[2,3],[3,1]]}"#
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
}
#endif
