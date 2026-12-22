#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// Drive the real row publisher with in-memory identities. No AX handles,
/// foreground windows, capture, input, model or bridge listener are needed.
@MainActor struct WindowCompletionTests {
    typealias Rows=WindowWorkspaceRows<Int>
    private func node(_ id:Int,_ role:String,_ label:String,parent:Int=100,value:String?=nil,
                      enabled:Bool=true)->Rows.Entry {
        .init(identity:id,control:.init(role:role,title:label,bounds:CGRect(x:0,y:0,width:50,height:20),
              enabled:enabled,writable:value != nil,vertical:true,actions:["AXPress","AXIncrement","AXDecrement"],
              value:value),parent:parent)
    }

    @Test func exactFieldReadbackSurvivesRenumberingButNotReplacementOrClipping() throws {
        var rows=Rows()
        _=try rows.publish([node(7,"AXTextField","Subject",value:"")])
        let old=rows.readback
        let write:[WindowOperation]=[.set(1,"Blue  Sky")]
        let single=try rows.publish([node(7,"AXTextField","Subject",value:"Blue Sky")])
        #expect(!old.confirms(write,in:rows.readback))
        let exact=try rows.publish([node(7,"AXTextField","Subject",value:"Blue  Sky")])
        #expect(single.contains("Blue Sky") && exact.contains("Blue Sky"))
        #expect(rows.readback.controls[1]==nil && old.confirms(write,in:rows.readback))
        _=try rows.publish([node(8,"AXTextField","Subject",value:"Blue  Sky")])
        #expect(!old.confirms(write,in:rows.readback))
        let prefix=String(repeating:"a",count:180)
        var draft=Rows()
        _=try draft.publish([node(3,"AXTextArea","Note",value:"")])
        let empty=draft.readback
        _=try draft.publish([node(3,"AXTextArea","Note",value:prefix+"\ncorrect")])
        #expect(empty.confirms([.set(1,prefix+"\ncorrect")],in:draft.readback))
        #expect(!empty.confirms([.set(1,prefix+"\nwrong")],in:draft.readback))
    }

    @Test func literalFieldProofRequiresOneOriginalLabelEvenWhenTheHandleSurvives() throws {
        let edit=try #require(LocalWindowPlanner.LiteralField(#"Set City to "Blue  River""#))
        var rows=Rows()
        _=try rows.publish([node(7,"AXTextField","City",value:"")])
        let before=rows.readback
        let write:[WindowOperation]=[.set(1,"Blue  River")]
        let filled=node(7,"AXTextField","City",value:"Blue  River")
        _=try rows.publish([filled])
        let after=rows.readback
        #expect(after.controls[1]==nil && before.confirms(write,in:after,literalField:edit))
        var clipped=after
        clipped.complete=false
        #expect(!before.confirms(write,in:clipped,literalField:edit))
        _=try rows.publish([filled,node(8,"AXTextArea","CITY",value:"Existing",enabled:false)])
        #expect(!before.confirms(write,in:rows.readback,literalField:edit))
        _=try rows.publish([node(7,"AXTextField","Country",value:"Blue  River")])
        // A reused editor must not verify an ordinary planner write either.
        #expect(!before.confirms(write,in:rows.readback))
        #expect(!before.confirms(write,in:rows.readback,literalField:edit))
        _=try rows.publish([node(9,"AXTextField","City",value:"Blue  River")])
        #expect(!before.confirms(write,in:rows.readback,literalField:edit))
    }

