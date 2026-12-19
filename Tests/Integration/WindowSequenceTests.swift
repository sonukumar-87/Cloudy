#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct WindowSequenceTests {
    // Use the production publisher. A changed display gets a new row number
    // while its underlying identity and the keypad buttons stay in place.
    private final class Surface:WindowSurface {
        typealias Rows=WindowWorkspaceRows<Int>
        var rows=Rows()
        var entries=[Rows.Entry]()
        var displays:[String]
        var keys="0123456789.+-*/=C"
        var presses=""
        var useStaticText=false
        var closed=false
        var onRead:((Int,inout WindowSample)->Void)?
        var onPress:(()->Void)?
        var delayed=Set<Int>()

        init(_ displays:[String]) {self.displays=["0"]+displays}

        func readWindow() async throws -> WindowSample {
            guard !closed else {throw WindowPlanError.expired}
            let count=presses.count
            let paint=delayed.remove(count)==nil ? count:count-1
            let value=displays[min(paint,displays.count-1)]
            let box=CGRect(x:0,y:0,width:100,height:24)
            let output=WindowWorkspacePolicy.Control(role:useStaticText ? "AXStaticText":"AXTextField",
                title:useStaticText ? value:"Output",bounds:box,value:useStaticText ? nil:value)
            entries=[.init(identity:100,control:output,parent:200)]
            for (i,key) in keys.enumerated() {
                let rect=CGRect(x:(i%5)*32,y:(i/5+1)*32,width:30,height:30)
                entries.append(.init(identity:i,control:.init(role:"AXButton",title:String(key),
                    bounds:rect,actions:["AXPress"]),parent:200))
            }
            let text=try rows.publish(entries)
            var sample=WindowSample(image:Data(),text:text,size:.init(width:200,height:200),readback:rows.readback)
            onRead?(count,&sample)
            return sample
        }

        func press(_ index:Int) async throws {
            let button=try rows.verify(index,.press,fresh:entries)
            presses+=button.control.title
            rows.completed(index,.press)
            onPress?()
        }
        func set(_ index:Int,value:String) async throws {throw WindowPlanError.unsupported}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.unsupported}
        func close() {closed=true}
    }

    private func run(_ keys:String,on surface:Surface,limit:Int=8,local:Bool=false,
                     configure:(WindowAgent)->Void={_ in}) async -> WindowAgent {
        let job=WindowAgent(target:.init(id:1,pid:42,name:"Arithmetic"),surface:surface,provider:"Offline",
                            profileID:local ? AgentProfile.onDevice.id:AgentProfile.codex.id,
                            external:false,vision:false,limit:limit)
        configure(job)
        job.run(keys.map{"Tap "+String($0)}.joined(separator:" then ")) { _,_,_ in
            Issue.record("A literal keypad sequence must never ask a planner to retry or attest to an effect")
            throw WindowPlanError.invalid
        }
        await job.waitUntilDone()
        #expect(surface.closed && job.calls==0)
        return job
    }

    @Test func verifiesInputBoundaryAndDistinctResultOnPersistentKeys() async {
        for (keys,values) in [("6+8=",["6","6","8","14"]),("3-9=",["3","3","9","-6"]),
                              ("12*4=",["1","12","12","4","48"]),("8/2=",["8","8","2","4"]),
                              ("9+23=",["9","9","2","23","32"])] {
            let s=Surface(values)
            let job=await run(keys,on:s)
            #expect(job.complete && job.conclusion == .done && job.steps==keys.count)
            #expect(s.presses==keys)
        }
    }

    @Test func latePaintOnlyRepeatsObservations() async {
        let s=Surface(["4","4","9","36"])
        s.keys="0123456789.+−×÷=C"
        s.useStaticText=true
        s.delayed=[1,3,4]
        let job=await run("4×9=",on:s,local:true)
        #expect(job.complete && job.steps==4 && s.presses=="4×9=")
    }

    @Test func noAcknowledgementOrUnrelatedNumberCanProveTheTrace() async {
        for (values,sent) in [(["0"],"6"),(["3"],"6"),(["6","2"],"6+"),
                              (["6","6","68"],"6+8"),(["6","6","6"],"6+8"),
                              (["6","6","8","8"],"6+8="),(["6","6","8","48"],"6+8=")] {
            let s=Surface(values)
            let job=await run("6+8=",on:s)
            #expect(!job.complete && job.status==WindowPlanError.noChange.errorDescription)
            #expect(s.presses==sent && job.steps==sent.count)
        }
    }

    @Test func staleOutputAndChangedOrAmbiguousKeyEndDelivery() async {
        for change in ["output","key","duplicate","group","partial","menu","final"] {
            let s=Surface(["6","6","8","14"])
            s.onRead={ count,sample in
                guard count==(change=="final" ? 4:1) else {return}
                guard let (row,button)=sample.readback.controls.first(where:{$0.value.label=="+"}),
                      let (display,output)=sample.readback.controls.first(where:{$0.value.role=="AXTextField"}) else {
                    Issue.record("Missing fixture controls")
                    return
                }
                switch change {
                case "output","final":
                    sample.readback.controls[display] = .init(id:999,role:output.role,label:output.label,
                                                            value:output.value,group:output.group)
                case "key","duplicate":
                    sample.readback.controls[change=="key" ? row:99] = .init(id:999,role:button.role,
                                                                           label:button.label,group:button.group)
                case "group":sample.readback.controls[row]?.group=999
                case "partial":sample.readback.complete=false
                default:
                    let text=sample.text+"\n[#4001] Menu \"Edit › +\" (press)"
                    sample = .init(image:Data(),text:text,size:sample.size,readback:sample.readback)
                }
            }
            let job=await run("6+8=",on:s)
            #expect(!job.complete && s.presses==(change=="final" ? "6+8=":"6"))
        }
    }

    @Test func preflightRejectsUnprovableResultsDuplicateRowsAndOverBudgetPlans() async {
        // The subtraction leaves the second operand unchanged. The division
        // would need rounding. Neither has an exact, distinct final readback.
        for (keys,limit) in [("6+8=",3),("11+8=",8),("8-4=",8),("1/3=",8)] {
            let s=Surface([])
            let job=await run(keys,on:s,limit:limit)
            #expect(!job.complete && s.presses.isEmpty)
        }
    }

    @Test func unrelatedButtonsAndNumericFieldNeverQualifyAsAKeypad() async {
        let s=Surface(["6","6","8","14"])
        s.keys="6+8="
        let job=await run("6+8=",on:s)
        #expect(!job.complete && job.status==WindowPlanError.noChange.errorDescription && s.presses=="6")
    }

    @Test func pauseBeforeAnyAttemptRetainsCalculationBinding() async {
        for local in [false,true] {
            let s=Surface(["6","6","8","14"])
            let job=await run("6+8=",on:s,local:local) { job in
                s.onRead={ [weak s,weak job] _,_ in
                    s?.onRead=nil
                    job?.setPaused(true)
                    job?.setPaused(false)
                }
            }
            #expect(job.complete && job.steps==4 && s.presses=="6+8=")
        }
    }

    @Test func changedStartingDisplayDuringSpeechHoldPreventsEveryPress() async {
        let s=Surface(["6","6","8","14"])
        let job=await run("6+8=",on:s) { job in
            s.onRead={ [weak s,weak job] _,_ in
                s?.onRead=nil
                job?.setSpeechHold(true)
                // The initial sample has already captured zero.
                s?.displays[0]="9"
                Task { @MainActor in job?.setSpeechHold(false) }
            }
        }
        #expect(!job.complete && job.steps==0 && s.presses.isEmpty)
        #expect(job.status==WindowPlanError.expired.errorDescription)
    }

    @Test func newMenuCollisionOnALaterKeyStopsBeforeTheFirstPress() async {
        let s=Surface(["6","6","8","14"])
        var reads=0
        s.onRead={ _,sample in
            reads+=1
            guard reads>1 else {return}
            let text=sample.text+"\n[#4001] Menu \"Edit › +\" (press)"
            sample = .init(image:Data(),text:text,size:sample.size,readback:sample.readback)
        }
        let job=await run("6+8=",on:s)
        #expect(!job.complete && job.steps==0 && s.presses.isEmpty)
    }

    @Test func pauseCannotReplayAnInterruptedCalculation() async {
        let s=Surface(["6","6","8","14"])
        let job=await run("6+8=",on:s) { job in
            s.onPress={ [weak job] in
                job?.setPaused(true)
                job?.setPaused(false)
            }
        }
        #expect(!job.complete && s.presses=="6")
    }
}
#endif
