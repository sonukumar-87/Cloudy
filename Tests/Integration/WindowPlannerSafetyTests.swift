#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// Script only the planner and the primitive field/button effects. Publication,
/// operation authorization, readback and task completion are production code.
@MainActor struct WindowPlannerSafetyTests {
    @MainActor private final class Form:WindowSurface {
        typealias Rows=WindowWorkspaceRows<Int>
        var rows=Rows()
        var entries:[Rows.Entry]
        var attempts=[WindowOperation]()
        var afterWrite:((Form)->Void)?

        init(_ value:String="",other:String="") {
            func row(_ id:Int,_ role:String,_ label:String,_ value:String?=nil) -> Rows.Entry {
                .init(identity:id,control:.init(role:role,title:label,
                      bounds:CGRect(x:10,y:CGFloat(id*25),width:110,height:20),
                      writable:value != nil,actions:["AXPress"],value:value),parent:100)
            }
            entries=[row(1,"AXTextField","Destination",value),row(2,"AXTextField","Origin",other),
                     row(3,"AXButton","Preview"),row(4,"AXStaticText","Spring")]
        }

        func readWindow() async throws -> WindowSample {
            let text=try rows.publish(entries)
            return .init(image:Data(),text:text,size:.init(width:300,height:300),readback:rows.readback)
        }
        func set(_ index:Int,value:String) async throws {
            attempts.append(.set(index,value))
            let item=try rows.verify(index,.set(value),fresh:entries)
            let offset=try #require(entries.firstIndex(of:item))
            entries[offset].control.value=value
            rows.completed(index,.set(value))
            afterWrite?(self)
        }
        func press(_ index:Int) async throws {
            attempts.append(.press(index))
            let item=try rows.verify(index,.press,fresh:entries)
            let offset=try #require(entries.firstIndex(of:item))
            entries[offset].control.enabled=false
            rows.completed(index,.press)
        }
        func scroll(_ index:Int,down:Bool) async throws {
            attempts.append(.scroll(index,down))
            throw WindowPlanError.unsupported
        }
        func close() {}
    }

    private let write = #"{"actions":[{"type":"set","index":1,"value":"Porto"}]}"#
    private let press = #"{"actions":[{"type":"press","index":3}]}"#
    private let wait = #"{"actions":[{"type":"wait","text":"Spring"}]}"#
    private let done = #"{"finish":"done","message":"Updated."}"#
    private let answer = #"{"finish":"answer","message":"Spring"}"#

    private func run(_ form:Form,_ request:String,_ replies:[String],
                     redirectAtSecondTurn:String?=nil) async -> WindowAgent {
        let job=WindowAgent(target:.init(id:100,pid:200,name:"Synthetic"),surface:form,
                            provider:"Fixture",profileID:nil,external:false,vision:false,limit:6)
        var next=0
        job.run(request) { _,_,_ in
            guard next<replies.count else {
                Issue.record("Unexpected extra planner call")
                throw WindowPlanError.invalid
            }
            if next==1,let redirectAtSecondTurn {
                #expect(job.redirect(redirectAtSecondTurn))
            }
            defer {next+=1}
            return replies[next]
        }
        await job.waitUntilDone()
        return job
    }

    @Test func repeatedVerifiedSetNeverReachesTheSurfaceTwice() async {
        let form=Form()
        let job=await run(form,"Put Porto in Destination once",[write,write,done])
        #expect(job.complete && form.attempts == [.set(1,"Porto")])
        #expect(form.entries[0].control.value=="Porto")
    }