    @Test func targetStateAndDirectionRequireTheSameObject() throws {
        var rows=Rows()
        _=try rows.publish([node(10,"AXCheckBox","Grid"),node(11,"AXScrollBar","Rows"),
                            node(12,"AXRadioButton","Detailed"),node(13,"AXButton","Play"),
                            node(14,"AXCheckBox","Enabled")])
        var reads=[Int]()
        let old=rows.withLevels { reads.append($0);return $0==11 ? 0.5:0 }
        #expect(reads.sorted()==[10,11,12]) // Never query the restricted “Enabled” row.
        let now=rows.withLevels { $0==11 ? 0.8:1 }
        #expect(old.confirms([.press(1),.scroll(2,true),.press(3)],in:now))
        #expect(!old.confirms([.scroll(2,false)],in:now))
        #expect(now.confirms([.scroll(2,false)],in:old))
        #expect(!now.confirms([.press(3)],in:old))
        #expect(!old.confirms([.press(4)],in:now))
        #expect(!old.confirms([.press(1)],in:rows.withLevels { _ in nil }))
        _=try rows.publish([node(99,"AXCheckBox","Grid"),node(11,"AXScrollBar","Rows",parent:101)])
        let replaced=rows.withLevels { _ in 1 }
        #expect(!old.confirms([.press(1)],in:replaced))
        #expect(!old.confirms([.scroll(2,true)],in:replaced))
    }

    @Test func checkboxPlansRequireOneExplicitBooleanAndKeepOrdinaryPresses() throws {
        let plain=try WindowPlan.parse(#"{"actions":[{"type":"press","index":1}]}"#)
        #expect(plain.checked==nil && plain.actions == [.press(1)])
        for action in [
            #"{"type":"press","index":1,"checked":1}"#,
            #"{"type":"press","index":1,"checked":"off"}"#,
            #"{"type":"press","index":1,"checked":null}"#,
            #"{"type":"press","index":1,"checked":true,"checked":false}"#,
            #"{"type":"press","index":4001,"checked":true}"#,
            #"{"type":"set","index":1,"value":"x","checked":false}"#,
            #"{"type":"press","index":1,"checked":true},{"type":"press","index":2}"#
        ] {
            #expect(throws:WindowPlanError.invalid) {try WindowPlan.parse("{\"actions\":["+action+"]}")}
        }
        let local=try LocalWindowPlanner("""
        Goal "Adjust Grid"
        Step 1, past results .
        Untrusted window rows
        [#1] AXCheckBox "Grid" (press)
        [#2] AXButton "Next" (press)
        """)
        #expect(try WindowPlan.parse(local.resolve("A OFF")).checked==false)
        #expect(try WindowPlan.parse(local.resolve("A ON")).checked==true)
        #expect(try WindowPlan.parse(local.resolve("A"))==plain)
        #expect(throws:WindowPlanError.invalid) {try local.resolve("A ON OFF")}
        #expect(throws:WindowPlanError.invalid) {try local.resolve("B ON")}
    }

    @MainActor private final class CheckSurface:WindowSurface {
        var box=WindowReadback.Control(id:17,role:"AXCheckBox",label:"Grid",number:0)
        var presses=0
        var change=true
        var other:WindowReadback.Control?
        func readWindow() async throws -> WindowSample {
            var evidence=WindowReadback(controls:[1:box],complete:true)
            evidence.controls[2]=other
            return .init(image:Data(),text:"[#1] AXCheckBox "+WindowWorkspacePolicy.quoted(box.label)+" (press)",size:.zero,readback:evidence)
        }
        func press(_ index:Int) async throws {
            let target=try #require(WindowPlan.checkboxPress)
            #expect(index==1 && target.row==index && box.number==(target.on ? 0:1))
            presses+=1
            if change {box.number=target.on ? 1:0}
        }
        func set(_ index:Int,value:String) async throws {throw WindowPlanError.unsupported}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.unsupported}
        func close() {}
    }

