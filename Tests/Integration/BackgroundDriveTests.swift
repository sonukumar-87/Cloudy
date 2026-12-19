#if SWIFT_PACKAGE
import ApplicationServices
import Foundation
import Testing
@testable import DesktopAssistant
@testable import AssistantCore

// These jobs share the main run loop and use short real-time deadlines. Keep
// parallel windows within each scenario, without racing 60 unrelated jobs.
@Suite(.serialized)
@MainActor struct BackgroundDriveTests {
    @Test func metalBoardYUsesBoardViewIncludingTheTitleInset() {
        let view=CGRect(x:16,y:759,width:971,height:681)
        // Game 2, white queen on e2. The UI depicts its base at roughly (534,1245).
        let raw=CGPoint(x:534,y:955)
        let corrected=WindowWorkspaceAX.projectedCenter(raw,in:view)
        #expect(corrected == CGPoint(x:534,y:1244))
        #expect(WindowWorkspaceAX.projectedCenter(corrected,in:view)==raw)
        let offset=view.offsetBy(dx:-1890,dy:-800)
        #expect(WindowWorkspaceAX.projectedCenter(CGPoint(x:-1356,y:155),in:offset) == CGPoint(x:-1356,y:444))
    }
    @Test func offCenterTipCandidatesFollowTheProjectedBoardPitch() {
        let p=CGPoint(x:-1154,y:416),neighbor=CGPoint(x:-1154,y:366)
        let grid=[p,neighbor,CGPoint(x:-1205,y:416)]
        let tips=WindowWorkspaceAX.tipCandidates(p,neighbor:neighbor,grid:grid)
        #expect(tips.first==CGPoint(x:-1154,y:431))
        #expect(tips.contains(CGPoint(x:-1139,y:401)))
        #expect(!tips.contains(p))
        #expect(WindowWorkspaceAX.tipCandidates(p,neighbor:nil,grid:[p]).isEmpty)
    }

    final class Surface:WindowSurface {
        var actions=[String]()
        var watched=0
        var pictures=0
        var count=0
        var incrementRow=1
        var incrementHash:Int?
        var value=""
        var ignore=false
        var nativeFirst=false
        var firstReadComplete=true
        var usesCompactPictures=false
        var addOCR=false
        var prependRows=""
        var appendRows=""
        var closed=false
        var onPress:(()->Void)?
        var onFrame:(()->Void)?
        var clock:Int?
        var evidenceRequests=0
        var evidenceRead:((WindowSample) throws -> WindowSample)?
        func readPressEvidence() async throws -> WindowSample? {
            evidenceRequests+=1
            guard let evidenceRead else {return nil}
            return try evidenceRead(frame(native:true))
        }
        func readWindow() async throws -> WindowSample {
            try frame(native:nativeFirst && watched==0)
        }
        private func frame(native:Bool) throws -> WindowSample {
            try Task.checkCancellation()
            watched+=1
            if !native {pictures+=1}
            onFrame?()
            var evidence=WindowReadback(controls:[
                incrementRow:.init(id:incrementRow,role:"AXButton",label:"Increment",group:1,buttonHash:incrementHash),
                2:.init(id:2,role:"AXStaticText",label:"Score \(count)",group:1),
                3:.init(id:3,role:"AXTextField",label:"Name",value:value,group:1)
            ],complete:firstReadComplete || watched>1)
            if let clock {
                evidence.controls[4] = .init(id:4,role:"AXStaticText",label:"Clock second \(clock)",group:1)
            }
            return .init(image:native ? Data() : Data([0xff,0xd8,UInt8(count%256),0xff,0xd9]),
                         text:prependRows+"[#\(incrementRow)] AXButton \"Increment\" (press)\n[#2] AXStaticText \"Score \(count)\" (read)\n[#3] AXTextField \"Name\" value=\"\(value)\" (set)"+appendRows+(addOCR && !native && watched>1 ? "\nOCR \"Newly read\" (read)":""),
                         size:.init(width:400,height:200),readback:evidence)
        }
        func press(_ index:Int) async throws {
            guard index==incrementRow else {throw WindowPlanError.unsupported}
            actions.append("press")
            if !ignore {count+=1}
            onPress?()
        }
        func set(_ index:Int,value:String) async throws {
            guard index==3 else {throw WindowPlanError.unsupported}
            actions.append("set")
            self.value=value
        }
        func scroll(_ index:Int,down:Bool) async throws {actions.append("scroll")}
        func close(){closed=true}
    }
    let target=WindowWorkspace.Choice(id:458,pid:451,name:"Scratch")