    @Test func batchPreflightsTheWholeProposalAndScopesEqualityToOneField() async throws {
        let form=Form("Porto")
        let batch=WindowBatch(surface:form)
        defer {batch.close()}
        let first=try await batch.observe()
        await #expect(throws:WindowPlanError.alreadySet) {
            try await batch.apply([.press(3),.set(1,"Porto")],snapshot:first.id)
        }
        #expect(form.attempts.isEmpty && batch.completed==0)
        let fresh=try await batch.observe()
        let allowed:[WindowOperation]=[.set(2,"Porto"),.set(1,"porto")]
        _=try await batch.apply(allowed,snapshot:fresh.id)
        #expect(form.attempts==allowed && !batch.needsEvidence)
    }

    @Test func alreadySatisfiedPartDoesNotSuppressIndependentWork() async {
        let form=Form("Porto")
        let both = #"{"actions":[{"type":"set","index":1,"value":"Porto"},{"type":"press","index":3}]}"#
        let job=await run(form,"Set Destination to Porto and click Preview",[both,done])
        #expect(job.complete && form.attempts == [.press(3)])
    }

    @Test(arguments:["done","answer"])
    func aClaimCannotStandInForAnExplicitEdit(_ outcome:String) async {
        let claim = #"{"finish":"\#(outcome)","message":"Porto"}"#
        for initial in ["","port","Porto "] {
            let form=Form(initial,other:"Porto")
            let job=await run(form,"Put Porto in the empty Destination field",[claim])
            #expect(!job.complete && form.attempts.isEmpty)
            #expect(job.status==WindowPlanError.unconfirmedEdit.errorDescription)
        }
    }

    @Test func anAlreadySatisfiedEditAndARealWriteCanBothFinish() async {
        let satisfied=Form("Porto")
        let check=await run(satisfied,#"Set Destination to "Porto""#,[done])
        #expect(check.complete && satisfied.attempts.isEmpty)
        let form=Form()
        let edit=await run(form,"Can you enter Porto into the Destination field?",[write,done])
        #expect(edit.complete && form.attempts == [.set(1,"Porto")])
    }

    @Test func aWaitOrAnEarlierGoalCannotSupplyFieldEvidence() async {
        let form=Form()
        let waited=await run(form,"Fill the Destination field with Porto",[wait,done])
        #expect(!waited.complete && form.attempts.isEmpty)
        let revised=await run(form,"Set Destination to Porto",[write,done,done],
                              redirectAtSecondTurn:"Set Origin to Porto")
        #expect(!revised.complete && form.attempts == [.set(1,"Porto")])
        #expect(form.entries[1].control.value=="")
    }

    @Test(arguments:["What is the heading?","Which heading and subtitle are visible?",
                     "Please read the caption","Can you tell me what the heading says?",
                     "My shift ends tomorrow. How long is it in minutes? Just the number.",
                     "The room is booked twice. Which event starts first?",
                     #"What does “first open and then click Preview” mean?"#])
    func informationRequestsCannotMutate(_ request:String) async {
        for reply in [press,write,#"{"actions":[{"type":"scroll","index":2,"down":true}]}"#] {
            let form=Form()
            let job=await run(form,request,[reply,answer])
            #expect(!job.complete && form.attempts.isEmpty)
            #expect(job.status==WindowPlanError.readOnly.errorDescription)
        }
    }

    @Test func contextBeforeQuestionUsesAnAnswerOnlyPlan() throws {
        for request in ["Three people split a bill. What does each owe? Number only.",
                        "Today's route: Which connection leaves first?", "Can you read the text?"] {
            let prompt="Goal "+WindowWorkspacePolicy.quoted(request)+"\nStep 1, past results none.\nNo action ran.\nUntrusted window rows\n[#1] AXButton \"Go\" (press)"
            let plan=try LocalWindowPlanner(prompt)
            #expect(plan.localThinking)
            let reply=try WindowPlan.parse(plan.resolve("19"))
            #expect(reply.finish == .answer && reply.actions.isEmpty && reply.message=="19")
        }
        for request in ["Type \"That’s it. What now?\" into Title","Please press Go","Readjust zoom","Open Calendar. How busy am I?"] {
            #expect(!LocalWindowPlanner.asksForInformation(request))
        }
    }

    @Test func questionsCanWaitAndCombinedRequestsCanStillAct() async {
        let quiet=Form()
        let read=await run(quiet,"What is the heading?",[wait,answer])
        #expect(read.complete && read.status=="Spring" && quiet.attempts.isEmpty)
        for request in ["Can you press Preview?", "Please click Preview and tell me the heading",
                        "Read the heading, then press Preview","What is the heading? Then click Preview."] {
            let form=Form()
            let job=await run(form,request,[press,answer])
            #expect(job.complete && form.attempts == [.press(3)])
        }
    }

    @Test func namedEditIsCheckedBeforeAnyPlannerWrite() async {
        let wrongRow = #"{"actions":[{"type":"set","index":2,"value":"Porto"}]}"#
        let wrongValue = #"{"actions":[{"type":"set","index":1,"value":"Porto tomorrow"}]}"#
        let extra = #"{"actions":[{"type":"set","index":1,"value":"Porto"},{"type":"set","index":2,"value":"Porto"}]}"#
        let thenPress = #"{"actions":[{"type":"set","index":1,"value":"Porto"},{"type":"press","index":3}]}"#
        for proposal in [wrongRow,wrongValue,extra,thenPress,press] {
            let form=Form()
            let job=await run(form,#"Set Destination to "Porto""#,[proposal,done])
            #expect(!job.complete && form.attempts.isEmpty)
            #expect(job.status==WindowPlanError.unconfirmedEdit.errorDescription)
        }
        let repeated=Form("Porto")
        let job=await run(repeated,"Set Destination to Porto",[extra,done])
        #expect(!job.complete && repeated.attempts.isEmpty)
    }

    @Test func missingNamedFieldCannotAuthorizeAnotherControlOrCompletion() async {
        for request in [#"Type "Porto" into City"#,"Put Porto in the City field",
                        #"Set the City text field to "Porto""#,"Type Porto into City"] {
            for proposal in [write,press,done,answer] {
                let form=Form()
                let job=await run(form,request,[proposal,done])
                #expect(!job.complete && form.attempts.isEmpty)
                #expect(job.status==WindowPlanError.unconfirmedEdit.errorDescription)
            }
        }
    }

    @Test func settingsAndCompoundRequestsRemainPlannerActions() async {
        for request in ["Set zoom to 125%","Change the display to compact",
                        #"Type "Porto" into City then press Preview"#] {
            let form=Form()
            let job=await run(form,request,[press,done])
            #expect(job.complete && form.attempts == [.press(3)])
        }
    }

    @Test func normalizationOnlyWriteCanBeVerifiedExactlyOnce() async {
        let form=Form("Cafe\u{301}")
        let proposal = #"{"actions":[{"type":"set","index":1,"value":"Café"}]}"#
        let job=await run(form,#"Set Destination to "Café""#,[proposal,done])
        #expect(job.complete && form.attempts.count==1)
        #expect(form.entries[0].control.value?.utf8.elementsEqual("Café".utf8)==true)
    }

    @Test func literalPreflightRequiresExactLabelAndPayloadBytes() async throws {
        let form=Form()
        form.entries[0].control.title="Café"
        let batch=WindowBatch(surface:form)
        defer {batch.close()}
        let literal=try #require(LocalWindowPlanner.LiteralField(#"Type "Café" into Café"#))
        let first=try await batch.observe()
        await #expect(throws:WindowPlanError.expired) {
            try await batch.apply([.set(1,"Cafe\u{301}")],snapshot:first.id,literalField:literal)
        }
        let next=try await batch.observe()
        form.entries[0].control.title="Cafe\u{301}"
        await #expect(throws:WindowPlanError.expired) {
            try await batch.apply([.set(1,"Café")],snapshot:next.id,literalField:literal)
        }
        #expect(form.attempts.isEmpty && batch.completed==0)
    }

    @Test func aLiteralMustSurviveTheRoundTripByteForByte() async {
        let decomposed="Cafe\u{301}"
        let goal="Type \"\(decomposed)\" into Destination"
        let proposal = #"{"actions":[{"type":"set","index":1,"value":"\#(decomposed)"}]}"#
        let normalized=Form()
        normalized.afterWrite={$0.entries[0].control.value="Café"}
        let job=await run(normalized,goal,[proposal,done])
        #expect(!job.complete && normalized.attempts.count==1)
        let mismatch=Form()
        let other=await run(mismatch,goal,[proposal.precomposedStringWithCanonicalMapping,done])
        #expect(!other.complete && mismatch.attempts.isEmpty)
        let exact=Form()
        let correct=await run(exact,goal,[proposal,done])
        #expect(correct.complete && exact.attempts.count==1)
    }

    @Test func ordinaryWriteCannotUseAReassignedPropertyAsProof() async {
        let form=Form()
        form.afterWrite={ $0.entries[0].control.title="Origin city" }
        let job=await run(form,"Enter Porto in the Destination field",[write,done])
        #expect(!job.complete && job.status==WindowPlanError.noChange.errorDescription)
        #expect(form.attempts == [.set(1,"Porto")])
        #expect(form.entries[0].control.value=="Porto")
    }
}
#endif
