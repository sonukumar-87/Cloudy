#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantScreenText
@testable import DesktopAssistant

@MainActor struct MicShortcutRoutingTests {
    @MainActor private final class App: ShortcutApplication {
        let processIdentifier: pid_t
        let bundleIdentifier: String?
        var activations = 0
        var onActivate: (() -> Void)?
        init(processIdentifier: pid_t, bundleIdentifier: String?) {
            self.processIdentifier = processIdentifier
            self.bundleIdentifier = bundleIdentifier
        }
        func activateForShortcut() -> Bool {
            activations += 1
            onActivate?()
            return onActivate != nil
        }
    }

    private func tab(pid: pid_t = 51, title: String = "New Tab", root: String = "File",
                     enabled: Bool = true, checked: Bool = false) -> LiveMenu.Item {
        .init(pid: pid, indices: [2, 3], path: [root, title], binding: .init("j", modifiers: 1),
              checked: checked, identity: 12, enabled: enabled)
    }

    @Test func tabLookupsUseTheLiveBranchInEverySupportedBrowser() async throws {
        for host in NativeShortcut.Host.allCases where host.browser {
            let front = App(processIdentifier: 51, bundleIdentifier: host.rawValue)
            let request = try #require(NativeShortcut.request("Open a new tab"))
            let target = try await request.recipient(allowActivation: true, focused: { front },
                                                     running: { _ in Issue.record("Already focused"); return [] })
            #expect(target.processIdentifier == front.processIdentifier)
            #expect(request.action.usesTabMenu(in: host.rawValue))
        }
        #expect(!NativeShortcut.closeTab.usesTabMenu(in: NativeShortcut.Host.safari.rawValue))
        #expect(!NativeShortcut.nextTab.usesTabMenu(in: "local.fixture"))
    }

    @Test func unlistedForegroundAppRequiresItsOwnExactMenuAndNeverGetsDefaultKeys() async throws {
        let front = App(processIdentifier: 51, bundleIdentifier: "local.fixture")
        let request = try #require(NativeShortcut.request("Open new tab"))
        let item = tab()
        let result = try await request.destination(allowActivation: true, focused: { front }, running: { _ in
            Issue.record("Do not select an unrelated browser")
            return []
        }, lookup: { _ in .found(item) }, registered: { Issue.record("Unexpected browser lookup"); return nil })
        #expect(result.app === front && result.menu == item)
        #expect(request.action.acceptsTarget(pid: 51, bundleID: "local.fixture", directMenu: item))
        let localized = tab(title: "Nouvel onglet", root: "Fichier")
        #expect(LiveMenu.directTab(.newTab, items: [localized], pid: 51) == localized)
        let rejected: [LiveMenu.Item?] = [nil, tab(pid: 52), tab(title: "New Tab Group"), tab(root: "History"),
                                         tab(enabled: false), tab(checked: true), tab(title: "New Tab…")]
        for other in rejected {
            #expect(!request.action.acceptsTarget(pid: 51, bundleID: "local.fixture", directMenu: other))
        }
        #expect(!request.action.acceptsTarget(pid: 51, bundleID: "com.apple.Terminal", directMenu: item))
        #expect(!NativeShortcut.closeTab.acceptsTarget(pid: 51, bundleID: "local.fixture", directMenu: item))
        #expect(LiveMenu.directTab(.newTab, items: [item, item], pid: 51) == nil)
    }

