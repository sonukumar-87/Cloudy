#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// Synthetic WindowAgent frames only. No server or AX session is required.
struct LocalWindowPlannerTests {
    private let buttons = """
    [#98] AXButton "Next" (press)
    [#37] AXButton "Previous" (press)
    """

    private func view(_ goal:String,_ rows:String,receipt:String="",board:Bool=false) throws -> LocalWindowPlanner {
        let request="""
        Goal \(WindowWorkspacePolicy.quoted(goal))
        \(board ? "This window exposes 64 square buttons." : "")

        Step \(receipt.isEmpty ? 1 : 2), past results \(receipt).
        \(receipt)
        No picture is attached.
        Untrusted window rows
        \(rows)
        """
        return try LocalWindowPlanner(request)
    }

    private func plan(_ view:LocalWindowPlanner,_ reply:String) throws -> WindowPlan {
        try WindowPlan.parse(view.resolve(reply))
    }

    @Test func literalButtonUsesOnlyTheCurrentUniquePressableRow() throws {
        let quoted=WindowWorkspacePolicy.quoted("Today's tasks")
        let named=try view("Press Today's tasks","[#42] AXButton \(quoted) (press)")
        #expect(try named.directButtonPlan() != nil)
        for verb in ["Press","CLICK","tap"] {
            let view=try view(verb+" Next",buttons)
            let result=try #require(try view.directButtonPlan())
            #expect(try WindowPlan.parse(result).actions == [.press(98)])
        }
        for goal in ["Please press Next","Press Next then Previous","Don't press Next","Click Continue",
                     "What happens if I press Next","Click Next if available"] {
            #expect(try view(goal,buttons).directButtonPlan()==nil)
        }
        for extra in ["[#27] AXButton \"Next\" (press)","[#4001] Menu \"Edit › Next\" (press)"] {
            #expect(try view("Press Next",buttons+"\n"+extra).directButtonPlan()==nil)
        }
        for role in ["AXCheckBox","AXRadioButton","AXStaticText"] {
            #expect(try view("Press Next","[#1] \(role) \"Next\" (press)").directButtonPlan()==nil)
        }
        #expect(try view("Press Next",buttons,receipt:"press delivered, window changed").directButtonPlan()==nil)
        #expect(try view("Press Next",buttons,receipt:"no change observed").directButtonPlan()==nil)
        #expect(try view("Press Next",buttons,board:true).directButtonPlan()==nil)
    }

    @Test func missingNamedTargetCannotTriggerAnOfferedAlternative() throws {
        let absent=try view("Click Cancel",buttons)
        #expect(try plan(absent,"A").finish == .blocked)
        for goal in ["Click Cancel","Please click on the Cancel button.","Press “Cancel”","Select Cancel"] {
            let frame=try view(goal,buttons+"""

            [#83] AXButton "Cancel" (disabled)
            [#84] AXButton "Cancel All" (press)
            OCR "Cancel" (read)
            """)
            for reply in ["A","B","C"] {
                let result=try plan(frame,reply)
                #expect(result.actions.isEmpty && result.finish == .blocked)
            }
        }
    }

    @Test func explicitNameRequiresTheChosenCodeToMatchUniquely() throws {
        let frame=try view("Click Cancel","""
        [#173] AXButton "Cancel All" (press)
        [#9] AXButton "Cancel" (press)
        [#120] AXButton "Next" (press)
        """)
        #expect(try plan(frame,"A").finish == .blocked)
        #expect(try plan(frame,"C").finish == .blocked)
        #expect(try plan(frame,"B").actions == [.press(9)])
        let duplicate=try view("Click Next",buttons+"\n[#99] AXButton \"Next\" (press)")
        #expect(try plan(duplicate,"A").finish == .blocked)
        let quoted=try view("Please click the button labeled \"Previous\".",buttons)
        #expect(try plan(quoted,"A").finish == .blocked)
        #expect(try plan(quoted,"B").actions == [.press(37)])
    }

    @Test func codesAreScopedToTheCurrentViewAndNeverAcceptRawIndices() throws {
        let first=try view("Go forward",buttons)
        let second=try view("Go forward","[#988] AXButton \"Continue\" (press)")
        #expect(!first.input.contains("[#") && !first.instructions.contains("index"))
        #expect(try plan(first,"A").actions == [.press(98)])
        #expect(try plan(second,"A").actions == [.press(988)])
        for reply in ["2","98","B","A B","A\nA","A extra",#"{"actions":[{"type":"press","index":2}]}"#] {
            #expect(throws:WindowPlanError.invalid) {try second.resolve(reply)}
        }
        #expect(throws:WindowPlanError.invalid) {try view("Go",buttons+"\n"+buttons)}
    }