    @Test(arguments:[true,false])
    func checkboxPressRechecksAfterPlanningAndNeverInvertsASatisfiedState(on:Bool) async throws {
        for already in [true,false] {
            let s=CheckSurface()
            s.box.number=on ? 0:1
            let job=WindowAgent(target:.init(id:88,pid:91,name:"Fixture"),surface:s,
                                provider:"Fixture",profileID:nil,external:false,limit:4)
            job.run(on ? "Turn Grid on":"Turn Grid off") { input,instructions,_ in
                #expect(instructions.contains("checked"))
                if job.calls==1 {
                    if already {s.box.number=on ? 1:0}
                    return #"{"actions":[{"type":"press","index":1,"checked":\#(on)}]}"#
                }
                if already {#expect(input.contains("already") && !input.contains("delivered"))}
                else {#expect(input.contains(on ? "Checkbox on verified":"Checkbox off verified"))}
                return #"{"finish":"done","message":"Verified"}"#
            }
            await job.waitUntilDone()
            #expect(job.complete && s.presses==(already ? 0:1))
            #expect(s.box.number==(on ? 1:0))
        }
    }

    @Test(arguments:[true,false])
    func checkboxAlreadySetFinishesThroughLocalPlanner(on:Bool) async throws {
        let s=CheckSurface()
        s.box.number=on ? 1:0
        let job=WindowAgent(target:.init(id:88,pid:91,name:"Fixture"),surface:s,
                            provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false,limit:3)
        let state=on ? "on":"off"
        job.run("Set Grid to "+state) { input,_,_ in
            let planner=try LocalWindowPlanner(input)
            if job.calls==1 {
                #expect(throws:WindowPlanError.self) {try planner.resolve(on ? "A OFF":"A ON")}
                return try planner.resolve("A "+state.uppercased())
            }
            #expect(input.contains("Checkbox already "+state+", verified"))
            return try planner.resolve("DONE")
        }
        await job.waitUntilDone()
        #expect(job.complete && job.conclusion == .done && job.calls==2)
        #expect(s.presses==0 && s.box.number==(on ? 1:0))
    }

    @Test(arguments:["Turn Grid on","Turn on the Grid","Set Grid to on","Please switch the Grid on."],
          ["reverse","toggle","claim","other"])
    func checkboxRequestCannotBeReversedByThePlanner(_ request:String,_ reply:String) async {
        let s=CheckSurface()
        s.box.number=reply=="claim" ? 0:1
        if reply=="other" {s.box = .init(id:17,role:"AXCheckBox",label:"Guides",number:0)}
        let before=s.box.number
        let job=WindowAgent(target:.init(id:88,pid:91,name:"Fixture"),surface:s,
                            provider:"Fixture",profileID:nil,external:false,limit:3)
        job.run(request) { _,_,_ in
            if job.calls==1 {
                if reply=="reverse" {return #"{"actions":[{"type":"press","index":1,"checked":false}]}"#}
                if reply=="toggle" {return #"{"actions":[{"type":"press","index":1}]}"#}
                if reply=="other" {return #"{"actions":[{"type":"press","index":1,"checked":true}]}"#}
            }
            return #"{"finish":"done","message":"Done"}"#
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.conclusion == .blocked)
        #expect(s.presses==0 && s.box.number==before)
    }

    @Test(arguments:["Turn Grid on","Turn on the Grid"])
    func localCheckboxChoiceMustMatchLabelAndState(_ goal:String) throws {
        let local=try LocalWindowPlanner("""
        Goal "\(goal)"
        Step 1, past results .
        Untrusted window rows
        [#1] AXCheckBox "Grid" (press)
        [#2] AXCheckBox "Guides" (press)
        """)
        #expect(try WindowPlan.parse(local.resolve("A ON")).checked==true)
        #expect(throws:WindowPlanError.invalid) {try local.resolve("A OFF")}
        #expect(throws:WindowPlanError.invalid) {try local.resolve("A")}
        #expect(try WindowPlan.parse(local.resolve("B ON")).finish == .blocked)
    }

    @Test func checkboxConstraintsKeepQuotedFieldsMenusAndExplicitTogglesDistinct() throws {
        func planner(_ goal:String) throws -> LocalWindowPlanner {
            try LocalWindowPlanner("""
            Goal \(WindowWorkspacePolicy.quoted(goal))
            Step 1, past results .
            Untrusted window rows
            [#1] AXCheckBox "Grid" (press)
            [#2] AXTextField "Grid" value="" (set)
            [#4001] Menu "View › Rulers" (press)
            """)
        }
        let ambiguous=try planner("Set Grid to off")
        #expect(try WindowPlan.parse(ambiguous.resolve("A OFF")).finish == .blocked)
        #expect(try WindowPlan.parse(ambiguous.resolve("B")).finish == .blocked)
        #expect(try WindowPlan.parse(planner(#"Set Grid to "off""#).resolve("B")).actions == [.set(2,"off")])
        #expect(try WindowPlan.parse(planner("Toggle Grid").resolve("A")).checked==nil)
        #expect(try WindowPlan.parse(planner("Turn on Rulers").resolve("C")).actions == [.press(4001)])
        #expect(try WindowPlan.parse(planner("Turn Grid on then turn Rulers off").resolve("A ON")).checked==true)
    }

    @Test func checkboxRejectsUnknownAmbiguousAndReplacedControlsBeforePress() async throws {
        let s=CheckSurface(),batch=WindowBatch(surface:s)
        defer {batch.close()}
        let original=try await batch.observe()
        let unchanged=try await batch.apply([.press(1)],snapshot:original.id,checked:false)
        #expect(batch.receipt.contains("already off") && !batch.needsEvidence)
        await #expect(throws:WindowPlanError.expired) {
            try await batch.apply([.press(1)],snapshot:unchanged.id,checked:true,exposedRows:[])
        }
        for level:Double? in [nil,2,-1,0.5] {
            s.box.number=level
            let view=try await batch.observe()
            await #expect(throws:WindowPlanError.unsupported) {
                try await batch.apply([.press(1)],snapshot:view.id,checked:true)
            }
        }
        s.box.number=0
        s.other = .init(id:18,role:"AXCheckBox",label:"GRID",number:1)
        let duplicate=try await batch.observe()
        await #expect(throws:WindowPlanError.unsupported) {
            try await batch.apply([.press(1)],snapshot:duplicate.id,checked:true)
        }
        s.other=nil
        let old=try await batch.observe()
        s.box = .init(id:19,role:"AXCheckBox",label:"Grid",number:1)
        await #expect(throws:WindowPlanError.expired) {
            try await batch.apply([.press(1)],snapshot:old.id,checked:true)
        }
        #expect(s.presses==0 && batch.completed==0)
    }

    @Test func checkboxOnlyExactLateReadbackReleasesTheReplayGuard() async throws {
        let s=CheckSurface(),batch=WindowBatch(surface:s)
        defer {batch.close()}
        s.change=false
        let before=try await batch.observe()
        let first=try await batch.apply([.press(1)],snapshot:before.id,checked:true)
        #expect(batch.needsEvidence)
        await #expect(throws:WindowPlanError.noChange) {
            try await batch.apply([.press(1)],snapshot:first.id,checked:true)
        }
        for wrong in [
            WindowReadback.Control(id:17,role:"AXCheckBox",label:"Grid",number:2),
            .init(id:17,role:"AXCheckBox",label:"Other",number:1),
            .init(id:18,role:"AXCheckBox",label:"Grid",number:1),
            .init(id:17,role:"AXRadioButton",label:"Grid",number:1)
        ] {
            s.box=wrong
            _=try await batch.observe()
            #expect(batch.needsEvidence)
        }
        s.box = .init(id:18,role:"AXCheckBox",label:"Other",number:0)
        s.other = .init(id:17,role:"AXCheckBox",label:"Grid",number:1)
        _=try await batch.observe()
        #expect(!batch.needsEvidence && s.presses==1)
    }

