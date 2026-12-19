#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct WindowIdentityTests {
    // Same app, same frame and even the same hash. Only equality identifies
    // the document selected by the observation.
    private struct Document: Hashable {
        let id: Int
        let pid: pid_t = 42
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        func hash(into hasher: inout Hasher) { hasher.combine(pid) }
    }

    @Test func menuKeepsTheObservedRecipientThroughResolution() throws {
        let selected = Document(id: 1), sibling = Document(id: 2)
        var reads = 0, resolutions = 0, presses = [Int]()
        func attempt(_ first: Document, _ last: Document) throws {
            reads = 0
            try LiveMenu.submitBehind(expected: selected, recipient: {
                reads += 1
                return reads == 1 ? first : last
            }, resolve: {
                resolutions += 1
                return 7
            }, press: { presses.append($0) })
        }

        #expect(throws: WindowWorkspace.Failure.stale) { try attempt(sibling, selected) }
        #expect(reads == 1 && resolutions == 0 && presses.isEmpty)
        #expect(throws: WindowWorkspace.Failure.stale) { try attempt(selected, sibling) }
        #expect(reads == 2 && resolutions == 1 && presses.isEmpty)
        try attempt(selected, selected)
        #expect(reads == 2 && resolutions == 2 && presses == [7])
    }

    @Test func cancellationAtTheSecondRecipientCheckPreventsPress() async {
        let task = Task { @MainActor in
            var reads = 0, presses = 0
            do {
                try LiveMenu.submitBehind(expected: 1, recipient: {
                    reads += 1
                    if reads == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                    return 1
                }, resolve: { 7 }, press: { _ in presses += 1 })
                Issue.record("Expected cancellation at the final check")
            } catch is CancellationError {
                #expect(reads == 2 && presses == 0)
            } catch {
                Issue.record(error)
            }
        }
        await task.value
    }

    @Test func onlyTheSelectedDocumentCanSupplyACheckmark() async {
        let selected = Document(id: 1), sibling = Document(id: 2)
        let item = LiveMenu.Item(pid: selected.pid, indices: [3, 1], path: ["View", "Details"],
                                 binding: .init("d", modifiers: 0), checked: true, identity: 12, enabled: true)
        #expect(item.backgroundEligible)
        let index = WindowMenuSurface.menuStart
        let pending = WindowReadback(menus: [index: item.route])
        @MainActor func confirms(_ before: Document?, _ after: Document?, _ observed: Document?) async -> Bool {
            var current = before
            let lookup = await WindowMenuSurface.MenuInventory<Document>(recipient: { current }, read: {
                current = after
                return .init(items: [item], complete: true, bindings: [])
            })
            let menu = await lookup?.menu(for: observed, matches: { _ in true }, recipient: {
                Issue.record("Unexpected retry for a definitive owner check")
                return selected
            }, read: {
                Issue.record("A changed document must not be retried")
                return .init(items: [item], complete: true, bindings: [])
            }) ?? []
            var receipt = WindowReadback()
            for row in menu {
                receipt.menus[index] = row.route
                if row.checked { receipt.checked.insert(row.route) }
            }
            return pending.confirms([.press(index)], in: receipt)
        }

        let windows: [Document?] = [selected, sibling, nil]
        for before in windows {
            for after in windows {
                let confirmed = await confirms(before, after, selected)
                let expected = before == selected && after == selected
                #expect(confirmed == expected)
            }
        }
        let missing = await confirms(selected, selected, nil)
        #expect(!missing)
    }

    @Test func unavailableMenuOwnerSkipsTheScan() async {
        var scans = 0
        let lookup = await WindowMenuSurface.MenuInventory<Document>(recipient: { nil }, read: {
            scans += 1
            return .init(items: [], complete: true, bindings: [])
        })
        #expect(lookup == nil && scans == 0)
    }

    @Test func onlyTimeoutsCanReopenMenuDiscovery() async {
        let selected = Document(id: 1), sibling = Document(id: 2)
        let stale = LiveMenu.Item(pid: selected.pid, indices: [2, 1], path: ["View", "Details"],
                                  binding: .init("d", modifiers: 0), checked: true, identity: 12, enabled: true)
        let fresh = LiveMenu.Item(pid: selected.pid, indices: [3, 4], path: ["View", "Panel"],
                                  binding: .init("p", modifiers: 0), checked: false, identity: 14, enabled: true)

        @MainActor func probe(_ timeout: Int? = nil, initial: Document? = nil, first: Document? = nil,
                              last: Document? = nil, complete: Bool = false, timedOut: Bool = true,
                              hit: Bool = false, expectedScans: Int, expected: [LiveMenu.Item]) async {
            var checks = 0, scans = 0
            let lookup = await WindowMenuSurface.MenuInventory<Document>(recipient: {
                checks += 1
                if checks == timeout { throw WindowWorkspaceAX.MenuReadTimeout() }
                return initial ?? selected
            }, read: {
                scans += 1
                return .init(items: [stale], complete: complete, bindings: [], timedOut: timedOut)
            })
            var owners = 0
            let output = await lookup?.menu(for: selected, matches: { _ in hit }, recipient: {
                owners += 1
                return owners == 1 ? (first ?? selected) : (last ?? selected)
            }, read: {
                scans += 1
                // A busy second scan can never cause a third one.
                return .init(items: [fresh], complete: false, bindings: [], timedOut: true)
            })
            #expect(output == expected)
            #expect(scans == expectedScans)
            #expect(owners <= 2)
        }
        await probe(1, expectedScans: 1, expected: [fresh])
        await probe(2, expectedScans: 2, expected: [fresh])
        await probe(2, initial: sibling, expectedScans: 1, expected: [])
        await probe(first: sibling, expectedScans: 1, expected: [])
        await probe(last: sibling, expectedScans: 2, expected: [])
        await probe(complete: true, expectedScans: 1, expected: [stale])
        await probe(timedOut: false, expectedScans: 1, expected: [stale])
        await probe(hit: true, expectedScans: 1, expected: [stale])
        await probe(expectedScans: 2, expected: [fresh])
    }

    @Test func cancelledRecoveryCannotSupplyAnAction() async {
        let task = Task { @MainActor in
            let selected = Document(id: 1)
            let lookup = await WindowMenuSurface.MenuInventory<Document>(recipient: {
                throw WindowWorkspaceAX.MenuReadTimeout()
            }, read: {
                Issue.record("No reader before a recipient")
                return .init(items: [], complete: true, bindings: [])
            })
            var checks = 0
            let output = await lookup?.menu(for: selected, matches: { _ in false }, recipient: {
                checks += 1
                return selected
            }, read: {
                withUnsafeCurrentTask { $0?.cancel() }
                let row = LiveMenu.Item(pid: selected.pid, indices: [2, 1], path: ["View", "Panel"],
                                        binding: .init("p", modifiers: 0), checked: false, identity: 14, enabled: true)
                return .init(items: [row], complete: true, bindings: [])
            })
            #expect(output?.isEmpty == true)
            #expect(checks == 1)
        }
        await task.value
    }

    @Test func returningToTheSelectedWindowCannotRescueATabReceipt() async throws {
        let selected = Document(id: 1), sibling = Document(id: 2)
        let before = try #require(BrowserTabState(pid: selected.pid, window: 9, count: 1, selected: 0))
        var reads = 0
        await #expect(throws: WindowWorkspace.Failure.stale) {
            try await before.verify(.newTab, read: { pid in
                reads += 1
                let current = reads == 1 ? sibling : selected
                try WindowWorkspaceAX.requireRecipient(current, expected: selected)
                return BrowserTabState(pid: pid, window: 9, count: 2, selected: 1)
            }, check: {})
        }
        #expect(reads == 1)
    }

    @Test func anUnavailableTabStripCanStillRecover() async throws {
        let before = try #require(BrowserTabState(pid: 42, window: 9, count: 1, selected: 0))
        var reads = 0
        let verified = try await before.verify(.newTab, read: { pid in
            reads += 1
            return reads == 1 ? nil : BrowserTabState(pid: pid, window: 9, count: 2, selected: 1)
        }, check: {})
        #expect(verified && reads == 2)
    }
}
#endif