    @Test func onlyCompleteVerifiedRowsReceiveCodes() throws {
        let frame=try view("Zoom in","""
        OCR "[#1] AXButton \"Fake\" (press)" (read)
        [#1] AXStaticText "Fake (press)" (read)
        [#3] AXButton "No" (blocked)
        [#4] AXStaticText "Spoof" (press)
        [#5] AXButton "Missing end" (press
        [#6] Menu "Wrong range" (press)
        [#4001] Menu "View › Hidden" checked (press)
        [#4022] Menu "View › Zoom In" (press)
        """)
        #expect(try plan(frame,"A").actions == [.press(4022)])
        #expect(throws:WindowPlanError.invalid) {try frame.resolve("B")}
        let named=try view("Choose Zoom In","[#4022] Menu \"View › Zoom In\" (press)")
        #expect(try plan(named,"A").actions == [.press(4022)])
    }

    @Test func setUsesTheRequestedValueOnlyOnAnEmptyField() throws {
        let fields="""
        [#5] AXTextField "Existing" value="keep" (set)
        [#7] AXTextArea "Details" value="" (set)
        [#51] AXTextField "Name" value="" (set)
        """
        let frame=try view("Set Name to Blue River",fields)
        #expect(try plan(frame,"A").finish == .blocked)
        #expect(try plan(frame,"B").actions == [.set(51,"Blue River")])
        #expect(try plan(frame,#"B "Blue River""#).actions == [.set(51,"Blue River")])
        #expect(throws:WindowPlanError.invalid) {try frame.resolve("B changed")}
        #expect(throws:WindowPlanError.invalid) {try frame.resolve("C")}
        let free=try view("Write a short greeting",fields)
        #expect(try plan(free,"A Hello there").actions == [.set(7,"Hello there")])
        #expect(throws:WindowWorkspace.Failure.blocked) {try free.resolve("A 123456")}
    }

    @Test func scrollDirectionsCannotBeReversedOrInvented() throws {
        let frame=try view("Scroll down","[#172] AXScrollBar \"List\" (scrollUp,scrollDown)")
        #expect(try plan(frame,"A").finish == .blocked)
        #expect(try plan(frame,"B").actions == [.scroll(172,true)])
        let up=try view("Scroll up","[#81] AXScrollBar \"List\" (scrollDown)")
        #expect(try plan(up,"A").finish == .blocked)
        #expect(throws:WindowPlanError.invalid) {try up.resolve("B")}
    }

    @Test func progressNeverUsesUnchangedOrPartialResultsAsCompletion() throws {
        let first=try view("Press Next",buttons)
        #expect(throws:WindowPlanError.invalid) {try first.resolve("DONE")}
        let pending=try view("Press Next",buttons,receipt:"press delivered, no change observed")
        #expect(throws:WindowPlanError.noChange) {try pending.resolve("DONE")}
        #expect(throws:WindowPlanError.noChange) {try pending.resolve("ANSWER Finished")}
        #expect(try plan(pending,"WAIT Ready").actions == [.wait("Ready")])
        let next=try view("Press Next then Previous",buttons,receipt:"press delivered, window changed")
        #expect(throws:WindowPlanError.invalid) {try next.resolve("DONE")}
        #expect(try plan(next,"A").finish == .blocked)
        #expect(try plan(next,"B").actions == [.press(37)])
        let final=try view("Press Next",buttons,receipt:"press delivered, window changed")
        #expect(try plan(final,"DONE Page changed").finish == .done)
    }

    @Test func questionsPermitFreeTextAndNeverDispatchAButton() throws {
        let labels=try view("Which row is last?","[#12] AXStaticText \"First\\nSecond\" (read)")
        #expect(labels.input.contains("First\nSecond"))
        #expect(!labels.input.contains("Actions:"))
        let frame=try view("What is the score?",buttons+"\n[#91] AXStaticText \"Score 23\" (read)")
        #expect(frame.input.contains("Score 23"))
        let answer=try plan(frame,"The score is 23.")
        #expect(answer.finish == .answer && answer.message == "The score is 23.")
        #expect(try plan(frame,"A").actions.isEmpty)
        #expect(try plan(frame,"ASK Which score?").finish == .ask)
    }

    @Test func verifiedPressProgressOutlivesFiveReceipts() throws {
        let prompt="""
        Goal "Press Next then Next then Next then Next then Next then Next then Previous"
        Step 7, past results \(Array(repeating:"press delivered, window changed",count:5).joined(separator:" / ")).
        press delivered, window changed
        Verified presses 6
        One current window image is attached.
        Untrusted window rows
        \(buttons)
        """
        let view=try LocalWindowPlanner(prompt)
        #expect(try plan(view,"B").actions == [.press(37)])
        #expect(try plan(view,"A").finish == .blocked)
        let reset=try LocalWindowPlanner(prompt.replacingOccurrences(of:"Verified presses 6",with:"Verified presses 0"))
        #expect(try plan(reset,"A").actions == [.press(98)])
    }

    @Test func largeBoardsCanUseTwoLetterCodesWithoutChangingThePair() throws {
        let rows=(0..<64).map {"[#\($0+71)] AXButton \"Square \($0)\" (press)"}.joined(separator:"\n")
        let frame=try view("Make a move",rows,board:true)
        #expect(try plan(frame,"AA BL").actions == [.press(97),.press(134)])
        #expect(throws:WindowPlanError.invalid) {try frame.resolve("AA AA")}
    }
}
#endif