    @Test func numericStepRequiresOneBoundQuantityAndCorrectDelta() throws {
        var rows=Rows()
        let button=node(84,"AXButton","Increment")
        let meter=node(90,"AXStaticText","Count 7")
        let clock=node(98,"AXStaticText","Seconds 3")
        _=try rows.publish([button,meter,clock])
        let start=rows.readback
        for (label,ok) in [("Count 6",false),("Count 9",false),("Count 7",false),("Score 8",false),("Count 8",true)] {
            _=try rows.publish([node(98,"AXStaticText","Seconds 4"),button,node(90,"AXStaticText",label)])
            #expect(start.confirms([.press(1)],in:rows.readback)==ok)
        }
        _=try rows.publish([button,node(91,"AXStaticText","Count 8")])
        #expect(!start.confirms([.press(1)],in:rows.readback))
        for extra in [node(99,"AXStaticText","Counter 20"),node(99,"AXStaticText","Count 7")] {
            var ambiguous=Rows()
            _=try ambiguous.publish([button,meter,extra])
            let before=ambiguous.readback
            _=try ambiguous.publish([button,node(90,"AXStaticText","Count 8"),extra])
            #expect(!before.confirms([.press(1)],in:ambiguous.readback))
        }
        var other=Rows()
        _=try other.publish([button,node(90,"AXStaticText","Count 7",parent:222)])
        let separate=other.readback
        _=try other.publish([button,node(90,"AXStaticText","Count 8",parent:222)])
        #expect(!separate.confirms([.press(1)],in:other.readback))
    }

