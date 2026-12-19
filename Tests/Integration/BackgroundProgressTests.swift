#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant
@testable import AssistantCore

/// Regressions for delayed evidence, interrupted batches and multi-step navigation.
/// All planner replies are scripted letters resolved by LocalWindowPlanner.
@MainActor struct BackgroundProgressTests {
    typealias Rows=WindowWorkspaceRows<Int>
    private func agent(_ surface:any WindowSurface)->WindowAgent {
        WindowAgent(target:.init(id:111,pid:222,name:"Review"),surface:surface,provider:"Fixture",
                    profileID:AgentProfile.onDevice.id,external:false,vision:false,limit:20,deadline:.seconds(8))
    }
    private static func entry(_ id:Int,_ label:String,button:Bool=false,parent:Int=42)->Rows.Entry {
        .init(identity:id,control:.init(role:button ? "AXButton":"AXStaticText",title:label,
              bounds:CGRect(x:30,y:60,width:90,height:20),actions:button ? ["AXPress"]:[]),parent:parent)
    }

    @Test func eightImmediateConfirmationsOutliveTheFiveReceiptHistory() async {
        let s=BackgroundDriveTests.Surface(), job=agent(s)
        job.run("Press "+Array(repeating:"Increment",count:8).joined(separator:" then ")) { raw,_,_ in
            try LocalWindowPlanner(raw).resolve("A")
        }
        await job.waitUntilDone()
        #expect(job.complete && s.actions.count==8 && s.count==8)
    }

    @Test func pressConfirmedByStandaloneWaitMustAdvanceExactlyOnce() async {
        let s=BackgroundDriveTests.Surface(), job=agent(s)
        s.ignore=true
        var headers=[Int]()
        // First press takes effect during the first WAIT read. Other presses are immediate.
        s.onFrame={ [weak s] in
            guard let s,s.watched==4 else {return}
            s.count=1
            s.ignore=false
        }
        job.run("Press Increment then Increment") { raw,_,_ in
            let view=try LocalWindowPlanner(raw)
            headers.append(Int(raw.components(separatedBy:"Verified presses ").last!.prefix(while:{$0.isNumber})) ?? -1)
            return try view.resolve(job.calls==2 ? "WAIT Score 1":"A")
        }
        await job.waitUntilDone()
        #expect(job.complete && s.actions.count==2 && s.count==2)
        #expect(headers==[0,0,1])
    }

    @Test func pauseDuringANonfinalPressCannotRepeatThatStep() async {
        let s=BackgroundDriveTests.Surface(), job=agent(s)
        s.onPress={ [weak job] in job?.setPaused(true) }
        job.run("Press Increment then Increment") { raw,_,_ in try LocalWindowPlanner(raw).resolve("A") }
        for _ in 0..<100 where !job.paused {try? await Task.sleep(for:.milliseconds(5))}
        #expect(job.paused && s.count==1)
        s.onPress=nil
        job.setPaused(false)
        await job.waitUntilDone()
        #expect(job.complete && s.actions.count==2 && s.count==2)
    }

    @Test func terminalEvidenceArrivingOnFourthObservationIsReadOnly() async {
        let s=BackgroundDriveTests.Surface(), job=agent(s)
        s.ignore=true
        s.onFrame={ [weak s] in if s?.watched==4 {s?.count=1} }
        job.run("Press Increment") { raw,_,_ in try #require(try LocalWindowPlanner(raw).directButtonPlan()) }
        await job.waitUntilDone()
        #expect(job.complete && s.watched==4 && s.actions==["press"] && job.calls==0)
    }

    @MainActor private final class Pages:WindowSurface {
        var rows=Rows()
        var current=1
        var pressLabels=[String]()
        let stepper:Bool
        init(stepper:Bool) {self.stepper=stepper}
        func readWindow() async throws ->WindowSample {
            let row=BackgroundProgressTests.entry
            var entries=[row(80,"Help",true,888)]
            if stepper {
                entries += [row(12,"Next",true,42),row(13,"Previous",true,42),row(14,"Page \(current) of 12",false,42)]
            } else if current==1 {
                entries += [row(1,"Choose a color",false,42),row(2,"Continue",true,42),row(3,"Later",true,42)]
            } else {
                entries += [row(4,"Choose a size",false,77),row(5,current==2 ? "Finish":"Review",true,77)]
            }
            let text=try rows.publish(entries)
            return WindowSample(image:Data(),text:text,size:.zero,readback:rows.readback)
        }
        func press(_ index:Int) async throws {
            let c=try rows.lookup(index,.press).control
            pressLabels.append(c.label)
            switch c.label {
            case "Continue","Finish","Next": current+=1
            case "Previous": current-=1
            default: throw WindowPlanError.unsupported
            }
            rows.completed(index,.press)
        }
        func set(_ index:Int,value:String) async throws {throw WindowPlanError.unsupported}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.unsupported}
        func close() {}
    }

