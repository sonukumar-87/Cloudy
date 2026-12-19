#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct RecentTitleTests {
    @Test func compactTitlesFollowTheActionAcrossRoutes() {
        let work = RecentWork()
        let cases: [(RecentWork.Path, RecentAction?, String)] = [
            (.local, RecentAction.instant(.open("Calculator")), "Open Calculator"),
            (.local, RecentAction.local(.app("calculator")), "Open Calculator"),
            (.shortcut, RecentAction.instant(.shortcut(.newTab, target: .safari)), "New tab"),
            (.window, RecentAction.goal("Open a new tab in Safari in the background"), "New tab"),
            (.window, RecentAction.goal("Cloudy, could you please play chess in the background?"), "Play Chess"),
            (.desktop, RecentAction.goal("Play Chess and win"), "Play Chess"),
            (.drawing, RecentAction.drawing("Draw a cube"), "Draw cube"),
            (.drawing, RecentAction.drawing("Show a 3D cube"), "Draw cube"),
            (.desktop, RecentAction.goal("Explain the selection"), "Explain selection"),
            (.guide, RecentAction.goal("Can you explain the selected text?"), "Explain selection")
        ]
        for (path, action, title) in cases {
            let id = UUID()
            work.begin(id, path, action: action)
            #expect(work.entries.first?.quickTitle == title)
            work.finish(id, .finished)
            #expect(work.entries.first?.quickTitle == title)
            #expect(work.entries.first?.path == path)
        }
        #expect(work.entries.count == cases.count)
    }

    @Test func freeTextNeverBecomesReceiptData() throws {
        let marker = "PrivateFixture42"
        let url = try #require(URL(string: "https://example.invalid/" + marker))
        let profile = try #require(LocalRequest.parse("Select profile " + marker + " in Chrome"))
        let actions: [(RecentAction, String)] = [
            (RecentAction.local(.app(marker)), "Open app"),
            (RecentAction.instant(.open("Calculator " + marker)), "Open app"),
            (RecentAction.instant(.quit(marker)), "Quit app"),
            (RecentAction.local(.website(url)), "Open website"),
            (RecentAction.local(.search(marker)), "Search web"),
            (RecentAction.instant(.search(BrowserSearch(browser: .chrome, query: marker, video: true))), "Search videos"),
            (RecentAction.local(.youtube(marker, play: true)), "Play video"),
            (RecentAction.local(profile), "Switch profile")
        ]
        let work = RecentWork()
        for (action, expected) in actions {
            work.begin(UUID(), .local, action: action)
            let entry = try #require(work.entries.first)
            #expect(entry.quickTitle == expected)
            #expect(!String(reflecting: entry).contains(marker))
        }
        for request in ["Open " + marker + ".pdf", "Explain the selection in " + marker,
                        "Play chess and email " + marker, "Write “Open Calculator”",
                        "Open a new tab\n" + marker, url.absoluteString, String(repeating: marker, count: 100)] {
            work.begin(UUID(), .desktop, action: RecentAction.goal(request))
            let entry = try #require(work.entries.first)
            #expect(entry.quickTitle == "Desktop task")
            #expect(!String(reflecting: entry).contains(marker))
        }
    }

    @Test func windowChangesStayScopedAndFinishedTitlesAreStable() {
        let work = RecentWork()
        let window = UUID(), shared = UUID()
        work.begin(window, .window, action: .playChess)
        work.begin(window, .window, action: .newTab)
        work.begin(shared, .shared, action: .openNotes)
        work.redirectWindow(shared, action: .newNote)
        #expect(work.entries.map(\.quickTitle) == ["MCP window", "Play Chess"])
        work.redirectWindow(window, action: nil)
        #expect(work.entries.last?.quickTitle == "Background task")
        work.redirectWindow(window, action: .explainSelection)
        work.finish(window, .finished)
        work.redirectWindow(window, action: .newTab)
        #expect(work.entries.last?.quickTitle == "Explain selection")
        work.voiceMiss(.missed)
        #expect(work.entries.first?.quickTitle == "Voice input")
        work.clearFinished()
        #expect(work.entries.map(\.id) == [shared])
        #expect(RecentWork().entries.isEmpty)
    }

    @Test func titlesAreShortFixedLabels() {
        for action in RecentAction.allCases {
            #expect((1...24).contains(action.rawValue.count))
            #expect(action.rawValue.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " })
        }
    }
}
#endif