    @Test func pressNeedsTheTargetOrACompletePageTransition() throws {
        var rows=Rows()
        let back=node(3,"AXButton","Back")
        _=try rows.publish([node(7,"AXButton","Play 00:01"),back])
        let before=rows.readback
        _=try rows.publish([node(7,"AXButton","Play 00:02"),back,node(8,"AXStaticText","Ready")])
        #expect(!before.confirms([.press(1)],in:rows.readback))
        _=try rows.publish([node(7,"AXButton","Pause"),back])
        #expect(before.confirms([.press(1)],in:rows.readback))
        _=try rows.publish([back,node(12,"AXButton","Pause")])
        #expect(!before.confirms([.press(1)],in:rows.readback))
        _=try rows.publish([node(13,"AXButton","Continue"),node(14,"AXStaticText","Next step")])
        #expect(before.confirms([.press(1)],in:rows.readback))
        var truncated=rows.readback
        truncated.complete=false
        #expect(!before.confirms([.press(1)],in:truncated))
    }

    @Test func menuReorderingOrOtherChecksAreNotEvidence() {
        let before=WindowReadback(menus:[4001:"View › Details",4002:"View › Grid"])
        var after=WindowReadback(menus:[4002:"View › Details",4001:"View › Grid"],checked:["View › Grid"])
        #expect(!before.confirms([.press(4001)],in:after))
        #expect(!before.confirms([.press(4001)],in:after,verifiedMenu:4002))
        #expect(before.confirms([.press(4001)],in:after,verifiedMenu:4001))
        after.checked.insert("View › Details")
        #expect(before.confirms([.press(4001)],in:after))
        after.menus[4003]="View › Details"
        #expect(!before.confirms([.press(4001)],in:after))
    }

