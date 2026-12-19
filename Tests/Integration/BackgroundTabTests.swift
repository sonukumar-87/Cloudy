#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

/// All identities, menu items and tab counts are local values. No AX calls.
@MainActor struct BackgroundTabTests {
    private typealias Failure = WindowWorkspace.Failure

    @MainActor private final class Fixture {
        var main = 7
        var windows = [4, 7, 9]
        var active = false
        var item: LiveMenu.Item? = .init(pid: 42, indices: [2, 1], path: ["File", "New Tab"],
                                         binding: .init("t", modifiers: 0), checked: false,
                                         identity: 123, enabled: true)
        var before = BrowserTabState(pid: 42, window: 17, count: 2, selected: nil)
        var after = BrowserTabState(pid: 42, window: 17, count: 3, selected: nil)
        var scans = 0
        var presses = 0
        var discover: () -> Void = {}
        var deliver: () throws -> Void = {}
        var settle: () throws -> Void = {}

        func run() async throws -> MacActions.Result {
            try await BackgroundTab.execute(pid: 42, recipient: {
                guard !self.active else { throw WindowWorkspace.Failure.foreground }
                try BackgroundTab.uniqueMain(self.main, in: self.windows)
                return self.main
            }, menu: {
                self.discover()
                return self.item
            }, scan: { pinned in
                #expect(pinned == 7)
                self.scans += 1
                return self.presses == 0 ? self.before : self.after
            }, press: { item, pinned in
                #expect(pinned == 7 && item == self.item)
                self.presses += 1
                try self.deliver()
            }, settle: { try self.settle() })
        }
    }

    @Test func selectsOnlyTheUniqueMainAmongSiblings() async throws {
        let f = Fixture()
        let result = try await f.run()
        #expect(!result.problem && result.deliveredTo == nil && result.chromePID == nil)
        #expect(f.scans == 2 && f.presses == 1)
        for windows in [[4, 9], [7, 7], []] {
            let invalid = Fixture()
            invalid.windows = windows
            await #expect(throws: Failure.stale) { _ = try await invalid.run() }
            #expect(invalid.scans == 0 && invalid.presses == 0)
        }
    }

    @Test func windowOrFocusChangeDuringDiscoveryStopsBeforeDelivery() async {
        let f = Fixture()
        f.discover = { [unowned f] in f.main = 9 }
        await #expect(throws: Failure.stale) { _ = try await f.run() }
        #expect(f.presses == 0 && f.scans == 0)
        let g = Fixture()
        g.discover = { [unowned g] in g.active = true }
        await #expect(throws: Failure.foreground) { _ = try await g.run() }
        #expect(g.presses == 0 && g.scans == 0)
    }

    @Test func onlyTheExactEnabledFileCommandCanRun() async {
        let f = Fixture()
        for (pid, path, enabled, checked) in [
            (42, ["Tools", "New Tab"], true, false),
            (42, ["File", "New Window"], true, false),
            (43, ["File", "New Tab"], true, false),
            (42, ["File", "New Tab"], false, false),
            (42, ["File", "New Tab"], true, true)
        ] {
            f.item = .init(pid: pid_t(pid), indices: [2, 1], path: path,
                           binding: .init("t", modifiers: 0), checked: checked, identity: 123, enabled: enabled)
            await #expect(throws: Failure.unsupported) { _ = try await f.run() }
        }
        f.item = nil
        await #expect(throws: Failure.unsupported) { _ = try await f.run() }
        #expect(f.scans == 0 && f.presses == 0)
    }

    @Test func missingBaselineNeverSendsTheCommand() async {
        let f = Fixture()
        f.before = nil
        await #expect(throws: Failure.unsupported) { _ = try await f.run() }
        #expect(f.presses == 0)
    }

    @Test func onlyOneAdditionalTabInThePinnedWindowConfirms() async {
        let f = Fixture()
        let outcomes: [BrowserTabState?] = [
            nil, .init(pid: 42, window: 17, count: 2, selected: 1),
            .init(pid: 42, window: 17, count: 4, selected: nil),
            .init(pid: 42, window: 18, count: 3, selected: nil),
            .init(pid: 43, window: 17, count: 3, selected: nil)
        ]
        for state in outcomes {
            f.after = state
            f.presses = 0
            f.scans = 0
            await #expect(throws: Failure.uncertain) { _ = try await f.run() }
            #expect(f.scans == 2 && f.presses == 1)
        }
    }

    @Test func uncertainDeliveryAndChangedIdentityNeverReplay() async {
        let f = Fixture()
        f.deliver = { throw WindowWorkspace.Failure.uncertain }
        await #expect(throws: Failure.uncertain) { _ = try await f.run() }
        #expect(f.scans == 1 && f.presses == 1)
        let g = Fixture()
        g.settle = { [unowned g] in g.main = 9 }
        await #expect(throws: Failure.uncertain) { _ = try await g.run() }
        #expect(g.scans == 1 && g.presses == 1)
    }
}
#endif
