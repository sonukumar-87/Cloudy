#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// In-memory AX topology only. No browser, event source or user data.
@MainActor struct TabStructureTests {
    private typealias Node = BrowserTabState.Structure<Int>
    private let button = Node(role: "AXRadioButton", subrole: "AXTabButton")
    private let command = LiveMenu.Item(pid: 42, indices: [2, 1], path: ["File", "New Tab"],
                                        binding: .init("t", modifiers: 0), checked: false,
                                        identity: 1, enabled: true)

    @Test func chromiumLayoutWrappersAndPageControls() throws {
        let rows: [Int: Node] = [
            0: .init(role: "AXWindow", children: [1, 7, 8]),
            1: .init(role: "AXGroup", children: [2]),
            2: .init(role: "AXTabGroup", children: [3, 4, 6]),
            3: button, 4: .init(role: "AXScrollArea", children: [5]), 5: button,
            6: .init(role: "AXButton", subrole: "AXTabButton"),
            7: .init(role: "AXWebArea", children: [9]),
            8: .init(role: "AXDocument", children: [9]), 9: button
        ]
        let strip = try #require(BrowserTabState.structure(root: 0) { id in
            #expect(id != 9)
            return rows[id]
        })
        #expect(strip.group == 2 && strip.tabs == [3, 5])
    }

    @Test func explicitSiblingTabsAndNativeListsAreIndependentOfTitles() {
        var rows: [Int: Node] = [
            0: .init(role: "AXWindow", children: [1]),
            1: .init(role: "AXGroup", children: [2, 3, 4]),
            2: button, 3: .init(role: "AXRadioButton"), 4: .init(role: "AXTab")
        ]
        #expect(BrowserTabState.structure(root: 0, read: { rows[$0] })?.tabs == [2, 4])
        rows[1] = .init(role: "AXTabGroup", children: [99], tabs: [7, 8])
        #expect(BrowserTabState.structure(root: 0, read: { rows[$0] })?.tabs == [7, 8])
        rows[1] = .init(role: "AXTabGroup", tabs: [7, 7])
        #expect(BrowserTabState.structure(root: 0, read: { rows[$0] }) == nil)
    }

    @Test func incompleteCyclicOrAmbiguousStripsCannotConfirm() {
        var rows: [Int: Node] = [
            0: .init(role: "AXWindow", children: [1, 2]),
            1: .init(role: "AXTabGroup", children: [3]), 3: button
        ]
        let invalid: [Node?] = [nil, Node(role: "AXGroup", children: [0]),
                                Node(role: "AXTabGroup", tabs: [4]),
                                Node(role: "AXGroup", children: Array(10...300))]
        for second in invalid {
            rows[2] = second
            #expect(BrowserTabState.structure(root: 0, read: { rows[$0] }) == nil)
        }
    }

    @Test func menuTransportMissCanRecoverButAmbiguityCannotBecomeAbsence() {
        var scans = 0
        let absent = LiveMenu.resolveTabLookup { retry in
            scans += 1
            return retry ? .absent : nil
        }
        #expect(absent == .absent && scans == 2)
        let ambiguous = LiveMenu.resolveTabLookup { retry in
            #expect(!retry)
            return .uncertain
        }
        #expect(ambiguous == .uncertain)
        #expect(LiveMenu.resolveTabLookup { _ in nil } == .uncertain)
    }

    @MainActor private final class App: ShortcutApplication {
        let processIdentifier: pid_t
        let bundleIdentifier: String?
        var activate: (() -> Void)?
        init(_ pid: pid_t, _ id: String) {
            processIdentifier = pid
            bundleIdentifier = id
        }
        func activateForShortcut() -> Bool {
            activate?()
            return activate != nil
        }
    }

    @Test func nonbrowserWithNoFileMenuActivatesOnlyTheRegisteredBrowser() async throws {
        let game = App(11, "local.game")
        let chrome = App(42, NativeShortcut.Host.chrome.rawValue)
        var front = game
        var activations = 0
        chrome.activate = { activations += 1; front = chrome }
        defer { chrome.activate = nil }
        let request = try #require(NativeShortcut.request("Open a new tab"))
        let target = try await request.destination(allowActivation: true, focused: { front },
            running: { $0 == .chrome ? [chrome] : [] }, lookup: { pid in
                #expect(pid == game.processIdentifier)
                return LiveMenu.resolveTabLookup { retry in
                    retry ? LiveMenu.tabLookup(.newTab, items: [], pid: pid) : nil
                }
            }, registered: { .chrome }, wait: { _ in })
        #expect(target.app === chrome && target.menu == nil && activations == 1)
    }

    @Test func chromeCanPublishTheStripAfterTheFirstThreeReads() async throws {
        var scans = 0, presses = 0
        let result = try await BackgroundTab.execute(pid: 42, warming: true, recipient: { 7 },
            menu: { command }, scan: { _ in
                scans += 1
                if scans <= 3 { return nil }
                return BrowserTabState(pid: 42, window: 7, count: scans < 6 ? 2 : 3, selected: nil)
            }, press: { _, _ in presses += 1 }, settle: {}, foreground: { _ in
                Issue.record("The background strip was readable")
                return .init("Unexpected fallback")
            })
        #expect(!result.problem && presses == 1 && scans == 6)
    }

    @Test func onlyMissingPreflightMayPromoteThePinnedBrowser() async throws {
        var backgroundPresses = 0, promotions = 0
        let result = try await BackgroundTab.execute(pid: 42, recipient: { 7 }, menu: { command },
            scan: { _ in nil }, press: { _, _ in backgroundPresses += 1 }, settle: {},
            foreground: { pinned in
                #expect(pinned == 7)
                promotions += 1
                return .init("Tab change verified")
            })
        #expect(!result.problem && backgroundPresses == 0 && promotions == 1)
    }

    @Test func noForegroundReplayAfterPressOrUncertainReadback() async {
        let before = BrowserTabState(pid: 42, window: 7, count: 2, selected: nil)
        for ambiguousPress in [true, false] {
            var presses = 0
            await #expect(throws: WindowWorkspace.Failure.uncertain) {
                _ = try await BackgroundTab.execute(pid: 42, recipient: { 7 }, menu: { command },
                    scan: { _ in before }, press: { _, _ in
                        presses += 1
                        if ambiguousPress { throw WindowWorkspace.Failure.uncertain }
                    }, settle: {}, foreground: { _ in
                        Issue.record("A possibly delivered command cannot be retried")
                        return .init("Unexpected fallback")
                    })
            }
            #expect(presses == 1)
        }
    }

    @Test func foregroundReadbackWaitsForPublicationButRejectsOtherTabChanges() async throws {
        let before = try #require(BrowserTabState(pid: 42, window: 7, count: 2, selected: nil))
        for count in [1, 2, 4] {
            var reads = 0
            let ok = try await before.verify(.newTab, read: { pid in
                reads += 1
                return BrowserTabState(pid: pid, window: 7, count: reads == 1 ? count : 3, selected: nil)
            }, check: {})
            #expect(ok == (count == 2))
            #expect(reads == (count == 2 ? 2 : 1))
        }
    }
}
#endif