    private final class Form:WindowSurface {
        typealias Rows=WindowWorkspaceRows<Int>
        var rows=Rows()
        var reads=0
        var writes=[String]()
        var includeOCR=false
        var change:(Int,inout [Rows.Entry])->Void = {_,_ in}
        func readWindow() async throws -> WindowSample {
            reads+=1
            var entries=[Rows.Entry(identity:7,control:.init(role:"AXTextField",title:"City",
                bounds:CGRect(x:10,y:10,width:90,height:20),writable:true,value:writes.last ?? ""))]
            change(reads,&entries)
            let text=try rows.publish(entries)
            return .init(image:Data([1]),text:text+(includeOCR ? "\nOCR \"Form\" (read)":""),
                         size:CGSize(width:300,height:200),readback:rows.readback)
        }
        func set(_ index:Int,value:String) async throws {
            guard index==1 else {throw WindowPlanError.expired}
            writes.append(value)
        }
        func press(_ index:Int) async throws {throw WindowPlanError.unsupported}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.unsupported}
        func close() {}
    }

    @Test(arguments:[1,2,3],[false,true])
    func quotedEditChecksEveryFieldBeforeAndAfterDelivery(_ collisionOn:Int,_ smart:Bool) async {
        let form=Form()
        form.change={ read,entries in
            if read>=collisionOn {
                entries.append(.init(identity:8,control:.init(role:"AXTextArea",title:"CITY",
                    bounds:CGRect(x:10,y:50,width:90,height:20),writable:true,value:"Existing")))
            }
        }
        let agent=WindowAgent(target:target,surface:form,provider:"Fixture",profileID:smart ? nil:AgentProfile.onDevice.id,
                              external:false,smartBinding:smart)
        agent.run(#"Type "Blue River" into City"#) { _,_,_ in
            Issue.record("A second field must not leave the choice to the planner")
            throw WindowPlanError.invalid
        }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.calls==0)
        #expect(form.writes == (collisionOn==3 ? ["Blue River"]:[]))
        if collisionOn==1 { #expect(agent.conclusion == .ask) }
        if collisionOn==2 { #expect(agent.status==WindowPlanError.expired.errorDescription) }
        if collisionOn==3 { #expect(agent.status==WindowPlanError.noChange.errorDescription) }
    }

    @Test(arguments:[false,true])
    func quotedEditCannotFinishOnAReusedEditorOrRepeatTheWrite(_ usePlanner:Bool) async {
        let form=Form()
        form.includeOCR=usePlanner
        form.change={ read,entries in
            if read>=3 {entries[0].control.title="Country"}
        }
        let agent=WindowAgent(target:target,surface:form,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
        agent.run(#"Set City to "Blue River""#) { input,_,_ in
            try LocalWindowPlanner(input).resolve("A")
        }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.status==WindowPlanError.noChange.errorDescription)
        #expect(agent.calls == (usePlanner ? 1:0) && form.writes==["Blue River"])
    }

    @Test func quotedEditAcceptsLateUniqueProofWithoutReplanning() async {
        let form=Form()
        form.change={ read,entries in
            if read==3 {entries[0].control.value=""}
        }
        let agent=WindowAgent(target:target,surface:form,provider:"Fixture",profileID:AgentProfile.community.id,external:false)
        agent.run(#"Set City to "Blue  River""#) { _,_,_ in throw WindowPlanError.invalid }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==0 && form.reads==4)
        #expect(form.writes==["Blue  River"])
    }

    @Test(arguments:[false,true])
    func compoundQuotedWriteStillUsesTheFullPlan(_ smart:Bool) async {
        let surface=Surface()
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:smart ? nil:AgentProfile.onDevice.id,
                              external:false,smartBinding:smart)
        agent.run(#"Type "Blue" into Name then press Increment"#) { _,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"set","index":3,"value":"Blue"},{"type":"press","index":1}]}"#
            }
            return #"{"finish":"done","message":"Both changes verified."}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && surface.watched==2)
        #expect(surface.actions==["set","press"] && surface.value=="Blue" && surface.count==1)
    }

    @Test func slowerPacingCannotSplitARepeatedMutationIntoAValidPress() async {
        let surface=Surface()
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false)
        agent.setPace(.slower)
        agent.run("Increase the score") { _,_,_ in
            #"{"actions":[{"type":"press","index":1},{"type":"press","index":1}]}"#
        }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.calls==2 && surface.actions.isEmpty && surface.count==0)
    }

    // First readback, compact recheck, and the last scheduled late read.
    @Test(arguments:[2,3,5])
    func directPressUsesOnlyFreshAXUntilConfirmed(_ changedOn:Int) async {
        let s=Surface()
        s.nativeFirst=true
        s.usesCompactPictures=true
        s.ignore=true
        s.onFrame={ [weak s] in if s?.watched==changedOn {s?.count=1} }
        s.evidenceRead={ frame in
            #expect(frame.image.isEmpty)
            return frame
        }
        let agent=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
        agent.run("Press Increment") { input,_,image in
            #expect(image.isEmpty)
            return try #require(try LocalWindowPlanner(input).directButtonPlan())
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==0 && s.actions==["press"])
        #expect(s.watched==changedOn && s.evidenceRequests==changedOn-1)
        #expect(s.pictures==0)
    }

    @Test(arguments:["Press Increment","Please press Increment","Cloudy, please click Increment.","Could you tap Increment please"])
    func qwenBindsOneNamedButtonAndVerifiesWithoutPictures(_ goal:String) async {
        for profile in [AgentProfile.onDevice.id,AgentProfile.community.id] {
            let s=Surface()
            s.nativeFirst=true
            s.usesCompactPictures=true
            s.evidenceRead={ $0 }
            let job=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:profile,external:false)
            job.run(goal) { _,_,_ in
                Issue.record("A bound button should bypass the planner")
                throw WindowPlanError.invalid
            }
            await job.waitUntilDone()
            #expect(job.complete && job.calls==0 && job.steps==1)
            #expect(s.actions==["press"] && s.count==1)
            #expect(s.watched==2 && s.evidenceRequests==1 && s.pictures==0)
        }
    }

    @Test(arguments:["Press Increment","Please press Increment"])
    func qwenAmbiguousButtonRequiresAFreshViewAndRejectsAGuess(_ goal:String) async {
        let s=Surface()
        s.nativeFirst=true
        s.usesCompactPictures=true
        // Only the refreshed view shows the collision. The first rendered
        // row alone looks actionable, but its typed AX scan is incomplete.
        s.firstReadComplete=false
        s.onFrame={ [weak s] in
            if s?.watched==2 {s?.appendRows="\n[#4001] Menu \"Edit › Increment\" (press)"}
        }
        let job=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
        job.run(goal) { input,_,image in
            #expect(!image.isEmpty && s.watched==2 && s.actions.isEmpty)
            let view=try LocalWindowPlanner(input)
            #expect(try view.directButtonPlan()==nil)
            return try view.resolve("A")
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.conclusion == .blocked && job.calls==1)
        #expect(s.pictures==1 && s.actions.isEmpty && s.evidenceRequests==0)
    }

    @Test func qwenUnconfirmedPolitePressNeverReplansOrRepeats() async {
        let s=Surface()
        s.nativeFirst=true
        s.usesCompactPictures=true
        s.evidenceRead={ $0 }
        s.ignore=true
        let job=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.community.id,external:false)
        job.run("Please press Increment") { _,_,_ in throw WindowPlanError.invalid }
        await job.waitUntilDone()
        #expect(!job.complete && job.status==WindowPlanError.noChange.errorDescription && job.calls==0)
        #expect(s.actions==["press"] && s.count==0 && s.pictures==0 && s.evidenceRequests>0)
    }

    @Test(arguments:[false,true])
    func sparseOrClippedProofCannotConfirmAnIgnoredPress(_ clipped:Bool) async {
        let s=Surface()
        s.ignore=true
        s.addOCR=true
        s.evidenceRead={ frame in
            // This would be enough to confirm a press if we used the
            // partial result instead of the fresh, ordinary observation.
            var partial=WindowReadback(controls:[
                4:.init(id:1,role:"AXButton",label:"Increment",enabled:false,group:1)
            ],complete:!clipped)
            var text = #"[#4] AXButton "Increment" (disabled)"#
            if clipped {
                partial.controls[2]=frame.readback.controls[2]
                text+="\n[#2] AXStaticText \"Score 0\" (read)"
            }
            return .init(image:Data(),text:text,size:frame.size,readback:partial)
        }
        let agent=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
        agent.run("Press Increment") { input,_,_ in try #require(try LocalWindowPlanner(input).directButtonPlan()) }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.status==WindowPlanError.noChange.errorDescription)
        #expect(s.actions==["press"] && s.evidenceRequests==1 && s.watched==5)
    }

    @Test func modelSelectedButtonStillGetsAFullVisualReadback() async {
        let s=Surface()
        s.usesCompactPictures=true
        let agent=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
        agent.run("Please press Increment") { input,_,image in
            #expect(!image.isEmpty)
            if agent.calls==1 {return self.increase}
            #expect(input.contains("Score 1"))
            return self.finish
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && s.actions==["press"])
        #expect(s.evidenceRequests==0 && s.watched==2)
    }

    @Test func verificationOnlyRowsCannotAuthorizeAnAction() async throws {
        let s=Surface(),batch=WindowBatch(surface:s)
        defer {batch.close()}
        s.evidenceRead={ $0 }
        let first=try await batch.observe()
        let verified=try await batch.apply([.press(1)],snapshot:first.id,directPress:true)
        #expect(!batch.needsEvidence && batch.verifiedPressCount==1 && batch.current==nil)
        await #expect(throws:WindowPlanError.expired) {
            try await batch.apply([.press(1)],snapshot:verified.id)
        }
        let next=try await batch.observe()
        #expect(!next.sample.image.isEmpty && s.evidenceRequests==1 && s.actions==["press"])
    }

    @Test func failureDuringPressVerificationCannotFallBackOrReplay() async {
        for failure in [WindowWorkspace.Failure.blocked,.foreground,.stale] {
            let s=Surface()
            s.evidenceRead={ _ in throw failure }
            let agent=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
            agent.run("Press Increment") { input,_,_ in try #require(try LocalWindowPlanner(input).directButtonPlan()) }
            await agent.waitUntilDone()
            #expect(!agent.complete && agent.status==failure.errorDescription)
            #expect(s.actions==["press"] && s.evidenceRequests==1 && s.watched==2)
        }
    }

    @Test func redirectDuringVerificationNeedsANewVisualObservation() async {
        let s=Surface()
        let agent=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:AgentProfile.onDevice.id,external:false)
        s.evidenceRead={ [weak agent] frame in
            #expect(agent?.redirect("Read the score")==true)
            return frame
        }
        agent.run("Press Increment") { input,_,image in
            if let direct=try LocalWindowPlanner(input).directButtonPlan() {return direct}
            #expect(input.contains("Read the score") && input.contains("Score 1") && !image.isEmpty)
            return #"{"finish":"answer","message":"One"}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.status=="One" && agent.calls==1)
        #expect(s.actions==["press"] && s.evidenceRequests==1 && s.watched==3)
    }

    @Test(arguments: [false, true])
    func menuConfirmationOnlyWaitsAfterAnAXTimeout(_ busy: Bool) async throws {
        var calls = [String]()
        var reads = 0
        try await WindowWorkspace.confirmMenuRecipient(7, validate: {
            calls.append("validate")
        }, wait: { delay in
            #expect(delay == .milliseconds(42))
            calls.append("wait")
        }, read: {
            calls.append("read")
            reads += 1
            if busy && reads == 1 { throw WindowWorkspaceAX.MenuReadTimeout() }
            return 7
        })
        let expected = busy ? ["validate","read","validate","wait","validate","read","validate"] :
                              ["validate","read"]
        #expect(calls == expected)
    }

    @Test func menuConfirmationCannotRecoverChangedOrMissingEvidence() async {
        for scenario in ["unsupported", "different", "foreground", "replaced", "timeout"] {
            var reads = 0, waits = 0
            do {
                try await WindowWorkspace.confirmMenuRecipient(7, validate: {
                    if scenario == "foreground" && waits > 0 { throw WindowWorkspace.Failure.foreground }
                }, wait: { _ in waits += 1 }, read: {
                    reads += 1
                    if scenario == "unsupported" { throw WindowWorkspace.Failure.unsupported }
                    if scenario == "different" { return 8 }
                    if reads == 1 || scenario == "timeout" { throw WindowWorkspaceAX.MenuReadTimeout() }
                    return scenario == "replaced" ? 8 : 7
                })
                Issue.record("Accepted unconfirmed menu recipient for \(scenario)")
            } catch {
                let initialFailure = scenario == "unsupported" || scenario == "different"
                #expect(waits == (initialFailure ? 0 : 1))
                #expect(reads == (initialFailure || scenario == "foreground" ? 1 : 2))
                if scenario == "timeout" { #expect(error is WindowWorkspaceAX.MenuReadTimeout) }
                else {
                    let expected: WindowWorkspace.Failure = scenario == "foreground" ? .foreground :
                        scenario == "unsupported" ? .unsupported : .uncertain
                    #expect(error as? WindowWorkspace.Failure == expected)
                }
            }
        }
    }

    @Test func cancellationDuringMenuConfirmationStopsBeforeAnotherRead() async {
        let task = Task { @MainActor in
            var reads = 0
            do {
                try await WindowWorkspace.confirmMenuRecipient(7, validate: {}, wait: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                }, read: {
                    reads += 1
                    if reads == 1 { throw WindowWorkspaceAX.MenuReadTimeout() }
                    return 7
                })
                Issue.record("Confirmed a cancelled menu read")
            } catch is CancellationError { #expect(reads == 1) }
            catch { Issue.record(error) }
        }
        await task.value
    }

    @Test func onlyAnIndependentlyVerifiedMenuCanSkipTheCheckmark() {
        let index=WindowMenuSurface.menuStart
        var rows=WindowReadback(complete:true,menus:[index:"File › New Tab"])
        #expect(!rows.canVerifyWithoutMenu([.press(index)],verifiedMenu:nil))
        #expect(!rows.canVerifyWithoutMenu([.press(index)],verifiedMenu:index+1))
        #expect(rows.canVerifyWithoutMenu([.press(index)],verifiedMenu:index))
        #expect(!rows.canVerifyWithoutMenu([.press(index),.wait("Loaded")],verifiedMenu:index))
        rows.complete=false
        #expect(!rows.canVerifyWithoutMenu([.press(index)],verifiedMenu:index))
    }

    @Test func nativeButtonFinishesOnlyAfterAChangedControlAndNeverRepeats() async throws {
        for ignored in [true,false] {
            let surface=Surface()
            surface.nativeFirst=true
            surface.addOCR=true
            surface.ignore=ignored
            let job=WindowAgent(target:target,surface:surface,provider:"Local",profileID:AgentProfile.onDevice.id,external:false)
            job.run("Press Increment") { input,_,_ in
                guard let result=try LocalWindowPlanner(input).directButtonPlan() else {
                    Issue.record("An exact press must not ask the model to press again")
                    throw WindowPlanError.invalid
                }
                return result
            }
            await job.waitUntilDone()
            #expect(surface.actions==["press"])
            #expect(surface.watched>=2)
            #expect(job.complete == !ignored)
            #expect(job.calls==0)
        }
    }
    @Test(arguments:[false,true])
    func unrelatedClockCannotConfirmIgnoredButton(_ ticking:Bool) async {
        let surface=Surface()
        surface.evidenceRead={ $0 }
        surface.nativeFirst=true
        surface.ignore=true
        surface.onFrame={ [weak surface] in
            guard let surface else {return}
            let second=ticking ? surface.watched : 0
            surface.clock=second
            surface.appendRows="\n[#4] AXStaticText \"Clock second \(second)\" (read)"
        }
        let job=WindowAgent(target:target,surface:surface,provider:"Local",profileID:AgentProfile.onDevice.id,external:false)
        job.run("Press Increment") { text,_,_ in
            try #require(try LocalWindowPlanner(text).directButtonPlan())
        }
        await job.waitUntilDone()
        #expect(surface.actions==["press"] && surface.count==0 && job.calls==0)
        #expect(surface.evidenceRequests==3)
        #expect(!job.complete)
    }

    @Test func agentDoesNotChooseADuplicatePastThePromptLimit() async {
        let surface=Surface()
        surface.appendRows=(4...34).map{"\n[#\($0)] AXStaticText \""+String(repeating:"x",count:180)+"\" (read)"}.joined()
            + "\n[#35] AXButton \"Increment\" (press)"
        let job=WindowAgent(target:target,surface:surface,provider:"Local",profileID:AgentProfile.onDevice.id,external:false)
        job.run("Press Increment") { input,_,_ in
            let view=try LocalWindowPlanner(input)
            #expect(try view.directButtonPlan()==nil)
            return try view.resolve("A")
        }
        await job.waitUntilDone()
        #expect(!job.complete && surface.actions.isEmpty)
    }

    @Test func shorthandAnswerRequiresAnInitialQuestionAndCannotCarryActions() async throws {
        let response = #"{"answer":"Blue"}"#
        #expect(throws:WindowPlanError.invalid) {try WindowPlan.parse(response)}
        for goal in ["Click Blue","Which is blue and then click it"] {
            #expect(throws:WindowPlanError.invalid) {try WindowPlan.generated(response,rows:"",question:goal)}
        }
        for raw in [#"{"answer":""}"#,#"{"answer":"Blue","actions":[]}"#,#"{"answer":1}"#] {
            #expect(throws:WindowPlanError.invalid) {try WindowPlan.generated(raw,rows:"",question:"Which one?")}
        }
        let s=Surface()
        let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,external:false,smartBinding:true)
        job.run("Which color is shown?") { _,_,_ in response }
        await job.waitUntilDone()
        #expect(job.conclusion == .answer && job.status=="Blue" && job.calls==1 && s.actions.isEmpty)
    }

    @Test func smartHostedBindingVerifiesOneButtonWithoutPicturesOrPlanning() async {
        for profile:UUID? in [nil,UUID(),AgentProfile.codex.id] {
            let s=Surface()
            s.nativeFirst=true
            s.evidenceRead={ $0 }
            let job=WindowAgent(target:target,surface:s,provider:"Hosted",profileID:profile,
                                external:false,smartBinding:true)
            job.run("Please click Increment") { _,_,_ in
                Issue.record("An exact AX press must bypass hosted planning")
                throw WindowPlanError.invalid
            }
            await job.waitUntilDone()
            #expect(job.complete && job.calls==0 && job.steps==1 && job.profileID==profile)
            #expect(s.actions==["press"] && s.count==1 && s.pictures==0 && s.evidenceRequests==1)
        }
    }

    @Test func smartHostedBindingUsesTheQuotedValueAndVerifiesOnce() async {
        for profile:UUID? in [nil,UUID(),AgentProfile.codex.id] {
            let form=Form()
            let job=WindowAgent(target:target,surface:form,provider:"Hosted",profileID:profile,
                                external:false,automatic:profile==nil,smartBinding:true)
            let goal=profile==nil ? #"In Scratch, Type "Rock  and Roll" into City"# : #"Set City to "Rock  and Roll""#
            job.run(goal) { _,_,_ in
                Issue.record("An exact field needs no hosted request")
                throw WindowPlanError.invalid
            }
            await job.waitUntilDone()
            #expect(job.complete && job.calls==0 && job.steps==1)
            // Original observation, preflight, then proof on the renumbered row.
            #expect(form.writes==["Rock  and Roll"] && form.reads==3)
        }
    }

    @Test(arguments:["Press Increment",#"Set Name to "River""#])
    func hostedBindingIsOptIn(_ goal:String) async {
        let s=Surface()
        let job=WindowAgent(target:target,surface:s,provider:"Hosted",profileID:nil,external:false)
        job.run(goal) { _,_,_ in
            #"{"finish":"ask","message":"Confirm the field or button."}"#
        }
        await job.waitUntilDone()
        #expect(!job.smartBinding && job.calls==1 && job.conclusion == .ask)
        #expect(s.watched==1 && s.actions.isEmpty)
    }

    @Test(arguments:["Press Increment then press Increment","Press Increment if the graph is blue",
                     "Which label is highlighted?",#"Set Name to "River""#,"Press Increment"])
    func smartHostedMissKeepsTheSelectedPlannerAndOriginalPicture(_ goal:String) async {
        let s=Surface()
        if goal=="Press Increment" {s.appendRows="\n[#4001] Menu \"Edit › Increment\" (press)"}
        if goal.hasPrefix("Set") {s.appendRows="\nOCR \"Heading\" (read)"}
        let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,
                            external:false,smartBinding:true)
        job.run(goal) { input,_,image in
            #expect(input.hasPrefix("Goal "+WindowWorkspacePolicy.quoted(goal)+"\n"))
            #expect(!input.contains("Verified presses") && image==Data([0xff,0xd8,0,0xff,0xd9]))
            return #"{"finish":"ask","message":"Which control?"}"#
        }
        await job.waitUntilDone()
        #expect(job.calls==1 && job.conclusion == .ask && job.profileID==AgentProfile.codex.id)
        #expect(s.actions.isEmpty && s.pictures==1 && s.watched==1)
    }

    @Test func smartBindingCannotExposeOrAcceptAControlBeyondTheHostedLimit() async {
        let s=Surface()
        s.prependRows=(4...34).map { "[#\($0)] AXStaticText \""+String(repeating:"x",count:170)+"\" (read)\n" }.joined()
        let job=WindowAgent(target:target,surface:s,provider:"Hosted",profileID:nil,
                            external:false,vision:false,smartBinding:true)
        job.run("Press Increment") { input,_,image in
            #expect(image.isEmpty && input.contains("[#4]") && !input.contains("[#1]"))
            return self.increase
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.calls==1 && job.status==WindowPlanError.expired.errorDescription)
        #expect(s.watched==1 && s.actions.isEmpty)
    }

    @Test func smartBindingNeverHandsAnUnverifiedPressToTheHost() async {
        let s=Surface()
        s.ignore=true
        s.nativeFirst=true
        s.evidenceRead={ $0 }
        let job=WindowAgent(target:target,surface:s,provider:"Hosted",profileID:nil,external:false,smartBinding:true)
        job.run("Press Increment") { _,_,_ in
            Issue.record("An unverified press cannot authorize a second attempt")
            throw WindowPlanError.invalid
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.calls==0 && job.status==WindowPlanError.noChange.errorDescription)
        #expect(s.actions==["press"] && s.count==0 && s.pictures==0)
    }

    @Test func codexBindsLiveControlsWithoutInferringARequestTwice() async {
        let s=Surface()
        let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,external:false)
        job.run("Cloudy, please click Increment.") { _,_,_ in
            Issue.record("The matched press and readback should not need a model call")
            throw WindowPlanError.invalid
        }
        await job.waitUntilDone()
        #expect(s.actions==["press"] && s.count==1 && s.watched>=2)
        #expect(job.complete && job.calls==0 && job.steps==1)
    }

    @Test func codexDoesNotRepeatAnUnconfirmedFirstPress() async {
        let s=Surface()
        s.ignore=true
        let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,external:false)
        job.run("Press Increment then press Increment") { _,_,_ in
            Issue.record("Do not replan an uncertain delivery")
            throw WindowPlanError.invalid
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.calls==0 && s.actions==["press"] && s.count==0)
        #expect(job.status==WindowPlanError.noChange.errorDescription)
    }

    @Test func latePaintAdvancesOnlyOnTheConfirmedPage() async {
        for profile in [AgentProfile.codex.id,AgentProfile.onDevice.id] {
            let s=Surface()
            s.ignore=true
            s.onFrame={ [weak s] in
                guard let s else {return}
                if s.watched==4 {s.count=1;s.ignore=false}
            }
            let job=WindowAgent(target:target,surface:s,provider:"Test",profileID:profile,external:false,
                                automatic:true,vision:false)
            job.run("In Scratch, press Increment and then tap Increment") { _,_,_ in
                Issue.record("Both actions were explicit and acquired from separate fresh reads")
                throw WindowPlanError.invalid
            }
            await job.waitUntilDone()
            #expect(job.complete && job.calls==0 && s.actions==["press","press"] && s.count==2)
            #expect(s.watched==5)
        }
    }

    @Test func missingNextButtonHandsConfirmedProgressToTheModel() async {
        let s=Surface()
        let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,external:false)
        job.run("Click Increment then click Details") { text,_,image in
            #expect(text.contains("Confirmed the first 1 requested") && text.contains("Do not repeat"))
            #expect(text.contains("Score 1") && !image.isEmpty)
            #expect(!text.contains("Score 0"))
            return #"{"finish":"ask","message":"I pressed Increment. Where is Details?"}"#
        }
        await job.waitUntilDone()
        #expect(!job.complete && job.calls==1 && job.conclusion == .ask)
        #expect(s.actions==["press"] && s.count==1)
    }

    @Test(arguments:[false,true])
    func secondStepCannotBeSkippedOrReplacedWithTheFirst(_ pauseDuringReadback:Bool) async {
        for reply in [finish,increase,#"{"finish":"answer","message":"All set."}"#] {
            let s=Surface()
            let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,external:false,limit:3)
            s.onFrame={ [weak s,weak job] in
                guard pauseDuringReadback,s?.watched==2,let job else {return}
                job.setPaused(true)
                Task { @MainActor in job.setPaused(false) }
            }
            job.run("Press Increment then press Details") {_,_,_ in reply}
            await job.waitUntilDone()
            #expect(job.conclusion == .ask && !job.complete && job.calls==1)
            #expect(s.actions==["press"] && s.count==1)
        }
    }

    @Test(arguments:[true,false])
    func resumeKeepsBothRequestedPresses(_ beforeFirst:Bool) async {
        for profile in [AgentProfile.codex.id,AgentProfile.onDevice.id] {
            let s=Surface()
            let job=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:profile,external:false,limit:3)
            var interrupted=false
            let pauseOnce:()->Void={ [weak job] in
                guard !interrupted,let job else {return}
                interrupted=true
                job.setPaused(true)
                Task { @MainActor in job.setPaused(false) }
            }
            if beforeFirst {s.onFrame=pauseOnce} else {s.onPress=pauseOnce}
            job.run("Press Increment then press Increment") {_,_,_ in finish}
            await job.waitUntilDone()
            #expect(interrupted && job.complete && job.steps==2 && job.calls==0)
            #expect(s.actions==["press","press"] && s.count==2)
        }
    }

    @Test func redirectWhilePausedDiscardsTheRemainingPress() async {
        for profile in [AgentProfile.codex.id,AgentProfile.onDevice.id] {
            let s=Surface()
            let job=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:profile,external:false,limit:3)
            s.onPress={ [weak job] in
                job?.setPaused(true)
                #expect(job?.redirect("Read the score")==true)
            }
            job.run("Press Increment then press Increment") {input,_,_ in
                #expect(input.contains("Read the score") && input.contains("Score 1"))
                return #"{"finish":"answer","message":"One"}"#
            }
            await job.waitUntilDone()
            #expect(job.complete && job.conclusion == .answer && job.calls==1)
            #expect(s.actions==["press"] && s.count==1)
        }
    }

    private final class PendingPage:WindowSurface {
        var actions=[Int]()
        var secondReads=0
        let rename:Bool
        var loadOn=2
        var onRecheck:(()->Void)?
        init(rename:Bool) {self.rename=rename}
        func readWindow() async throws -> WindowSample {
            if actions.count==1 {secondReads+=1}
            let loaded=secondReads>=loadOn
            let repaint=secondReads>0 && !loaded
            let first=loaded ? "Back" : repaint && rename ? "Loading" : "Next"
            let details=loaded ? 45:4
            let label=actions.count>1 ? "Hide details":"Details"
            var controls:[Int:WindowReadback.Control]=[
                1:.init(id:1,role:"AXButton",label:first,enabled:!repaint || rename)]
            if secondReads==2,let onRecheck {
                // Details disappears for this observation, then the old ID returns on resume.
                onRecheck()
            } else {
                controls[details] = .init(id:details,role:"AXButton",label:label)
            }
            let rows=controls.sorted{$0.key<$1.key}.map { i,c in
                "[#\(i)] AXButton \"\(c.label)\" ("+(c.enabled ? "press":"disabled")+")"
            }
            return WindowSample(image:Data(),text:rows.joined(separator:"\n"),
                                size:.init(width:480,height:320),readback:.init(controls:controls,complete:true))
        }
        func press(_ index:Int) async throws {actions.append(index)}
        func set(_ index:Int,value:String) async throws {throw WindowPlanError.invalid}
        func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.invalid}
        func close() {}
    }

    @Test func transientNavigationDoesNotActivateDetailsOnThePreviousPage() async {
        for rename in [false,true] {
            let s=PendingPage(rename:rename)
            let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,external:false)
            job.run("Press Next then press Details") {_,_,_ in throw WindowPlanError.invalid}
            await job.waitUntilDone()
            #expect(job.complete && s.actions==[1,45] && s.secondReads==2 && job.calls==0)
        }
    }

    @Test(arguments:[true,false])
    func resumeRechecksThePreviousPageBeforePressingDetails(_ loads:Bool) async {
        for profile in [AgentProfile.codex.id,AgentProfile.onDevice.id] {
            let s=PendingPage(rename:loads)
            s.loadOn=loads ? 4 : .max
            let job=WindowAgent(target:target,surface:s,provider:"Fixture",profileID:profile,external:false,limit:3)
            s.onRecheck={ [weak job] in
                guard let job else {return}
                job.setPaused(true)
                Task { @MainActor in job.setPaused(false) }
            }
            job.run("Press Next then press Details") {_,_,_ in throw WindowPlanError.invalid}
            await job.waitUntilDone()
            #expect(job.calls==0 && s.secondReads>=3)
            if loads {
                #expect(job.complete && s.actions==[1,45])
            } else {
                #expect(!job.complete && job.conclusion == .ask && s.actions==[1])
            }
        }
    }

    enum Repaint:CaseIterable,Sendable {
        case hiddenOnce,replaced,rollback,counterAdvanced,hiddenUntilFallback
    }

    @Test(arguments:Repaint.allCases)
    func returningControlWithoutItsOldRowIsNotANewDestination(_ scenario:Repaint) async {
        // Real row publication retires the old row when Details disappears.
        // Its return in the same panel must not make that control look new.
        final class Surface:WindowSurface {
            typealias Rows=WindowWorkspaceRows<Int>
            var rows=Rows()
            var events=[Int]()
            var frames=0
            var latest=[Rows.Entry]()
            var pause:(()->Void)?
            let scenario:Repaint
            init(_ scenario:Repaint) {self.scenario=scenario}
            func readWindow() async throws -> WindowSample {
                frames+=1
                let fresh=scenario == .replaced && frames>=6
                let restored=(scenario == .rollback || scenario == .counterAdvanced) && frames>=4
                let second=fresh || (restored && scenario == .counterAdvanced)
                func button(_ id:Int,_ title:String)->Rows.Entry {
                    .init(identity:id,control:.init(role:"AXButton",title:title,
                           bounds:.init(x:id*85,y:10,width:75,height:32),actions:["AXPress"]),parent:100)
                }
                let source=button(fresh ? 3:1,fresh ? "Back":events.isEmpty || restored ? "Next":"Loading")
                let details=button(fresh ? 4:2,events.count>=2 ? "Hide details":"Details")
                let hidden=scenario == .hiddenUntilFallback ? (3...5).contains(frames):frames==3
                latest=hidden ? [source]:[source,details]
                latest.append(.init(identity:5,control:.init(role:"AXStaticText",
                    title:second ? "Page 2 of 2":"Page 1 of 2",
                    bounds:.init(x:5,y:64,width:140,height:20),actions:[]),parent:100))
                let text=try rows.publish(latest)
                if frames==3 && scenario != .hiddenUntilFallback {pause?()}
                return .init(image:Data(),text:text,size:.init(width:480,height:320),readback:rows.readback)
            }
            func press(_ index:Int) async throws {
                let current=try rows.verify(index,.press,fresh:latest)
                events.append(current.identity)
                rows.completed(index,.press)
            }
            func set(_ index:Int,value:String) async throws {throw WindowPlanError.invalid}
            func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.invalid}
            func close() {}
        }
        for profile in [AgentProfile.codex.id,AgentProfile.onDevice.id] {
            let surface=Surface(scenario)
            let job=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:profile,
                                external:false,vision:false,limit:3)
            surface.pause={ [weak job] in
                job?.setPaused(true)
                Task { @MainActor in job?.setPaused(false) }
            }
            job.run("Press Next then press Details") {_,_,_ in
                if scenario == .hiddenUntilFallback && job.calls==1 {surface.pause?()}
                return #"{"finish":"ask","message":"Wait for page?"}"#
            }
            await job.waitUntilDone()
            #expect(job.calls==(scenario == .hiddenUntilFallback ? 1:0) && surface.frames>=4)
            switch scenario {
            case .replaced: #expect(job.complete && surface.events==[1,4])
            case .counterAdvanced: #expect(job.complete && surface.events==[1,2])
            default: #expect(!job.complete && job.conclusion == .ask && surface.events==[1])
            }
        }
    }

    @Test func codexNavigationBindsEachFreshPageAndRequiresEvidence() async {
        final class Pages:WindowSurface {
            var indices=[Int]()
            var reads=0
            func readWindow() async throws -> WindowSample {
                reads+=1
                let p=indices.count
                let entries:[Int:WindowReadback.Control]=switch p {
                case 0:[4:.init(id:20,role:"AXButton",label:"Browse"),5:.init(id:21,role:"AXButton",label:"Preview")]
                case 1:[4:.init(id:22,role:"AXButton",label:"Back"),89:.init(id:23,role:"AXButton",label:"Details")]
                default:[9:.init(id:91,role:"AXStaticText",label:"Detail page")]
                }
                let rows=entries.sorted{$0.key<$1.key}.map { i,c in
                    "[#\(i)] \(c.role) \"\(c.label)\" ("+(c.role=="AXButton" ? "press":"read")+")"
                }
                return WindowSample(image:Data(),text:rows.joined(separator:"\n"),size:.init(width:480,height:320),
                                    readback:.init(controls:entries,complete:true))
            }
            func press(_ index:Int) async throws {indices.append(index)}
            func set(_ index:Int,value:String) async throws {throw WindowPlanError.invalid}
            func scroll(_ index:Int,down:Bool) async throws {throw WindowPlanError.invalid}
            func close(){}
        }
        let s=Pages()
        let job=WindowAgent(target:target,surface:s,provider:"Codex",profileID:AgentProfile.codex.id,
                            external:false,vision:false)
        job.run("Please press Browse then click Details") {_,_,_ in
            Issue.record("Both titles are fully specified and verified")
            throw WindowPlanError.invalid
        }
        await job.waitUntilDone()
        #expect(job.complete && job.steps==2 && job.calls==0)
        #expect(s.indices==[4,89] && s.reads==3)
    }

    @Test func codexDirectResolutionNeedsMatchingTypedAndExposedEvidence() {
        let row=#"[#4] AXButton "Browse" (press)"#
        var s=WindowSample(image:Data(),text:row,size:.init(width:480,height:320),
                           readback:.init(controls:[4:.init(id:1,role:"AXButton",label:"Browse")],complete:true))
        func match(_ goal:String="Click Browse",_ rows:String?=nil,verified:Int=0)->Bool {
            LocalWindowPlanner.bindPress(goal,to:s,exposed:rows ?? row,verified:verified) != nil
        }
        #expect(match())
        #expect(!match("Press .Browse"))
        #expect(LocalWindowPlanner.pressTitles("Please press .NET")==[".net"])
        #expect(!match("Press Browse..."))
        #expect(!match("Press Browse…"))
        #expect(!match("Click Browse?"))
        s.readback.controls[4]?.bounds=CGRect(x:479,y:15,width:70,height:24)
        #expect(!match())
        s.readback.windowBounds=CGRect(x:400,y:0,width:480,height:320)
        #expect(match())
        s.readback.controls[9] = .init(id:91,role:"AXButton",label:"Browse...")
        #expect(!match())
        s.readback.controls.removeValue(forKey:9)
        #expect(!match("Click Browse",String(row.dropLast())))
        #expect(!match("Click Browse",verified:1))
        for goal in ["Don't press Browse","What if I click Browse?","Click Browse then buy a book",
                     "Click Browse and wait","Please click Browse if it’s on the right",
                     "Press Browse then press Delete","Click Browse then","Click Browse twice"] {
            #expect(!match(goal))
        }
        s.readback.complete=false
        #expect(!match())
        s.readback.complete=true
        s.readback.controls[4]?.enabled=false
        #expect(!match())
        s.readback.controls[4]?.enabled=true
        s.readback.controls[9] = .init(id:91,role:"AXButton",label:"BROWSE")
        #expect(!match())
        s.readback.controls.removeValue(forKey:9)
        s.readback.controls[4] = .init(id:1,role:"AXButton",label:"Back")
        #expect(!match())
    }

    @Test func plannerRowsRejectHiddenAndClippedControlsBeforeSplitting() async {
        for (offset,slow) in [(6081,false),(4990,false),(4990,true)] {
            let surface=Surface()
            let start="[#4] AXScrollBar (scrollUp,scrollDown)\n"
            let padding=(5...30).map{"[#\($0)] AXStaticText \""+String(repeating:"x",count:145)+"\" (read)\n"}.joined()
            surface.prependRows=start+padding+String(repeating:"y",count:offset-start.count-padding.count-1)+"\n"
            let agent=job(surface,vision:false)
            if slow {agent.setPace(.slower)}
            agent.run("Work in this window") { input,_,image in
                guard agent.calls==1 else {return self.finish}
                #expect(image.isEmpty && input.contains(start) && !input.contains("[#1]"))
                if offset>5000 {return self.increase}
                return #"{"actions":[{"type":"scroll","index":4,"down":true},{"type":"press","index":1}]}"#
            }
            await agent.waitUntilDone()
            #expect(!agent.complete && agent.calls==1 && surface.actions.isEmpty)
            #expect(surface.watched==1 && surface.closed)
        }
    }

    @Test func plannerRowsIncludeAnExactBoundaryAndExpireOnRecapture() async {
        let surface=Surface()
        let row="[#1] AXButton \"Increment\" (press)"
        surface.prependRows=String(repeating:"é",count:5000-row.count-1)+"\n"
        surface.onPress={ [weak surface] in surface?.prependRows+="x\n" }
        let agent=job(surface,vision:false)
        agent.run("Check the counter") { input,_,_ in
            if agent.calls==1 {#expect(input.hasSuffix(row))}
            else {#expect(!input.contains("[#1]"))}
            return agent.calls<=2 ? self.increase:self.finish
        }
        await agent.waitUntilDone()
        #expect(agent.calls==2 && surface.actions==["press"] && !agent.complete)
    }

    @Test func plannerRowsCannotExpandAfterRedactionOrAuthorizeAnIncompleteRow() async {
        let redacted="[#4] AXStaticText \"Authorization: "+String(repeating:"x",count:140)+"\" (read)\n"
        let surface=Surface()
        surface.prependRows=String(repeating:"p",count:5000-redacted.count-1)+"\n"+redacted
        let agent=job(surface,vision:false)
        agent.run("Read the visible controls") {input,_,_ in
            #expect(!input.contains("[#1]") && !input.contains("Authorization:"))
            return agent.calls==1 ? self.increase:self.finish
        }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.calls==1 && surface.actions.isEmpty)
        let rows=WindowAgent.exposed("[#1] AXButton \"Authorization: example\" (press)\nOCR \"[#2]\" (read)")
        #expect(rows.ids.isEmpty)
    }

    @Test func mcpNeverDeliversAnIndexBeyondTheLastCompleteRow() async throws {
        let text="[#3] AXScrollBar (scrollUp,scrollDown)\n"+String(repeating:"x",count:6450)+"\n[#1] AXButton \"Increment\" (press)\n[#2] AXButton \"Hidden\" (press)"
        let visible=WindowAgent.exposed(text)
        #expect(visible.ids==[3])
        #expect(!visible.text.contains("[#1]"))
        let surface=Surface()
        let batch=WindowBatch(surface:surface)
        let id=try await batch.observe().id
        await #expect(throws:WindowPlanError.expired) {
            try await batch.apply([.scroll(3,true),.press(1)],snapshot:id,exposedRows:visible.ids)
        }
        #expect(surface.actions.isEmpty)
        await #expect(throws:WindowPlanError.expired) {try await batch.apply([.press(1)],snapshot:id)}
        batch.close()
    }
    private func job(_ surface:Surface,vision:Bool=true,deadline:Duration = .seconds(10)) -> WindowAgent {
        WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false,vision:vision,deadline:deadline)
    }
    private let increase=#"{"actions":[{"type":"press","index":1}]}"#
    private let finish=#"{"finish":"done","message":"Score advanced."}"#

    final class Board:WindowSurface {
        var terminalAt:Int?
        var events=[String]()
        var reads=0
        var moved=true
        var replyAt=4
        var computerGame=false
        var staleReads=Set<Int>()
        var acceptAt=1
        var lateTitle=false
        var staleAtPress:Int?
        func readWindow() async throws -> WindowSample {
            reads+=1
            events.append("observe")
            if staleReads.contains(reads) {throw WindowWorkspace.Failure.stale}
            var squares=[Int:String]()
            for n in 0..<64 {squares[n+1] = String(UnicodeScalar(97+n/8)!)+String(n%8+1)}
            let pawn=moved && reads>=acceptAt && events.contains("press 36") ? 36 : 34
            squares[pawn]="White Pawn, "+squares[pawn]!
            let opponent=reads>=replyAt ? 37 : 39
            squares[opponent]="Black Pawn, "+squares[opponent]!
            let rows=squares.keys.sorted().map {"[#\($0)] AXButton \"\(squares[$0]!)\" (press)"}
            let color=pawn==36 && opponent==39 && !lateTitle ? "Black" : "White"
            return .init(image:Data([UInt8(truncatingIfNeeded:reads)]),text:rows.joined(separator:"\n"),
                         size:.init(width:400,height:400),squares:squares,
                         chessTurn:terminalAt==reads ? ChessTurn("Game 1 | Player - Computer (White wins!)") :
                            (computerGame ? ChessTurn("Game 1 | Player - Computer   (\(color) to Move)") : nil))
        }
        func press(_ index:Int) async throws {
            if staleAtPress==index {
                staleAtPress=nil
                events.append("refused")
                throw WindowWorkspace.Failure.stale
            }
            events.append("press \(index)")
        }
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected edit")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {}
    }

    // Assign AX rows in reverse rank order, independently of the FEN scan.
    // A refresh can replace every row, even when the position is unchanged.
    private func chessSample(_ pieces:[String:String],lastRow:Int=4000) -> WindowSample {
        var squares=[Int:String]()
        for (column,file) in "abcdefgh".enumerated() {
            for rank in 1...8 {
                let name=String(file)+String(rank)
                let index=lastRow-(rank-1)*8-column
                squares[index]=(pieces[name].map{$0+", "} ?? "")+name
            }
        }
        return WindowSample(image:Data(),text:"",size:CGSize(width:400,height:400),squares:squares)
    }

    @Test func localChessFENTracksBothSidesAndCapturesAcrossFreshRows() throws {
        let back=["Rook","Knight","Bishop","Queen","King","Bishop","Knight","Rook"]
        var pieces=[String:String]()
        for (file,man) in zip("abcdefgh",back) {
            pieces["\(file)1"]="White "+man
            pieces["\(file)2"]="White Pawn"
            pieces["\(file)7"]="Black Pawn"
            pieces["\(file)8"]="Black "+man
        }
        var sample=chessSample(pieces)
        var position=try LocalChess.Position(sample)
        #expect(position.layout == "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR")
        #expect(position.rows.count == 64 && position.pieces.count == 32)
        #expect(position.rows["a1"] == 4000 && position.rows["e2"] == 3988)
        #expect(position.rows["e4"] == 3972 && position.pieces["e4"] == nil)
        let moves=[
            ("e2","e4","rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR",32),
            ("d7","d5","rnbqkbnr/ppp1pppp/8/3p4/4P3/8/PPPP1PPP/RNBQKBNR",32),
            ("e4","d5","rnbqkbnr/ppp1pppp/8/3P4/8/8/PPPP1PPP/RNBQKBNR",31),
            ("d8","d5","rnb1kbnr/ppp1pppp/8/3q4/8/8/PPPP1PPP/RNBQKBNR",30)
        ]
        for (i,move) in moves.enumerated() {
            let (from,to,layout,count)=move
            let source=try #require(position.rows[from])
            let destination=try #require(position.rows[to])
            let actions:[WindowOperation]=[.press(source),.press(destination)]
            #expect(try sample.boardMove(actions))
            let transfer=try #require(WindowSample.Transfer(actions,in:sample))
            #expect(transfer.from == from && transfer.to == to)
            let moving=try #require(position.pieces[from])
            let piece=try #require(pieces[from])
            pieces[from]=nil
            pieces[to]=piece
            sample=chessSample(pieces,lastRow:64*(i+1))
            #expect(transfer.visible(in:sample))
            position=try LocalChess.Position(sample)
            #expect(position.layout == layout)
            #expect(position.pieces.count == count)
            #expect(position.pieces[from] == nil && position.pieces[to] == moving)
            #expect(position.rows[to] != destination && position.rows["h8"] == 64*i+1)
        }
    }

    @Test func localChessFENReflectsBothCastlingPiecesAndAnEnPassantCapture() throws {
        var pieces=["e1":"White King","h1":"White Rook","e8":"Black King","e5":"White Pawn","d7":"Black Pawn"]
        let initial=try LocalChess.Position(chessSample(pieces))
        #expect(initial.layout == "4k3/3p4/8/4P3/8/8/8/4K2R")
        pieces["e1"]=nil
        pieces["h1"]=nil
        pieces["g1"]="White King"
        pieces["f1"]="White Rook"
        pieces["d7"]=nil
        pieces["d5"]="Black Pawn"
        let reply=try LocalChess.Position(chessSample(pieces))
        #expect(reply.layout == "4k3/8/8/3pP3/8/8/8/5RK1")
        // The captured pawn disappears from a different square than the landing square.
        pieces["e5"]=nil
        pieces["d5"]=nil
        pieces["d6"]="White Pawn"
        let capture=try LocalChess.Position(chessSample(pieces))
        #expect(capture.layout == "4k3/8/3P4/8/8/8/8/5RK1")
        #expect(capture.pieces["d5"] == nil && capture.rows["d5"] != nil)
    }

    @Test func localChessFENKeepsEmptyRanksAndPromotedPiecesAfterACapture() throws {
        var pieces=["a1":"White King","e8":"Black King","g7":"White Pawn","h8":"Black Rook"]
        let before=chessSample(pieces)
        let position=try LocalChess.Position(before)
        #expect(position.layout == "4k2r/6P1/8/8/8/8/8/K7")
        let source=try #require(position.rows["g7"])
        let target=try #require(position.rows["h8"])
        let capture=try #require(WindowSample.Transfer([.press(source),.press(target)],in:before))
        pieces["g7"]=nil
        pieces["h8"]="White Queen"
        let after=chessSample(pieces,lastRow:64)
        let promoted=try LocalChess.Position(after)
        #expect(capture.visible(in:after))
        #expect(promoted.layout == "4k2Q/8/8/8/8/8/8/K7")
        #expect(promoted.pieces == ["a1":"K","e8":"k","h8":"Q"])
    }

    @Test func localChessRejectsInvalidSquaresRowsAndPieces() throws {
        let valid=chessSample(["e1":"White King","e8":"Black King"])
        let position=try LocalChess.Position(valid)
        #expect(position.layout == "4k3/8/8/8/8/8/8/4K3")
        func reject(_ sample:WindowSample,_ reason:String) throws {
            do {
                _=try LocalChess.Position(sample)
                Issue.record("LocalChess accepted \(reason)")
            } catch LocalChess.Failure.invalid {}
        }
        let a1=try #require(position.rows["a1"])
        var short=valid
        short.squares[a1]=nil
        try reject(short,"missing square")
        var extra=valid
        extra.squares[1]="a1"
        try reject(extra,"extra square")
        for index in [0,4001] {
            var invalid=short
            invalid.squares[index]="a1"
            try reject(invalid,"invalid AX index \(index)")
        }
        for (square,label) in [
            ("a1","B1"),("a1","i1"),("a1","a9"),("a1",""),
            ("e1","e1"),("e8","e8"),("a1","White King, a1"),("a8","Black King, a8"),
            ("a1","Black Pawn, a1"),("a8","White Pawn, a8"),
            ("c4","Blue Knight, c4"),("c4","White Dragon, c4"),("c4","Queen, c4")
        ] {
            var invalid=valid
            let index=try #require(position.rows[square])
            invalid.squares[index]=label
            try reject(invalid,"\(square) labelled \(label)")
        }
    }

    @Test func onlyConfirmedMinimizedNonmodalDocumentsCanBeIgnoredInTheDock() {
        let flags:[Bool?]=[true,false,nil]
        for subrole in [kAXStandardWindowSubrole,kAXDialogSubrole] {
            for modal in flags {
                for minimized in flags {
                    let ignored=WindowWorkspacePolicy.inDock(role:kAXWindowRole,subrole:subrole,
                                                             modal:modal,minimized:minimized)
                    #expect(ignored == (modal == false && minimized == true))
                }
            }
        }
        for (role,subrole) in [(kAXSheetRole,kAXDialogSubrole),(kAXWindowRole,kAXSystemDialogSubrole),
                               (kAXWindowRole,"")] {
            #expect(!WindowWorkspacePolicy.inDock(role:role,subrole:subrole,modal:false,minimized:true))
        }
    }

    @Test func windowGesturePreservesFractionalAXPointsAcrossDisplayOrigins() {
        let primary=CGRect(x:0,y:0,width:1440,height:900)
        let center=CGPoint(x:712.25,y:188.5)
        #expect(WindowGesture.appKit(center,display:primary,screen:primary) == CGPoint(x:712.25,y:711.5))
        let display=CGRect(x:-1600,y:-300,width:1600,height:1000)
        let screen=CGRect(x:-1600,y:200,width:1600,height:1000)
        let input=CGPoint(x:-1320.75,y:-120.25)
        #expect(WindowGesture.appKit(input,display:display,screen:screen) == CGPoint(x:-1320.75,y:1020.25))
        let local=CGRect(origin:.zero,size:display.size)
        #expect(WindowGesture.appKit(input,display:display,screen:local) == CGPoint(x:279.25,y:820.25))
    }

    @Test func windowGestureUsesOnlyOverlappingLayersAheadOfTheExactWindow() throws {
        typealias Layer=WindowGesture.Layer
        let box=CGRect(x:100,y:80,width:400,height:320)
        let pinned=WindowWorkspacePolicy.Window(id:10,pid:42,bounds:box)
        let match=Layer(id:10,pid:42,level:0,bounds:box)
        let mark=Layer(id:11,pid:51,level:3,bounds:box)
        let sibling=Layer(id:12,pid:42,level:0,bounds:CGRect(x:50,y:50,width:100,height:100))
        let menu=Layer(id:13,pid:43,level:24,bounds:CGRect(x:280,y:140,width:100,height:70))
        let outside=Layer(id:14,pid:43,level:0,bounds:box.offsetBy(dx:500,dy:0))
        let behind=Layer(id:15,pid:44,level:0,bounds:box)
        let stack=[mark,sibling,outside,menu,match,behind]
        let covers=try #require(WindowGesture.occluders(for:pinned,in:stack,excluding:[mark.id]))
        #expect(covers == [sibling.bounds,menu.bounds])
        #expect(covers.contains(where:{$0.contains(CGPoint(x:300,y:160))}))
        #expect(!covers.contains(where:{$0.contains(CGPoint(x:300,y:300))}))
        #expect(WindowGesture.occluders(for:pinned,in:[match,behind],excluding:[])?.isEmpty == true)
        for stale in [behind,Layer(id:10,pid:43,level:0,bounds:box),
                      Layer(id:10,pid:42,level:1,bounds:box),
                      Layer(id:10,pid:42,level:0,bounds:box.offsetBy(dx:0.5,dy:0))] {
            #expect(WindowGesture.occluders(for:pinned,in:[stale],excluding:[]) == nil)
        }
    }

    @Test func windowGestureDocksOnlyWhereTheWholeBadgeFits() throws {
        let screen=CGRect(x:-900,y:0,width:900,height:700)
        let box=CGRect(x:-600,y:50,width:450,height:300)
        let first=try #require(WindowGesture.dock(in:box,avoiding:[],displays:[screen]))
        // Cover the rim only. A center-point check would leave the badge
        // partly over another app.
        let rim=CGRect(x:first.x+8,y:first.y-3,width:6,height:6)
        let moved=try #require(WindowGesture.dock(in:box,avoiding:[rim],displays:[screen]))
        let badge=CGRect(x:moved.x-12,y:moved.y-12,width:24,height:24)
        #expect(moved != first && !badge.intersects(rim))
        #expect(box.contains(badge) && screen.contains(badge))
        #expect(WindowGesture.dock(in:box,avoiding:[box],displays:[screen]) == nil)
        #expect(WindowGesture.dock(in:box,avoiding:[],displays:[]) == nil)
        let sliver=CGRect(x:-20,y:50,width:450,height:300)
        #expect(WindowGesture.dock(in:sliver,avoiding:[],displays:[screen]) == nil)
        let small=CGRect(x:-200,y:50,width:31,height:80)
        #expect(WindowGesture.dock(in:small,avoiding:[],displays:[screen]) == nil)
    }

    @Test func onlyComputerGamesAdvertiseAutomaticOpponentWaiting() {
        #expect(ChessTurn("Game 1 | Player - Computer   (White to Move)")?.waiting == false)
        #expect(ChessTurn("Game 1 | Player - Computer   (Black to Move)")?.waiting == true)
        #expect(ChessTurn("Game 1 | Computer - Player (White to Move)")?.waiting == true)
        #expect(ChessTurn("Game 1 | Player - Player (White to Move)") == nil)
        #expect(ChessTurn("Game 1 | Player - Computer (White wins!)")?.result == "white")
        #expect(ChessTurn("Game 1 | Player - Computer (Black wins!)")?.waiting == false)
        #expect(ChessTurn("Game 1 | Player - Computer (Draw)")?.result == "draw")
    }
    @Test func automaticTurnRecoveryNeverSpendsAnotherCallDuringBlackOrReplaysPresses() async {
        let surface=Board()
        surface.computerGame=true
        surface.staleReads=[2,5]
        surface.acceptAt=4
        surface.replyAt=7
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false,
                              vision:false,deadline:.seconds(9))
        agent.run("Play and verify a reply") { input,_,_ in
            #expect(input.contains("Current live turn: white"))
            if agent.calls==1 {return #"{"actions":[{"type":"press","index":34},{"type":"press","index":36}]}"#}
            #expect(input.contains("e2 to e4 verified") && input.contains("Black Pawn, e5"))
            return #"{"finish":"done","message":"e4 e5"}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && agent.steps==2)
        #expect(agent.verifiedMoves==1 && agent.lastMove=="e2 → e4")
        #expect(surface.events.filter{$0.hasPrefix("press")}==["press 34","press 36"])
        #expect(surface.reads==7)
    }
    @Test func unrelatedBoardChangesCannotConfirmOwnMove() async throws {
        let surface=Board(), batch=WindowBatch(surface:surface,wait:.zero)
        surface.moved=false
        surface.replyAt=2
        let first=try await batch.observe()
        let result=try await batch.apply([.press(34),.press(36)],snapshot:first.id)
        #expect(result.sample.positionChanged(from:first.sample))
        #expect(batch.needsEvidence && batch.receipt.contains("not verified"))
        _=try await batch.observe()
        #expect(batch.needsEvidence)
    }
    @Test func staleFirstSquareRequiresFreshPlanAndOldTitleCannotSkipOpponent() async {
        let surface=Board()
        surface.computerGame=true
        surface.lateTitle=true
        surface.replyAt=5
        surface.staleAtPress=34
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false)
        agent.run("Play a move") { input,_,_ in
            if agent.calls==2 {#expect(input.contains("expired"))}
            if agent.calls<=2 {return #"{"actions":[{"type":"press","index":34},{"type":"press","index":36}]}"#}
            #expect(input.contains("Black Pawn, e5"))
            return #"{"finish":"done","message":"Black has replied."}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==3 && agent.verifiedMoves==1)
        #expect(surface.events==["observe","refused","observe","press 34","press 36","observe","observe","observe"])
    }
    @Test func neverReplaysAnInterruptedHalfMove() async {
        let surface=Board()
        surface.computerGame=true
        surface.staleAtPress=36
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false)
        agent.run("Play a move") { _,_,_ in
            #"{"actions":[{"type":"press","index":34},{"type":"press","index":36}]}"#
        }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.calls==1 && agent.verifiedMoves==0)
        #expect(surface.events==["observe","press 34","refused"])
    }
    @Test func immediatelyVisibleReplyDoesNotRequireAnotherOpponentMove() async throws {
        let surface=Board(), batch=WindowBatch(surface:surface,wait:.zero)
        surface.computerGame=true
        surface.replyAt=2
        let first=try await batch.observe()
        let result=try await batch.apply([.press(34),.press(36)],snapshot:first.id)
        #expect(result.sample.chessTurn?.waiting == false)
        #expect(!batch.needsEvidence && batch.receipt=="e2 to e4 verified")
        #expect(surface.reads==2)
    }
    @Test func chessMoveStaysTogetherAndWaitsForAnOpponentEvenAtSlowPace() async {
        let surface=Board()
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:nil,external:false,vision:false)
        agent.setPace(.slower)
        agent.run("Play one move and wait for a reply") { input,_,_ in
            #expect(input.contains("source then destination"))
            switch agent.calls {
            case 1:
                #expect(input.contains("White Pawn, e2"))
                return #"{"actions":[{"type":"press","index":34},{"type":"press","index":36}]}"#
            case 2:
                #expect(input.contains("White Pawn, e4"))
                return #"{"actions":[{"type":"wait","text":"board change"}]}"#
            default:
                #expect(input.contains("Black Pawn, e5") && input.contains("board position changed"))
                return #"{"finish":"done","message":"e4 e5"}"#
            }
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==3)
        #expect(surface.events == ["observe","press 34","press 36","observe","observe","observe"])
    }

    @Test func clockPixelsCannotProveAMoveOrAllowRepeatingIt() async throws {
        let surface=Board(), batch=WindowBatch(surface:surface,wait:.zero)
        surface.moved=false
        surface.replyAt=100
        let first=try await batch.observe()
        for invalid:[WindowOperation] in [[.press(34)], [.press(34),.press(34)], [.press(34),.press(99)],
                                          [.press(34),.press(4001)], [.press(4001),.press(34)]] {
            await #expect(throws:WindowPlanError.invalid) {try await batch.apply(invalid,snapshot:first.id)}
        }
        #expect(surface.events==["observe"])
        let move:[WindowOperation]=[.press(34),.press(36)]
        let result=try await batch.apply(move,snapshot:first.id)
        let later=try await batch.apply([.wait("board change")],snapshot:result.id)
        #expect(batch.needsEvidence && batch.receipt.contains("still waiting"))
        #expect(batch.receipt.contains("no change observed"))
        await #expect(throws:WindowPlanError.noChange) {try await batch.apply(move,snapshot:later.id)}
        #expect(surface.events==["observe","press 34","press 36","observe","observe"])
    }

    @Test func oneRemainingActionCannotStartHalfAMove() async throws {
        let surface=Board(), batch=WindowBatch(surface:surface,limit:1)
        let first=try await batch.observe()
        await #expect(throws:WindowPlanError.limit) {
            try await batch.apply([.press(34),.press(36)],snapshot:first.id)
        }
        #expect(surface.events == ["observe"] && batch.completed == 0)
        try WindowPlan.check([.press(4001),.wait("Ready")])
        for invalid:[WindowOperation] in [[.press(4001),.press(4002)], [.scroll(4001,true)], [.set(4001,"entry")]] {
            #expect(throws:WindowPlanError.invalid) {try WindowPlan.check(invalid)}
        }
    }

    @Test func waitSuffixDoesNotPermitAnUnchangedPressToReplay() async throws {
        let surface=Surface(), batch=WindowBatch(surface:surface,wait:.zero)
        surface.ignore=true
        let initial=try await batch.observe()
        let next=try await batch.apply([.press(1)],snapshot:initial.id)
        await #expect(throws:WindowPlanError.noChange) {
            try await batch.apply([.press(1),.wait("later")],snapshot:next.id)
        }
        #expect(surface.actions==["press"])
    }

    @Test func redirectCutsOffTheRestOfAnAlreadyStartedBatch() async {
        let surface=Surface(), agent=job(surface)
        surface.onPress={agent.redirect("Read the score now")}
        agent.run("Increment and then write a name") { text,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"press","index":1},{"type":"set","index":3,"value":"obsolete"}]}"#
            }
            #expect(text.contains("Read the score now") && text.contains("Score 1"))
            return #"{"finish":"answer","message":"One"}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && agent.status=="One")
        #expect(surface.actions==["press"] && surface.value.isEmpty)
    }

    @Test(arguments:[1,9])
    func pauseInvalidatesOldRowsAndResumeObservesBeforePlanning(_ score:Int) async {
        let surface=Surface(),agent=job(surface)
        surface.onPress={agent.setPaused(true)}
        agent.run("Increment the score and update a name") { text,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"press","index":1},{"type":"set","index":3,"value":"old"}]}"#
            }
            #expect(text.contains("Score \(score)") && text.contains("Fresh observation"))
            return finish
        }
        for _ in 0..<50 where !agent.paused {try? await Task.sleep(for:.milliseconds(5))}
        #expect(agent.paused && surface.actions==["press"])
        surface.count=score
        surface.appendRows="\n[#5] AXStaticText \"Fresh observation\" (read)"
        agent.setPaused(false)
        await agent.waitUntilDone()
        #expect(agent.complete == (score==1))
        #expect(agent.calls==2 && surface.value.isEmpty && surface.actions==["press"])
    }

    @Test func partialGuidanceHoldsTheNextOperationWithoutDiscardingThePlan() async {
        let surface=Surface(),agent=job(surface)
        surface.onPress={agent.setSpeechHold(true)}
        agent.run("Increment, then label the result") { _,_,_ in
            if agent.calls==1 {
                return #"{"actions":[{"type":"press","index":1},{"type":"set","index":3,"value":"new"}]}"#
            }
            return finish
        }
        for _ in 0..<100 where surface.actions.isEmpty {try? await Task.sleep(for:.milliseconds(5))}
        #expect(surface.actions==["press"] && agent.active && agent.calls==1)
        agent.setSpeechHold(false)
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && surface.actions==["press","set"])
    }

    @Test func waitIgnoresMetadataAndCanBeInterrupted() async throws {
        let surface=Surface(),batch=WindowBatch(surface:surface)
        let view=try await batch.observe()
        for word in ["press","AXTextField","[#1]","value","(read)"] {
            #expect(!view.sample.matches(word))
        }
        #expect(view.sample.matches("score 0"))
        await #expect(throws:WindowPlanError.revised) {
            try await batch.apply([.wait("missing")],snapshot:view.id,valid:{surface.watched<2})
        }
        #expect(surface.watched==2)
    }

    @Test func aLateWindowChangeCanBeVerifiedWithoutReplayingAnAction() async throws {
        let surface=Surface(),batch=WindowBatch(surface:surface)
        surface.ignore=true
        let initial=try await batch.observe()
        _=try await batch.apply([.press(1)],snapshot:initial.id)
        #expect(batch.needsEvidence)
        surface.count=1
        let final=try await batch.observe()
        #expect(!batch.needsEvidence && final.sample.matches("Score 1"))
        #expect(surface.actions==["press"])
    }

    @Test func oneIntentReadsOnceAndVerifiesACompoundPlanLocally() async throws {
        let surface=Surface()
        let batch=WindowBatch(surface:surface)
        let first=try await batch.observe()
        let result=try await batch.apply([.set(3,"visitor"),.press(1),.wait("Score 1")],snapshot:first.id)
        #expect(surface.actions==["set","press"] && surface.watched==2)
        #expect(batch.receipt.contains("AX text found"))
        #expect(result.id != first.id)
        await #expect(throws:WindowPlanError.expired) {try await batch.apply([.press(1)],snapshot:first.id)}
        #expect(surface.count==1)
        batch.close()
        await #expect(throws:WindowPlanError.unknown) {try await batch.observe()}
    }

    @Test func anUnsupportedWindowOperationDoesNotSwitchToGlobalInput() async throws {
        let surface=Surface()
        let batch=WindowBatch(surface:surface)
        let first=try await batch.observe()
        await #expect(throws:WindowPlanError.unsupported) {
            try await batch.apply([.press(2),.press(1)],snapshot:first.id)
        }
        #expect(batch.current==nil && surface.actions.isEmpty)
        await #expect(throws:WindowPlanError.expired) {try await batch.apply([.press(1)],snapshot:first.id)}
    }

    @Test func malformedOrMixedAndUnboundedActionsCannotTouchTheWindow() throws {
        for line in [
            #"{"actions":[]}"#, #"{"actions":[{"type":"press","index":0}]}"#,
            #"{"actions":[{"type":"press","index":1.2}]}"#,
            #"{"actions":[{"type":"press","index":2,"pid":1}]}"#,
            #"{"actions":[{"type":"set","index":1,"value":"a\nb"}]}"#,
            #"{"actions":[{"type":"wait","text":"ready"},{"type":"press","index":1}]}"#,
            #"{"actions":[{"type":"hotkey","key":"cmd+w"}]}"#,
            #"{"actions":[{"type":"press","index":1}],"finish":"done","message":"ok"}"#,
            #"{"finish":"pass","message":"ok"}"#] {
            #expect(throws:WindowPlanError.invalid){try WindowPlan.parse(line)}
        }
        #expect(throws:WindowPlanError.invalid){try WindowPlan.check(Array(repeating:.press(1),count:9))}
    }

    @Test func staleCompletionsDontReplaceTheUsersNewGoal() async {
        let surface=Surface(),agent=job(surface)
        var prompts=[String]()
        agent.run("Increment") { text,_,_ in
            prompts.append(text)
            if prompts.count==1 {agent.redirect("Read the current score");return increase}
            return #"{"finish":"answer","message":"Zero."}"#
        }
        await agent.waitUntilDone()
        #expect(surface.actions.isEmpty && surface.closed)
        #expect(agent.complete && agent.calls==2 && prompts.last?.contains("Read the current score")==true)
        #expect(agent.request.isEmpty && agent.status=="Zero.")
    }

    @Test(arguments:[false,true])
    func redirectOrResumeReplansWhileCancelledPlannerIsStillSuspended(_ redirect:Bool) async throws {
        let surface=Surface(),agent=job(surface,deadline:.seconds(2))
        var late:CheckedContinuation<String,Never>?
        var returned=false
        defer {
            agent.stop()
            late?.resume(returning:increase)
        }
        agent.run("Increment") { text,_,_ in
            if agent.calls==1 {
                let stale=await withCheckedContinuation {late=$0}
                #expect(Task.isCancelled)
                returned=true
                return stale
            }
            #expect(text.contains("Score 7"))
            let goal=redirect ? "Read the current score":"Increment"
            #expect(text.hasPrefix("Goal "+WindowWorkspacePolicy.quoted(goal)+"\n"))
            // Let the cancelled proposal arrive while the replacement is pending.
            let reply=try #require(late)
            late=nil
            reply.resume(returning:increase)
            while !returned {try await Task.sleep(for:.milliseconds(5))}
            return #"{"finish":"answer","message":"Seven."}"#
        }
        for _ in 0..<100 where late==nil {try await Task.sleep(for:.milliseconds(5))}
        try #require(late != nil)
        surface.count=7
        if redirect {
            #expect(agent.redirect("Read the current score"))
        } else {
            agent.setPaused(true)
            agent.setPaused(false)
        }
        await agent.waitUntilDone()
        #expect(returned && agent.complete && agent.status=="Seven.")
        #expect(agent.calls==2 && agent.steps==1 && surface.actions.isEmpty && surface.closed)
    }

    @Test func localWaitDoesNotCostAnotherPlanningCall() async {
        let surface=Surface(),agent=job(surface)
        var calls=0
        agent.run("Increase the score by one") { text,_,image in
            calls+=1
            #expect(text.contains("Increase the score by one"))
            #expect(!image.isEmpty)
            if calls==1 {return #"{"actions":[{"type":"press","index":1},{"type":"wait","text":"Score 1"}]}"#}
            #expect(text.contains("Score 1") && text.contains("AX text found"))
            return finish
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==2 && agent.steps==2 && surface.count==1)
        #expect(surface.evidenceRequests==0)
    }

    @Test func textOnlyWindowNeverReceivesAPicture() async {
        let surface=Surface(),agent=job(surface,vision:false)
        agent.run("Read the score") {text,_,image in
            #expect(text.contains("No picture") && text.contains("Score 0"))
            #expect(image.isEmpty)
            return #"{"finish":"answer","message":"Zero."}"#
        }
        await agent.waitUntilDone()
        #expect(agent.complete && surface.actions.isEmpty)
    }

    @Test func plannerTimeoutAndStopCloseOnlyTheirOwnWindows() async {
        let one=Surface(),two=Surface()
        let slow=job(one,deadline:.milliseconds(80)),other=job(two)
        slow.run("Increment") {_,_,_ in try await Task.sleep(for:.seconds(4));return increase}
        other.run("Increment") {_,_,_ in other.stop();return increase}
        await other.waitUntilDone()
        #expect(!other.active && two.closed && two.actions.isEmpty)
        await slow.waitUntilDone()
        #expect(!slow.active && one.closed && one.actions.isEmpty)
        #expect(slow.status.contains("time limit"))
    }

    @Test func terminalBoardDoesNotWaitForAnImpossibleReply() async {
        let board=Board()
        board.computerGame=true
        board.terminalAt=2
        board.replyAt=Int.max
        let agent=WindowAgent(target:target,surface:board,provider:"Fixture",profileID:nil,external:false,
                              deadline:.seconds(1))
        agent.run("Play a move") { _,_,_ in
            if agent.calls==1 {return #"{"actions":[{"type":"press","index":34},{"type":"press","index":36}]}"#}
            Issue.record("The final board must not go back to the planner")
            return self.finish
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.status=="White won." && agent.verifiedMoves==1)
        #expect(board.reads==2 && agent.calls==1)
    }

    @Test func slowPaceRetainsTheVerificationWaitForOneMutation() async {
        let surface=Surface(),agent=job(surface)
        agent.setPace(.slower)
        agent.run("Increment and check the result") { text,_,_ in
            if agent.calls==1 {return #"{"actions":[{"type":"press","index":1},{"type":"wait","text":"Score 1"}]}"#}
            #expect(text.contains("AX text found"))
            return self.finish
        }
        await agent.waitUntilDone()
        #expect(agent.complete && surface.actions==["press"])
    }

    @Test func terminalStateReleasesQueueWhileCancelledPlannerIsStillUnwinding() async throws {
        let surface=Surface(),agent=job(surface)
        var reply:CheckedContinuation<String,Never>?
        var returned=false
        agent.run("Increment") { _,_,_ in
            let late=await withCheckedContinuation {reply=$0}
            returned=true
            return late
        }
        var released=0
        let first=Task {await agent.waitUntilDone();released+=1}
        let second=Task {await agent.waitUntilDone();released+=1}
        for _ in 0..<100 where reply==nil {try await Task.sleep(for:.milliseconds(5))}
        let late=try #require(reply)
        agent.stop()
        for _ in 0..<30 where released<2 {try? await Task.sleep(for:.milliseconds(5))}
        #expect(released==2 && surface.closed && !agent.active && !returned)
        late.resume(returning:increase)
        await first.value
        await second.value
        for _ in 0..<50 where !returned {try? await Task.sleep(for:.milliseconds(5))}
        #expect(returned && agent.status=="Stopped" && surface.actions.isEmpty)
    }

    @Test func exactPressRechecksALatePaintWithoutReissuingInput() async {
        let surface=Surface()
        surface.ignore=true
        surface.onFrame={ [weak surface] in if surface?.watched==3 {surface?.count=1} }
        let agent=WindowAgent(target:target,surface:surface,provider:"Local",profileID:AgentProfile.onDevice.id,external:false)
        agent.run("Press Increment") { text,_,_ in try #require(try LocalWindowPlanner(text).directButtonPlan()) }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==0 && surface.actions==["press"] && surface.watched==3)
    }

    @Test func resumingDuringAnAcknowledgedPressNeverDeliversItAgain() async {
        let surface=Surface()
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:AgentProfile.onDevice.id,
                              external:false,limit:3,deadline:.seconds(2))
        surface.onPress={ [weak agent] in agent?.setPaused(true) }
        agent.run("Press Increment") { text,_,_ in
            try LocalWindowPlanner(text).resolve("A")
        }
        for _ in 0..<100 where !agent.paused {try? await Task.sleep(for:.milliseconds(5))}
        #expect(agent.paused && surface.count==1)
        surface.onPress=nil
        agent.setPaused(false)
        await agent.waitUntilDone()
        #expect(surface.actions==["press"] && agent.calls==0)
        #expect(!agent.complete && agent.status==WindowWorkspace.Failure.uncertain.errorDescription)
    }

    @Test func verifiedSequenceStopsAtTheLastRequestedPress() async {
        for ignored in [false,true] {
            let surface=Surface()
            surface.onPress={if ignored {surface.ignore=true}}
            let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:AgentProfile.onDevice.id,
                                  external:false,limit:4)
            agent.run("Press Increment then Increment") { text,_,_ in
                try LocalWindowPlanner(text).resolve("A")
            }
            await agent.waitUntilDone()
            #expect(agent.complete == !ignored)
            #expect(surface.actions==["press","press"])
            #expect(surface.count==(ignored ? 1:2))
            #expect(agent.calls==2)
            #expect(surface.evidenceRequests==0)
            surface.onPress=nil
        }
    }

    @Test func automaticAddressIsNotAControlLabelOrTypedContent() async throws {
        for (goal,expected) in [("Press Increment in Scratch","Press Increment"),
                                ("Inside Scratch, Press Increment","Press Increment"),
                                ("Set Name to Blue  Sky in Scratch in the background","Set Name to Blue  Sky"),
                                ("In Scratch, what is the score?","what is the score?")] {
            let surface=Surface()
            let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",profileID:AgentProfile.onDevice.id,
                                  external:false,automatic:true,limit:3)
            agent.run(goal) { text,_,_ in
                #expect(agent.request==goal)
                #expect(text.hasPrefix("Goal "+WindowWorkspacePolicy.quoted(expected)+"\n"))
                let view=try LocalWindowPlanner(text)
                if expected.hasPrefix("what") {
                    #expect(!view.input.contains("Actions:"))
                    return try view.resolve("Zero")
                }
                if expected.hasPrefix("Set") {return try view.resolve(surface.value.isEmpty ? "B":"DONE")}
                return try #require(try view.directButtonPlan())
            }
            await agent.waitUntilDone()
            #expect(agent.complete)
            if expected.hasPrefix("Press") {#expect(agent.calls==0 && surface.actions==["press"])}
            if expected.hasPrefix("Set") {#expect(surface.value=="Blue  Sky" && surface.actions==["set"])}
            if expected.hasPrefix("what") {#expect(surface.actions.isEmpty && agent.conclusion == .answer)}
        }
    }

    @Test func scopedGoalPreservesLiteralTextAndIgnoresDocumentTitles() {
        let folder=WindowWorkspace.Choice(id:61,pid:55,name:"Scratch · Inbox")
        for goal in ["Press Increment in Inbox","Press Increment in Scratchpad",
                     "Set Name to \"Made in Scratch\"","Set Name to “In the background”",
                     "Set Name to Black in Scratch and wait","Press the button in Scratch if visible"] {
            #expect(WindowDispatch.scopedGoal(goal,for:folder)==goal)
        }
        #expect(WindowDispatch.scopedGoal("In Scratch, Set Name to \"Made in Scratch\"",for:folder)
                == "Set Name to \"Made in Scratch\"")
    }

    @Test(arguments:["hosted","compatible","blank"])
    func blankAfterActionReadsThePinnedWindowOnceWithoutReplaying(_ source:String) async {
        let surface=Surface(),agent=job(surface)
        var reads=0
        agent.run("Increase the score by one") { text,_,image in
            switch agent.calls {
            case 1:return increase
            case 2:
                reads=surface.watched
                surface.addOCR=true
                if source=="hosted" {throw ComposerFailure.noOutput}
                if source=="compatible" {throw CompatibleEndpoint.Failure.noOutput}
                return " \n"
            default:
                #expect(surface.watched==reads+1 && text.contains("Newly read"))
                #expect(text.contains("Do not repeat") && text.contains("Score 1"))
                #expect(!image.isEmpty)
                return finish
            }
        }
        await agent.waitUntilDone()
        #expect(agent.complete && agent.calls==3 && agent.steps==2)
        #expect(surface.actions==["press"] && surface.count==1)
    }

    @Test(arguments:["repeat","renumbered","silent","unverified","distinct","laterBlank"])
    func blankRecoveryCannotRepeatOrInventProgress(_ reply:String) async {
        let surface=Surface(),agent=job(surface,vision:false)
        surface.ignore=reply=="unverified"
        if reply=="renumbered" {surface.incrementHash=71}
        agent.run("Increment and set Name to Pat") { _,_,image in
            #expect(image.isEmpty)
            if agent.calls==1 {return increase}
            if agent.calls==2 {
                if reply=="renumbered" {surface.incrementRow=5}
                throw CompatibleEndpoint.Failure.noOutput
            }
            if reply=="silent" {throw CompatibleEndpoint.Failure.noOutput}
            if reply=="repeat" {return increase}
            if reply=="renumbered" {return #"{"actions":[{"type":"press","index":5}]}"#}
            if reply=="distinct" || reply=="laterBlank",agent.calls==3 {
                return #"{"actions":[{"type":"set","index":3,"value":"Pat"}]}"#
            }
            if reply=="laterBlank" {throw ComposerFailure.noOutput}
            return finish
        }
        await agent.waitUntilDone()
        if reply=="distinct" || reply=="laterBlank" {
            #expect(agent.complete == (reply=="distinct"))
            #expect(agent.calls==4 && surface.actions==["press","set"])
        } else {
            #expect(!agent.complete && agent.calls==3 && surface.actions==["press"])
        }
    }

    @Test func stopDuringBlankRecoveryCannotDispatchAnotherPlan() async {
        let surface=Surface(),agent=job(surface)
        agent.run("Increment") { _,_,_ in
            if agent.calls==1 {return increase}
            surface.onFrame={ [weak agent] in agent?.stop() }
            throw ComposerFailure.noOutput
        }
        await agent.waitUntilDone()
        #expect(agent.status=="Stopped" && !agent.complete && agent.calls==2)
        #expect(surface.actions==["press"] && surface.closed)
    }

    @Test(arguments:["first","codex","refused","wait"])
    func blankRecoveryRequiresAnEligiblePriorAction(_ scenario:String) async {
        let surface=Surface()
        let agent=WindowAgent(target:target,surface:surface,provider:"Fixture",
                              profileID:scenario=="codex" ? AgentProfile.codex.id:nil,external:false)
        agent.run("Increase the score by one") { _,_,_ in
            if agent.calls==1,scenario != "first" {
                return scenario=="wait" ? #"{"actions":[{"type":"wait","text":"Score 0"}]}"# : increase
            }
            if scenario=="refused" {throw ComposerFailure.refused}
            throw ComposerFailure.noOutput
        }
        await agent.waitUntilDone()
        #expect(!agent.complete && agent.calls==(scenario=="first" ? 1:2))
        #expect(surface.actions.count==(["first","wait"].contains(scenario) ? 0:1))
    }

    @Test func malformedReplyRetriedOnceBeforeDispatch() async {
        let surface=Surface(),agent=job(surface)
        agent.run("Increment") {_,_,_ in "not JSON"}
        await agent.waitUntilDone()
        #expect(agent.calls==2 && agent.steps==0 && !agent.complete && surface.actions.isEmpty)
    }

    @Test func unchangedResultsCannotBeReplayedOrClaimedSuccessful() async {
        for second in [increase,finish] {
            let surface=Surface(),agent=job(surface)
            surface.ignore=true
            var calls=0
            agent.run("Increment") {_,_,_ in calls+=1;return calls==1 ? increase:second}
            await agent.waitUntilDone()
            #expect(!agent.complete && surface.actions.count==1)
            #expect(agent.calls<=3 && agent.status.contains("changed"))
        }
    }
}
#endif
