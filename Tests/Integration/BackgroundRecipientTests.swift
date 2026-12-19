#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct BackgroundRecipientTests {
    private typealias Choice = WindowWorkspace.Choice
    private let notes = Choice(id: 11, pid: 41, name: "Notes · Draft", bundle: "com.apple.Notes")
    private let calendar = Choice(id: 12, pid: 42, name: "Calendar · Notes")
    private let chrome = Choice(id: 13, pid: 43, name: "Google Chrome · Calendar", bundle: "com.google.Chrome")

    @Test(arguments: [
        "Open Notes and type \"Calendar\" in the background",
        "Launch the Notes app and then type Calendar while I work",
        "Open up Notes, type “Calendar in Chrome” without taking over",
        "Open Notes and type: Calendar in the background",
        "Please start Notes then type Calendar in the background",
        "Just open Notes and type Calendar in the background"
    ])
    func typingPayloadCannotReplaceTheLaunchTarget(_ goal: String) throws {
        let request = try #require(WindowDispatch(goal))
        #expect(request.terms == SpokenInstruction(goal).body)
        var inspected = [Choice]()
        #expect(throws: WindowDispatch.Failure.missing) {
            try request.choose([calendar, chrome]) { inspected.append($0); return true }
        }
        #expect(inspected.isEmpty)
        #expect(try request.choose([calendar, notes, chrome]) == notes)
    }

    @Test func explicitLaunchRequiresOneExactDocumentAndKeepsThePayload() throws {
        let command = "Could you open Project Notes and type Made  in Project Notes"
        let goal = command + " in the background"
        let request = try #require(WindowDispatch(goal))
        let one = Choice(id: 21, pid: 50, name: "Project Notes · First")
        let two = Choice(id: 22, pid: 50, name: "Project Notes · Second")
        #expect(throws: WindowDispatch.Failure.missing) { try request.choose([notes]) }
        #expect(throws: WindowDispatch.Failure.choose) { try request.choose([one, two]) }
        #expect(try request.choose([notes, one, two], isDocument: { $0 != one }) == two)
        #expect(WindowDispatch.scopedGoal(goal, for: two) == command)
    }

    @Test func typeAsANounKeepsTheExplicitWindowQualifier() throws {
        let command = "Open file type settings"
        let goal = command + " in Preview in the background"
        let request = try #require(WindowDispatch(goal))
        let file = Choice(id: 23, pid: 52, name: "File")
        let preview = Choice(id: 24, pid: 53, name: "Preview")
        #expect(throws: WindowDispatch.Failure.missing) { try request.choose([file]) }
        #expect(try request.choose([preview]) == preview)
        #expect(WindowDispatch.scopedGoal(goal, for: preview) == command)
    }

    @Test func quotedTextDoesNotNameAWindowOrChangeTheRequestedMode() throws {
        #expect(WindowDispatch("Type “work in the background today”") == nil)
        let command = "Find “Calendar  in Chrome”"
        let goal = command + " in Notes while I work"
        let request = try #require(WindowDispatch(goal))
        #expect(try request.choose([calendar, chrome, notes]) == notes)
        #expect(WindowDispatch.scopedGoal(goal, for: notes) == command)
        let automatic = try #require(WindowDispatch(command + " in Notes", automatic: true))
        let apps: [(pid: pid_t, name: String)] = [(41, "Notes"), (42, "Calendar"), (43, "Google Chrome")]
        #expect(automatic.independent(in: apps, front: 42)?.expectedProcess == 41)
        for raw in ["Read 'Calendar'", "Find “the Calendar item”", "Open “Notes” and type Calendar",
                    "Open “Notes”, type Calendar", "Play \"Calendar\"", "Find \"a reminder in Calendar"] {
            let scoped = try #require(WindowDispatch(raw, automatic: true, lookup: { _ in
                Issue.record("A quoted game name reached application lookup")
                return nil
            }))
            #expect(throws: WindowDispatch.Failure.missing) { try scoped.choose([notes, calendar]) }
        }
    }

    @Test func siteWithBackgroundSuffixKeepsTheBrowserBundleAndExactGoal() throws {
        let command = "Open Google Chrome, visit notes.example/Calendar?view=Today#PartA"
        let goal = command + " in the background"
        let request = try #require(WindowDispatch(goal))
        let namesake = Choice(id: 31, pid: 51, name: "Google Chrome", bundle: "fixture.other")
        let second = Choice(id: 32, pid: 43, name: "Google Chrome · Second", bundle: "com.google.Chrome")
        #expect(throws: WindowDispatch.Failure.missing) { try request.choose([namesake, calendar, notes]) }
        #expect(throws: WindowDispatch.Failure.choose) { try request.choose([chrome, second]) }
        #expect(try request.choose([namesake, chrome, second, notes], isDocument: { $0 != second }) == chrome)
        #expect(WindowDispatch.scopedGoal(goal, for: chrome) == command)
    }

    @Test func unqualifiedBackgroundSiteDoesNotInspectPathNames() throws {
        let request = try #require(WindowDispatch("Visit notes.example/Calendar while I work"))
        var inspected = [Choice]()
        #expect(throws: WindowDispatch.Failure.missing) {
            try request.choose([notes, calendar, chrome]) { inspected.append($0); return true }
        }
        #expect(inspected.isEmpty)
    }

    @Test func contextualAddressKeepsItsPathOutOfAppMatching() throws {
        let subject = "notes.example/Calendar"
        let bare = try #require(WindowDispatch(subject, automatic: true))
        #expect(throws: WindowDispatch.Failure.missing) { try bare.choose([calendar, notes]) }
        let goal = "Find " + subject + " in Notes"
        let request = try #require(WindowDispatch(goal, automatic: true))
        #expect(try request.choose([calendar, notes]) == notes)
        #expect(WindowDispatch.scopedGoal(goal, for: notes) == "Find " + subject)
    }
}
#endif
