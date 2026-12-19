#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantCore
@testable import DesktopAssistant

@MainActor struct BrowserDestinationScopeTests {
    // Exercise both local entry points. No hub means Guide and Private have
    // no configured target. Any contextual fallback sees a simulated desktop.
    private func route(_ requests: [String], spoken: Bool = false, mode: String = "Foreground",
                       moreLocal: Bool = true) async throws
        -> (instant: [InstantCommand], local: [LocalRequest], frames: Int) {
        let store = SettingsStore(defaults: PlannerMemoryDefaults())
        _ = store.set("workMode", mode)
        _ = store.set("localFast", moreLocal ? "1" : "0")
        for key in ["effectSound", "spokenStatus", "addressVoice"] { _ = store.set(key, "0") }
        try #require(store.value("workMode") == mode && store.enabled("localFast") == moreLocal)
        let world = SimulatedDesktop()
        var instant = [InstantCommand](), local = [LocalRequest]()
        let session = ComposerSession(run: { request in
            local.append(request)
            return .init("Local fixture")
        }, respond: { _, _, emit in
            emit("finish [answer] Context required\n", 0)
            return nil
        })
        defer { session.stop() }
        session.injectedWorld = world
        session.canRecord = { true }
        session.conversationNow = { [now = ContinuousClock.now] in now }
        session.runInstant = { action in
            instant.append(action)
            return .init("Browser fixture")
        }
        for (index, request) in requests.enumerated() {
            if spoken {
                session.acceptLocalFinal(request, turn: index + 1, store: store)
            } else {
                session.draft = request
                session.send(store)
            }
            await session.waitForTask()
        }
        #expect(world.performed.isEmpty)
        return (instant, local, world.frames)
    }

    @Test(arguments: ["Foreground", "Background", "Guide", "Private"])
    func onlyForegroundCanHandOffASiteWithoutAWindow(mode: String) async throws {
        let address = "docs.example/Notes?view=Latest#Heading"
        let url = try #require(LocalRequest.directAddress(address))
        let result = try await route(["Open " + address + " in Safari"], mode: mode)
        let expected: [InstantCommand] = mode == "Foreground" ? [.website(.init(browser: .safari, url: url))] : []
        #expect(result.instant == expected)
        #expect(result.local.isEmpty && result.frames == 0)
    }

    @Test(arguments: ["Visit docs.example/Guide in Chrome",
                      "Open Chrome and go to docs.example/Section/A"])
    func completeSiteIsANewVoiceRequestEvenWithNoPriorContext(request: String) async throws {
        let site = try #require(BrowserDestination.parse(request))
        #expect(!ComposerSession.answersWindowQuestion(request))
        let result = try await route([request], spoken: true, moreLocal: false)
        #expect(result.instant == [.website(site)])
        #expect(result.local.isEmpty && result.frames == 0)
    }

    @Test(arguments: [false, true])
    func spokenOpeningKeepsTheLiteralSiteAndRecipient(restarted: Bool) async throws {
        let address = "docs.example/CaseSensitive?tab=Next"
        let url = try #require(LocalRequest.directAddress(address))
        let goal = "Open " + address + " in Firefox"
        let parts = restarted ? ["Open", goal] : ["Cloudy, " + goal + ", thanks."]
        let result = try await route(parts, spoken: true, moreLocal: false)
        #expect(result.instant == [.website(.init(browser: .firefox, url: url))])
        #expect(result.local.isEmpty && result.frames == 0)
    }

    @Test(arguments: ["Open “docs.example/Guide” in Safari",
                      "In Chrome, open docs.example/Guide in Safari",
                      "Open docs.example/YouTube and summarize the page"])
    func moreLocalActionsCannotReinterpretADeclinedSite(request: String) async throws {
        // A second parser must not remove quotation marks, pick one of two
        // recipients, or turn a word in the path into a video search.
        let result = try await route([request])
        #expect(result.instant.isEmpty)
        #expect(result.local.isEmpty)
    }

    @Test func quotedSiteCannotEscapeBackgroundWithoutAnAssignedWindow() async throws {
        let result = try await route(["Open \"docs.example/Guide\" in Chrome"], mode: "Background")
        #expect(result.instant.isEmpty && result.local.isEmpty && result.frames == 0)
    }

    @Test(arguments: ["Search for", "Look up"])
    func aSiteAsTheSearchSubjectDoesNotRequestNavigation(verb: String) async throws {
        let subject = "docs.example/Guide"
        let result = try await route([verb + " " + subject])
        #expect(result.instant.isEmpty && result.local == [.search(subject)])
    }

    @Test func unqualifiedSiteDoesNotNameAWindowByItsPath() throws {
        let request = "Go to docs.example/Notes"
        let site = try #require(BrowserDestination.parse(request))
        try #require(site.browser == nil)
        let scope = try #require(WindowDispatch(request, automatic: true, lookup: { _ in nil }))
        let notes = WindowWorkspace.Choice(id: 2, pid: 12, name: "Notes", bundle: NativeShortcut.Host.notes.rawValue)
        #expect(throws: WindowDispatch.Failure.self) { try scope.choose([notes]) }
    }

    @Test(arguments: ["Open Chrome and visit notes.example/Guide",
                      "Go to docs.example/Notes using Chrome",
                      "Open docs.example/Guide?view=Notes in Chrome"])
    func siteTextCannotSupplyABackgroundApp(request: String) throws {
        let site = try #require(BrowserDestination.parse(request))
        try #require(site.browser == .chrome)
        let scope = try #require(WindowDispatch(request, automatic: true, lookup: { _ in nil }))
        let chrome = WindowWorkspace.Choice(id: 1, pid: 11, name: "Google Chrome", bundle: NativeShortcut.Host.chrome.rawValue)
        let notes = WindowWorkspace.Choice(id: 2, pid: 12, name: "Notes", bundle: NativeShortcut.Host.notes.rawValue)
        let namesake = WindowWorkspace.Choice(id: 3, pid: 13, name: "Google Chrome", bundle: "fixture.other")
        #expect((try? scope.choose([notes, chrome])) == chrome)
        #expect(throws: WindowDispatch.Failure.self) { try scope.choose([notes]) }
        #expect(throws: WindowDispatch.Failure.self) { try scope.choose([namesake]) }
    }
}
#endif