    @Test func unchangedHelpButtonMustNotMaskAReplacedWizardPage() async {
        let s=Pages(stepper:false),job=agent(s)
        job.run("Press Continue then Finish") { raw,_,_ in try LocalWindowPlanner(raw).resolve("B") }
        await job.waitUntilDone()
        #expect(job.complete && s.pressLabels==["Continue","Finish"] && s.current==3)
    }

    @Test func stableNextPreviousAndASiblingPageIndicator() async {
        let s=Pages(stepper:true),job=agent(s)
        job.run("Press Next then Next then Next then Next then Next then Next then Previous") { raw,_,_ in
            let view=try LocalWindowPlanner(raw)
            return try view.resolve(view.input.contains("Goal: Press Previous") ? "C":"B")
        }
        await job.waitUntilDone()
        #expect(job.complete && s.pressLabels==Array(repeating:"Next",count:6)+["Previous"] && s.current==6)
    }

    @Test func paginationRejectsUnrelatedOrAmbiguousChanges() throws {
        for (old,new,id,parent,extra) in [
            ("Page 1 of 5","Page 3 of 5",2,42,false),("Page 2 of 5","Page 1 of 5",2,42,false),
            ("Page 1 of 5","Page 2 of 6",2,42,false),("Page 1 of 5","Page 2 of 5",22,42,false),
            ("Page 1 of 5","Page 2 of 5",2,333,false),("Page 1 of 5","Page 2 of 5",2,42,true),
            ("Clock 1 of 5","Clock 2 of 5",2,42,false),("Page 5 of 5","Page 6 of 5",2,42,false)
        ] {
            var rows=Rows()
            let common=[Self.entry(1,"Next",button:true)]+(extra ? [Self.entry(3,"Page 2 of 8")]:[])
            _=try rows.publish(common+[Self.entry(2,old,parent:parent)])
            let start=rows.readback
            _=try rows.publish(common+[Self.entry(id,new,parent:parent)])
            #expect(!start.confirms([.press(1)],in:rows.readback))
        }
    }

    @Test func stableShellAndOnlyOneChangedControlCannotVerifyAPress() throws {
        var rows=Rows()
        let help=Self.entry(11,"Help",button:true,parent:666)
        _=try rows.publish([Self.entry(1,"Continue",button:true),help,Self.entry(9,"Notes")])
        let old=rows.readback
        _=try rows.publish([Self.entry(2,"Finish",button:true),help,Self.entry(9,"Notes")])
        #expect(!old.confirms([.press(1)],in:rows.readback))
        _=try rows.publish([Self.entry(2,"Finish",button:true),help,Self.entry(12,"Clock 01:42")])
        var clipped=rows.readback
        clipped.complete=false
        #expect(!old.confirms([.press(1)],in:clipped))
    }

    @Test func managedTargetPastPlainPlannerBoundaryRemainsReachable() async throws {
        let s=BackgroundDriveTests.Surface(),job=agent(s)
        let filler=Array(repeating:"Overview and notes",count:8).joined(separator:" ")
        s.prependRows=(10...41).map{"[#\($0)] AXStaticText \"\(filler)\" (read)\n"}.joined()
        #expect(s.prependRows.count>5000)
        let plain=WindowAgent.exposed(s.prependRows+"[#1] AXButton \"Increment\" (press)",plannerLimit:5000)
        #expect(!plain.ids.contains(1))
        job.run("Press Increment") { raw,_,_ in
            #expect(raw.contains("[#1] AXButton"))
            return try #require(try LocalWindowPlanner(raw).directButtonPlan())
        }
        await job.waitUntilDone()
        #expect(job.complete && s.actions==["press"] && job.calls==0)
    }

    @Test func retainedShellCannotHideUnrelatedPanelsOrRecycledLabels() throws {
        var rows=Rows()
        let help=Self.entry(64,"Help",button:true,parent:900)
        _=try rows.publish([Self.entry(1,"Continue",button:true),Self.entry(2,"Choose a color"),help])
        let old=rows.readback
        // The disappearing button and the new text and control are unrelated.
        _=try rows.publish([Self.entry(3,"New dashboard",parent:150),Self.entry(4,"Finish",button:true,parent:155),help])
        #expect(!old.confirms([.press(1)],in:rows.readback))
        _=try rows.publish([Self.entry(5,"Choose a size"),Self.entry(6,"Continue",button:true),help])
        #expect(!old.confirms([.press(1)],in:rows.readback))
        _=try rows.publish([Self.entry(7,"Choose a size"),Self.entry(8,"Finish",button:true),help])
        var clipped=rows.readback
        clipped.complete=false
        #expect(!old.confirms([.press(1)],in:clipped))
    }
}
#endif