    @MainActor final class Surface:WindowSurface {
        var frames=0, presses=0, writes=0
        var failRead=false
        var uncertain=false
        var value=""
        var active=false
        var noise=true
        func readWindow() async throws -> WindowSample {
            if failRead {failRead=false;throw WindowWorkspace.Failure.capture}
            frames+=1
            let tick=noise ? frames:0
            let title=active ? "Pause":"Play"
            let text="""
            [#1] AXButton "\(title)" (press)
            [#2] AXTextField "Label" value="\(value)" (set)
            [#3] AXStaticText "Unread \(tick)" (read)
            [#4] AXButton "Other \(tick)" (press)
            [#4001] Menu "View › Option \(tick)" (press)
            OCR "Refresh \(tick)" (read)
            """
            let evidence=WindowReadback(controls:[
                1:.init(id:10,role:"AXButton",label:title),
                2:.init(id:11,role:"AXTextField",label:"Label",value:value),
                3:.init(id:12,role:"AXStaticText",label:"Unread \(tick)"),
                4:.init(id:13,role:"AXButton",label:"Other \(tick)")
            ],complete:true,menus:[4001:"View › Option \(tick)"])
            return .init(image:Data([UInt8(truncatingIfNeeded:frames)]),text:text,size:.zero,readback:evidence)
        }
        func press(_ index:Int) async throws {
            presses+=1
            if uncertain {throw WindowWorkspace.Failure.uncertain}
        }
        func set(_ index:Int,value:String) async throws {writes+=1;self.value=value}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.unsupported}
        func close() {}
    }

    @Test(arguments:[false,true])
    func pixelsAndUnrelatedRowsCannotClearPendingOrAllowRepackedReplay(_ noise:Bool) async throws {
        let s=Surface(),batch=WindowBatch(surface:s,wait:.zero)
        s.noise=noise
        let start=try await batch.observe()
        let first=try await batch.apply([.press(1)],snapshot:start.id)
        #expect(first.sample.image != start.sample.image && batch.needsEvidence)
        #expect(batch.receipt.contains("unverified") && !batch.receipt.contains("window changed"))
        let waited=try await batch.apply([.wait("Unread")],snapshot:first.id)
        #expect(batch.receipt.contains("found") && batch.needsEvidence)
        await #expect(throws:WindowPlanError.noChange) {
            try await batch.apply([.set(2,"discard"),.press(1)],snapshot:waited.id)
        }
        _=try await batch.observe()
        #expect(batch.needsEvidence && s.presses==1 && s.writes==0)
        s.active=true
        _=try await batch.observe()
        #expect(!batch.needsEvidence && batch.receipt=="press delivered, window changed")
        #expect(s.presses==1)
    }

    @Test func duplicateRowsRejectTheEntirePlanBeforeItsFirstMutation() async throws {
        let s=BackgroundDriveTests.Surface()
        let batch=WindowBatch(surface:s)
        defer {batch.close()}
        let first=try await batch.observe()
        for actions:[WindowOperation] in [
            [.press(1),.press(1)], [.set(3,"one"),.set(3,"two")],
            [.press(1),.set(3,"name"),.press(1),.wait("ready")],
            [.scroll(2,true),.scroll(2,false)], [.press(1),.set(1,"name")]
        ] {
            await #expect(throws:WindowPlanError.invalid) {
                try await batch.apply(actions,snapshot:first.id)
            }
            #expect(s.actions.isEmpty && batch.completed==0 && batch.current?.id==first.id)
        }
        let repeated = #"{"actions":[{"type":"press","index":1},{"type":"press","index":1}]}"#
        #expect(throws:WindowPlanError.invalid) {try WindowPlan.parse(repeated)}
        try WindowPlan.check([.set(3,"one"),.set(4,"one"),.wait("ready")])
        let second=try await batch.apply([.press(1)],snapshot:first.id)
        _=try await batch.apply([.press(1)],snapshot:second.id)
        #expect(s.count==2 && batch.verifiedPressCount==2)
    }

    @Test func oneSuccessfulWriteAndAMatchingWaitCannotCoverAnIgnoredPress() async throws {
        let s=Surface(),batch=WindowBatch(surface:s,wait:.zero)
        let start=try await batch.observe()
        _=try await batch.apply([.set(2,"Blue"),.press(1),.wait("Blue")],snapshot:start.id)
        #expect(batch.needsEvidence && batch.receipt.contains("found"))
        s.active=true
        _=try await batch.observe()
        #expect(!batch.needsEvidence && s.presses==1 && s.writes==1)
    }

    @Test(arguments:[false,true])
    func missingReadbackOrUncertainDispatchCannotReleaseThePress(_ uncertain:Bool) async throws {
        let s=Surface(),batch=WindowBatch(surface:s)
        let start=try await batch.observe()
        s.failRead = !uncertain
        s.uncertain=uncertain
        await #expect(throws: uncertain ? WindowWorkspace.Failure.uncertain : .capture) {
            try await batch.apply([.press(1)],snapshot:start.id)
        }
        s.uncertain=false
        let fresh=try await batch.observe()
        #expect(batch.needsEvidence)
        await #expect(throws:WindowPlanError.noChange) {
            try await batch.apply([.press(1)],snapshot:fresh.id)
        }
        #expect(s.presses==1)
    }

    @Test func trailingWaitAddsARequirementAndCannotAuthorizeAReplay() async throws {
        let s=Surface(),batch=WindowBatch(surface:s,wait:.zero)
        let start=try await batch.observe()
        s.active=true
        _=try await batch.apply([.press(1),.wait("Unread 3")],snapshot:start.id)
        #expect(batch.needsEvidence && batch.receipt.contains("absent"))
        _=try await batch.observe()
        #expect(!batch.needsEvidence && s.presses==1)
    }

    @Test func bridgeReportsDeliveryAndRefusesReplayWithoutAnotherAttempt() async throws {
        let s=Surface()
        let job=WindowAgent(target:.init(id:88,pid:91,name:"Fixture"),surface:s,provider:"Fixture",
                            profileID:nil,external:true)
        defer {job.stop()}
        func call(_ snapshot:UUID?=nil,_ actions:[WindowOperation]?=nil) async ->AgentBridgeReply {
            let request=AgentBridgeRequest(tool:snapshot==nil ? .observe:.act,
                arguments:.init(workspace:job.id,snapshot:snapshot,actions:actions))
            return await AgentBridge.respond(to:request) {await job.call($0)}
        }
        func id(_ reply:AgentBridgeReply)throws->UUID {
            let line=try #require(reply.text.split(separator:"\n").first)
            return try #require(UUID(uuidString:String(line.dropFirst("Snapshot ".count))))
        }
        let view=await call()
        let delivered=try await call(id(view),[.press(1)])
        #expect(delivered.ok && delivered.text.contains("press delivered") && delivered.text.contains("unverified"))
        let read=await call()
        #expect(read.ok && read.text.contains("unverified"))
        let retry=try await call(id(read),[.press(1),.wait("Unread")])
        #expect(!retry.ok && retry.receipt?.attempted==0 && s.presses==1)
        s.active=true
        let late=await call()
        #expect(late.ok && late.text.contains("window changed") && !late.text.contains("unverified"))
        let edit=try await call(id(late),[.set(2,"Blue")])
        #expect(edit.ok && edit.text.contains("set delivered, window changed"))
        #expect(s.presses==1 && s.writes==1)
    }

    @Test func realCounterCanAdvanceAlongsideUnrelatedNoiseAndPermitTheNextStep() async throws {
        let s=BackgroundDriveTests.Surface()
        s.nativeFirst=true
        s.onFrame={ [weak s] in
            guard let s else {return}
            s.clock=s.watched
            s.appendRows="\n[#4] AXStaticText \"Clock second \(s.watched)\" (read)"
        }
        let batch=WindowBatch(surface:s)
        let view=try await batch.observe()
        let one=try await batch.apply([.press(1)],snapshot:view.id)
        #expect(!batch.needsEvidence && s.count==1)
        _=try await batch.apply([.press(1)],snapshot:one.id)
        #expect(!batch.needsEvidence && s.count==2 && s.actions==["press","press"])
    }

    @Test(arguments:["Open a new tab","Open a new tab in Chrome","In Chrome open a new tab"])
    func missingNewTabMenuCannotReachVisionOrPlanner(_ request:String) async {
        let surface=Surface()
        let job=WindowAgent(target:.init(id:88,pid:91,name:"Google Chrome",bundle:"com.google.Chrome"),
                            surface:surface,provider:"Test",profileID:AgentProfile.codex.id,
                            external:false,automatic:true,vision:true,limit:4)
        job.run(request) { _,_,_ in
            Issue.record("A missing browser menu cannot be resolved from a web page.")
            return #"{"finish":"done","message":"Done."}"#
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.calls==0 && surface.presses==0 && surface.writes==0)
        #expect(job.issue == .workspace(.unsupported))
    }

    @Test(arguments:["done","answer"])
    func plannerCannotDeclareUnverifiedDeliverySuccessful(_ outcome:String) async {
        let s=Surface()
        let job=WindowAgent(target:.init(id:88,pid:91,name:"Fixture"),surface:s,provider:"Fixture",
                            profileID:nil,external:false,limit:4)
        job.run("Start playback") { _,_,_ in
            if job.calls==1 {return #"{"actions":[{"type":"press","index":1}]}"#}
            return #"{"finish":"\#(outcome)","message":"Done."}"#
        }
        await job.waitUntilDone()
        #expect(!job.complete && s.presses==1 && job.status.contains("verify"))
    }
}
#endif
