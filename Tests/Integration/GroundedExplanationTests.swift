#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantScreenText
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct GroundedExplanationTests {
    private func settings() -> SettingsStore {
        let store=SettingsStore(defaults:PlannerMemoryDefaults())
        _ = store.set("effectSound","0")
        _ = store.set("workMode","Foreground")
        _ = store.set("draw","1")
        return store
    }

    @Test func onlyScreenReferencesOptIn() {
        for text in ["explain this","can you explain this issue?","explain this with a sketch",
                     "make a sketch to explain this line","Sketch and explain this issue",
                     "Explain this line using a sketch","explain this line on the screen","Explain this error","What does this line do?",
                     "Why am I getting this error?","Explain the highlighted code"] {
            #expect(NativeShortcut.words(text).map(LocalDesktopPrompt.groundedExplanation) == true)
        }
        for text in ["Explain recursion","What does this say?","Explain this concept with a sketch",
                     "Explain this line and click OK","Type explain this","Open Notes","What is a line?"] {
            #expect(NativeShortcut.words(text).map(LocalDesktopPrompt.groundedExplanation) != true)
        }
    }

    @Test func oneObservationAndOneAnnotatedAnswer() async throws {
        let world=SimulatedDesktop()
        world.snapshotNodes=[.init(path:"1",role:"AXStaticText",label:"Missing input",state:"selected",
                                   bounds:CGRect(x:-920,y:95,width:160,height:24))]
        let loop=AgentLoop(world:world,store:settings(),limit:1) { _,trial,emit in
            #expect(trial.text.contains("Never invent coordinates"))
            #expect(trial.agentInstructions == AgentLoop.instructions)
            emit("line 80,122,240,122 #247BEE width 2\n",0)
            emit("label 270,80 #247BEE size 14 : Missing input\nfinish [answer] A required value is missing.\n",1)
            return nil
        }
        let result=try await loop.run("Can you explain this issue?",spoken:true)
        #expect(result.outcome == .answer && result.drew && result.calls == 1)
        #expect(world.performed.map(\.kind) == [.line,.label])
        #expect(world.frames == 1 && world.prepares == 0)
    }

    @Test func ambiguityOrAnInputCommandDiscardsTheEntireDrawing() async throws {
        for suffix in ["finish [ask] Which line do you mean?", "click left\nfinish [answer] Here it is.",
                       "press return\nfinish [answer] Here it is.", "click 100,100\nfinish [answer] Here it is."] {
            let world=SimulatedDesktop()
            let loop=AgentLoop(world:world,store:settings(),limit:1) { _,trial,emit in
                #expect(trial.text.contains("return only finish [ask]"))
                emit("line 80,122,240,122 #247BEE width 2\n",0)
                emit(suffix+"\n",1)
                return nil
            }
            let result=try await loop.run("Explain this",spoken:true)
            #expect(result.outcome == .ask && !result.drew)
            #expect(world.performed.isEmpty)
        }
    }

    @Test func arrowAndLabelStayInsideTheForegroundWindow() async throws {
        let world=SimulatedDesktop()
        world.windowBounds=CGRect(x:-950,y:50,width:500,height:400)
        let frame=try await world.observe()
        let prompt=LocalDesktopPrompt(explaining:"Explain this line on the screen",frame:frame,marks:true,managed:false)
        #expect(prompt.kind == .commands && prompt.input.contains("polyline"))
        for (anchor,count) in [("330,80",3),("270,125",2),("700,125",2)] {
            let source="""
            polyline 310,125 260,125 272,117 260,125 272,133 #247BEE width 2
            label \(anchor) #247BEE size 14 : Missing value
            finish [answer] The input is empty.
            """
            let batch=try CommandParser.parse(source,size:frame.space.size,pointer:frame.pointer)
            let safe=AgentLoop.explanationBatch(batch,frame:frame,marks:true)
            #expect(safe.count == count)
            #expect(safe.last?.kind == .finish)
        }
    }

    @Test func localAnswersUseRealSelectionAndNeverParseProseAsInput() async throws {
        let world=SimulatedDesktop()
        let bounds=CGRect(x:-920,y:95,width:160,height:24)
        let formula="net = gross - tax"
        let row=WindowText.Node(path:"1",role:"AXStaticText",label:formula,state:"selected",bounds:bounds)
        let editor=try #require(WindowText.Editor(value:formula,selection:NSRange(location:0,length:formula.utf16.count)))
        func doc(_ box:CGRect?)->WindowText.Node {
            .init(path:"focus",role:"AXTextArea",label:"document",state:"focused",
                  bounds:CGRect(x:-990,y:10,width:900,height:700),editor:editor,selectionBounds:box)
        }
        for (rows,marks,draw) in [([row],true,true),([doc(bounds)],true,true),([doc(nil)],true,false),
                                  ([row,row],true,false),([row],false,false),([doc(.zero)],true,false)] {
            world.snapshotNodes=rows
            let frame=try await world.observe()
            let prompt=LocalDesktopPrompt(explaining:"Explain this line",frame:frame,marks:marks,managed:true)
            #expect(prompt.kind == .read)
            if draw {#expect(prompt.input.contains("Selected text: "+formula))}
            func batch(_ answer:String)throws->[DesktopCommand] {
                let parsed=try CommandParser.parse(prompt.command(answer),size:frame.space.size,pointer:frame.pointer)
                return AgentLoop.explanationBatch(parsed,frame:frame,marks:marks)
            }
            let answer=try batch("Tax comes off gross.\npress return")
            #expect(answer.map(\.kind) == (draw ? [.line,.finish]:[.finish]))
            if draw {#expect(answer.first?.points == [CGPoint(x:80,y:124),CGPoint(x:240,y:124)])}
            for ambiguous in ["ASK", "Ask.", "", "finish [ask]"] {
                let skipped=try batch(ambiguous)
                #expect(skipped.count==1 && skipped[0].text.hasPrefix("[ask]"))
            }
        }
    }

    @Test func onePointedLineIsUsableButDoesNotOverrideASelection() async throws {
        let world=SimulatedDesktop()
        let line=WindowText.Node(path:"1",role:"AXStaticText",label:"File not found",state:"",
                                 bounds:CGRect(x:-990,y:30,width:160,height:22))
        let selected=WindowText.Node(path:"2",role:"AXStaticText",label:"Another line",state:"selected",
                                     bounds:CGRect(x:-990,y:140,width:160,height:22))
        for (rows,phrase) in [([line],"Text under pointer: File not found"),
                              ([line,selected],"Selected text: Another line"),([line,line],"Current window:")] {
            world.snapshotNodes=rows
            let frame=try await world.observe()
            let prompt=LocalDesktopPrompt(explaining:"Explain this error",frame:frame,marks:true,managed:true)
            #expect(prompt.input.contains(phrase))
            #expect(prompt.instructions.contains("likely cause"))
            let formula=LocalDesktopPrompt(explaining:"Explain this formula",frame:frame,marks:true,managed:true)
            #expect(!formula.instructions.contains("likely cause"))
            #expect(prompt.command("The path may be wrong.").hasPrefix("line ") == (phrase != "Current window:"))
        }
    }

    @Test func disabledDrawingStillAllowsText() async throws {
        let store=settings()
        _ = store.set("draw","0")
        let world=SimulatedDesktop()
        let loop=AgentLoop(world:world,store:store,limit:1) { _,trial,emit in
            #expect(trial.text.contains("No overlay commands"))
            emit("line 80,122,240,122 #247BEE width 2\nfinish [answer] The value is missing.\n",0)
            return nil
        }
        let result=try await loop.run("Explain this with a sketch",spoken:true)
        #expect(result.outcome == .answer && !result.drew)
        #expect(world.performed.isEmpty)
    }
}
#endif