    @Test func unqualifiedPreflightMissStopsLocallyWithoutRetryingOrTakingAScreen() async throws {
        let command = try #require(InstantCommand.parse("Open a new tab"))
        var attempts = 0
        let result = try await command.routeInput(allowBrowserActivation: true, repeatingTarget: nil) {
            attempts += 1
            throw InstantCommand.Fallback.needsAgent
        }
        #expect(result.problem && result.deliveredTo == nil && attempts == 1)
        let lease = FocusLease(pid: 51, window: 7, bounds: nil, focus: 1)
        let scoped: [(InstantCommand, Bool, FocusLease?)] = [
            (command, false, nil), (command, true, lease), (.shortcut(.newTab, target: .safari), true, nil),
        ]
        for (request, foreground, target) in scoped {
            let miss = try await request.routeInput(allowBrowserActivation: foreground, repeatingTarget: target) {
                throw InstantCommand.Fallback.needsAgent
            }
            #expect(miss.problem && miss.deliveredTo == nil)
        }
        await #expect(throws: InstantCommand.Fallback.self) {
            try await InstantCommand.closeTab.routeInput(allowBrowserActivation: true, repeatingTarget: nil) {
                throw InstantCommand.Fallback.needsAgent
            }
        }
        await #expect(throws: AgentFailure.stale) {
            try await command.routeInput(allowBrowserActivation: true, repeatingTarget: nil) {
                attempts += 1
                throw AgentFailure.stale
            }
        }
        #expect(attempts == 2)
    }

    @Test func localLookupCannotOverrideExplicitScopeOrProtectedFocus() async throws {
        let front = App(processIdentifier: 51, bundleIdentifier: "local.fixture")
        for goal in ["New tab", "Close this tab", "New tab in Safari"] {
            let request = try #require(NativeShortcut.request(goal))
            await #expect(throws: InstantCommand.Fallback.self) {
                try await request.destination(allowActivation: false, focused: { front }, running: { _ in [] },
                                              lookup: { _ in Issue.record("Unexpected menu lookup"); return .absent },
                                              registered: { Issue.record("Unexpected browser lookup"); return nil })
            }
        }
        let request = try #require(NativeShortcut.request("Open a new tab"))
        await #expect(throws: AgentFailure.privateInput) {
            try await request.destination(allowActivation: true, focused: { throw AgentFailure.privateInput },
                                          running: { _ in [front] }, lookup: { _ in .absent }, registered: { .safari })
        }
    }

    @Test func absentForegroundMenuResolvesRegisteredOrSoleBrowserAndChecksActivation() async throws {
        let original = App(processIdentifier: 51, bundleIdentifier: "local.game")
        let safari = App(processIdentifier: 71, bundleIdentifier: NativeShortcut.Host.safari.rawValue)
        let chrome = App(processIdentifier: 72, bundleIdentifier: NativeShortcut.Host.chrome.rawValue)
        var front = original
        safari.onActivate = { front = safari }
        chrome.onActivate = { front = chrome }
        defer { safari.onActivate = nil; chrome.onActivate = nil }
        let request = try #require(NativeShortcut.request("Open a new tab"))
        for hasDefault in [true, false] {
            front = original
            let apps = hasDefault ? [safari, chrome] : [chrome]
            let target = try await request.destination(allowActivation: true, focused: { front }, running: { host in
                apps.filter { $0.bundleIdentifier == host.rawValue }
            }, lookup: { pid in
                #expect(pid == original.processIdentifier)
                return .absent
            }, registered: { hasDefault ? .safari : nil }, wait: { _ in })
            #expect(target.app === (hasDefault ? safari : chrome))
            #expect(target.app === front && target.menu == nil)
        }
        #expect(safari.activations == 1 && chrome.activations == 1 && original.activations == 0)
    }

    @Test func namedAndDefaultColdStartsResolveOnlyOneExactBrowser() async throws {
        let original = App(processIdentifier: 51, bundleIdentifier: "local.game")
        for goal in ["Open a new tab in Safari", "New tab"] {
            let request = try #require(NativeShortcut.request(goal))
            var front = original
            var launches = 0
            let target = try await request.destination(allowActivation: true, focused: { front }, running: { _ in [] },
                lookup: { _ in
                    #expect(request.app == nil)
                    return .absent
                }, registered: {
                    #expect(request.app == nil)
                    return .safari
                }, launch: { host in
                    #expect(host == .safari)
                    launches += 1
                    front = App(processIdentifier: 70, bundleIdentifier: host.rawValue)
                    return front
                }, wait: { _ in })
            #expect(launches == 1 && target.app === front && front.activations == 0)
        }
    }

    @Test func ambiguousBrowsersIncompleteMenusAndBlockedForegroundNeverActivate() async throws {
        let original = App(processIdentifier: 51, bundleIdentifier: "local.game")
        let blocked = App(processIdentifier: 52, bundleIdentifier: "com.apple.Terminal")
        let safari = App(processIdentifier: 71, bundleIdentifier: NativeShortcut.Host.safari.rawValue)
        let chrome = App(processIdentifier: 72, bundleIdentifier: NativeShortcut.Host.chrome.rawValue)
        let request = try #require(NativeShortcut.request("New tab"))
        for lookup in [LiveMenu.TabLookup.uncertain, .absent] {
            await #expect(throws: InstantCommand.Fallback.self) {
                try await request.destination(allowActivation: true, focused: { original },
                    running: { host in [safari, chrome].filter { $0.bundleIdentifier == host.rawValue } },
                    lookup: { _ in lookup }, registered: { lookup == .uncertain ? .chrome : nil })
            }
        }
        await #expect(throws: AgentFailure.blocked) {
            try await request.destination(allowActivation: true, focused: { blocked }, running: { _ in [chrome] },
                lookup: { _ in Issue.record("Blocked focus"); return .absent }, registered: { .chrome })
        }
        #expect(safari.activations == 0 && chrome.activations == 0)
    }

    private func lease(_ window: Int, focus: Int = 1) -> FocusLease {
        FocusLease(pid: 51, window: window,
                   bounds: window == 0 ? nil : CGRect(x: 10, y: 10, width: 800, height: 600), focus: focus)
    }

    @Test func newTabWaitsForTheFirstWindowAndToleratesChildFocusChurn() async throws {
        let expected = lease(7), current = lease(7, focus: 2)
        var reads = 0, checks = 0
        let result = try await InstantCommand.acquireNewTab(pid: 51, validate: {}, read: {
            reads += 1
            if reads == 1 { throw WindowReader.Failure.stale }
            if reads == 2 { return lease(0) }
            return expected
        }, target: {
            checks += 1
            if checks == 1 { throw InstantCommand.Fallback.needsAgent }
            return current
        }, wait: { _ in })
        #expect(result == current && reads == 4 && checks == 2)
        #expect(InstantCommand.newTab.matchesLease(current, expected: expected, repeating: false))
        #expect(!InstantCommand.newTab.matchesLease(current, expected: expected, repeating: true))
        #expect(!InstantCommand.closeTab.matchesLease(current, expected: expected, repeating: false))
        #expect(!InstantCommand.newTab.matchesLease(lease(8), expected: expected, repeating: false))
    }

    @Test func changedWindowOrSensitiveFocusEndsAcquisitionImmediately() async {
        var reads = 0
        await #expect(throws: AgentFailure.stale) {
            try await InstantCommand.acquireNewTab(pid: 51, validate: {}, read: {
                reads += 1
                return lease(reads == 1 ? 7 : 8)
            }, target: { throw InstantCommand.Fallback.needsAgent }, wait: { _ in })
        }
        #expect(reads == 2)
        await #expect(throws: WindowReader.Failure.sensitive) {
            try await InstantCommand.acquireNewTab(pid: 51, validate: {}, read: { lease(7) },
                target: { throw WindowReader.Failure.sensitive },
                wait: { _ in Issue.record("Never retry protected input") })
        }
    }

    @Test func transientActivationGapDoesNotActivateTwice() async throws {
        let original = App(processIdentifier: 51, bundleIdentifier: "local.game")
        let browser = App(processIdentifier: 71, bundleIdentifier: NativeShortcut.Host.safari.rawValue)
        browser.onActivate = {}
        var waits = 0
        var yielding = false
        let request = try #require(NativeShortcut.request("New tab"))
        let target = try await request.destination(allowActivation: true, focused: {
            if yielding { yielding = false; throw AgentFailure.inactive }
            return waits >= 9 ? browser : original
        }, running: { _ in [browser] }, lookup: { _ in
            yielding = true
            return .absent
        }, registered: { .safari }, wait: { _ in waits += 1 })
        #expect(target.app === browser && browser.activations == 1 && waits == 9)
    }

    @Test(arguments:["Focus the address bar in Safari","Find in Safari","Find on this page in Safari"])
    func namedShortcutRechecksFocusAfterTheComposerYields(_ goal:String) async throws {
        let request=try #require(NativeShortcut.request(goal))
        let original=App(processIdentifier:51,bundleIdentifier:NativeShortcut.Host.chrome.rawValue)
        let browser=App(processIdentifier:71,bundleIdentifier:NativeShortcut.Host.safari.rawValue)
        var front=original
        browser.onActivate={front=browser}
        defer {browser.onActivate=nil}
        var reads=0,waits=0
        let target=try await request.recipient(allowActivation:true,focused:{
            reads+=1
            if reads==2 {throw AgentFailure.inactive}
            return front
        },running:{_ in [browser]},wait:{_ in waits+=1})
        #expect(target === browser && waits==1 && browser.activations==1)
    }

    @Test func resolvingFocusNeverActivatesOverAnotherAppOrProtectedInput() async throws {
        let original=App(processIdentifier:51,bundleIdentifier:NativeShortcut.Host.chrome.rawValue)
        let browser=App(processIdentifier:71,bundleIdentifier:NativeShortcut.Host.safari.rawValue)
        let other=App(processIdentifier:72,bundleIdentifier:NativeShortcut.Host.notes.rawValue)
        let request=try #require(NativeShortcut.request("Focus the address bar in Safari"))
        for error in [AgentFailure.privateInput,.stale,.inactive] {
            var reads=0
            await #expect(throws:error) {
                try await request.recipient(allowActivation:true,focused:{
                    reads+=1
                    if reads==1 {return original}
                    if reads==2 || error == .inactive {throw AgentFailure.inactive}
                    if error == .privateInput {throw error}
                    return other
                },running:{_ in [browser]},wait:{_ in})
            }
            #expect(browser.activations==0)
        }
    }

    @Test func soleBrowserCannotBeReplacedBetweenDiscoveryAndActivation() async throws {
        let original = App(processIdentifier: 51, bundleIdentifier: "local.game")
        let browser = App(processIdentifier: 71, bundleIdentifier: NativeShortcut.Host.safari.rawValue)
        let replacement = App(processIdentifier: 72, bundleIdentifier: NativeShortcut.Host.safari.rawValue)
        let request = try #require(NativeShortcut.request("New tab"))
        var reads = 0
        await #expect(throws: AgentFailure.stale) {
            try await request.destination(allowActivation: true, focused: { original }, running: { host in
                guard host == .safari else {return []}
                reads += 1
                return reads == 1 ? [browser] : [replacement]
            }, lookup: { _ in .absent }, registered: { nil })
        }
        #expect(browser.activations == 0 && replacement.activations == 0)
    }

    @Test func namedLaunchOnlyCombinesWithOneCompatibleBrowserOperation() {
        #expect(InstantCommand.parse("Launch Safari and then make another tab") == .shortcut(.newTab, target: .safari))
        #expect(InstantCommand.parse("Open Google Chrome and focus the address bar") == .shortcut(.location, target: .chrome))
        let search = BrowserSearch(browser: .firefox, query: "Transit Maps", video: false)
        #expect(InstantCommand.parse("Open Firefox and search for Transit Maps") == .search(search))
        for goal in ["Open Safari and close this tab", "Open Notes and create a new tab",
                     "Open Chrome and make a new tab in Firefox", "Open Safari and search for this",
                     "Launch Safari and open a new tab then compare results", "Open a game and play it"] {
            #expect(InstantCommand.parse(goal) == nil)
        }
    }
}
#endif
