#if SWIFT_PACKAGE
import Testing
import Foundation
import AssistantCore
@testable import AssistantControl
@testable import DesktopAssistant

struct ProfileChoiceTests {
    typealias Row = ChromeProfiles.Row
    final class Menu:ChromeProfiles.Menu {
        var options:[Row]
        var presses = 0
        var failure:ChromeProfiles.Failure?
        var accepts = true
        var verify = true
        init(_ options:[Row]) { self.options = options }
        func rows() throws -> [Row] {
            if let failure { throw failure }
            return options
        }
        func select(_ index:Int,matching snapshot:[Row]) throws -> Bool {
            guard options == snapshot else { throw ChromeProfiles.Failure.changed }
            presses += 1
            if accepts && verify { options[index] = Row(options[index].label,checked:true) }
            return accepts
        }
    }

    @Test(arguments:[
        "Open Chrome and switch to next tab",
        "Open Chrome and switch to the next tab",
        "Launch Google Chrome, and then switch to the previous tab",
        "Start Chrome and select the Gmail tab"
    ], [false, true])
    func launchWithTabNavigationDefersToBrowser(_ text:String, recentChrome:Bool) {
        #expect(LocalRequest.parse(text,recentChrome:recentChrome) == nil)
    }

    @Test(arguments:[
        "Switch to tab 3", "Switch to the next tab", "Select the previous tab in Chrome",
        "Choose the Gmail tab", "Pick tab 2", "Select all TABS"
    ])
    func recentChromeDoesNotTurnTabTargetsIntoProfiles(_ text:String) {
        #expect(LocalRequest.parse(text,recentChrome:true) == nil)
    }

    @Test func tabWordsInExplicitProfileNamesRemainAvailable() {
        guard case let .chromeProfile(launch) = LocalRequest.parse("Open Chrome and switch to the Next Tab profile"),
              case let .chromeProfile(recent) = LocalRequest.parse("Switch to account named Tab 3",recentChrome:true),
              case let .chromeProfile(front) = LocalRequest.parse("Use the Chrome profile called Tabs") else {
            Issue.record("Expected explicit profile names"); return
        }
        #expect(launch.scope == .launch && launch.name == "Next Tab")
        #expect(recent.scope == .recent && recent.name == "Tab 3")
        #expect(front.scope == .frontmost && front.name == "Tabs")
    }

    @Test func ambiguousAccountAndTabRequestCannotSelectOrLeaveTheLocalPath() {
        guard case let .chromeProfile(request) = LocalRequest.parse("Open Chrome and use my River account then switch to the next tab") else {
            Issue.record("Expected local handling of an ambiguous account request"); return
        }
        #expect(request.name.isEmpty)
    }

    @Test(arguments:["Use my River account.", "Can you use my River profile?", "Switch to the River profile",
                     "Select River", "Switch to River", "Choose River", "Pick River"])
    func followup(_ text:String) throws {
        guard case let .chromeProfile(request) = LocalRequest.parse(text,recentChrome:true) else {
            Issue.record("Wrong route"); return
        }
        #expect(request.scope == .recent && request.name == "River")
    }
    @Test func commandScopeAndBoundaries() {
        for text in ["Open Chrome and use my River profile","Open Google Chrome with my River account",
                     "Open Chrome and switch to my River profile","Open Chrome and switch to River"] {
            guard case let .chromeProfile(request) = LocalRequest.parse(text) else { Issue.record("Expected launch"); continue }
            #expect(request.scope == .launch && request.name == "River")
        }
        for text in ["Use the Chrome profile named River", "Use my River account in Chrome"] {
            guard case let .chromeProfile(request) = LocalRequest.parse(text) else { Issue.record("Expected explicit profile"); continue }
            #expect(request.scope == .frontmost && request.name == "River")
        }
        for text in ["Select River","Explain how to use my River account","Open Chrome and open Calculator","Use the River profile\nOpen Calculator"] {
            #expect(LocalRequest.parse(text) == nil)
        }
        #expect(ChromeProfiles.profileRows([Row("River"),Row("",enabled:false),Row("Manage Profiles")]) == [Row("River")])
        #expect(ChromeProfiles.profileRows([Row("Add Profile")]) == nil)
    }

    @Test func checkStateNeverChoosesSimilarNamesOrReturnsOtherLabels() {
        let request = "Switch to my River profile"
        let other = Row("River East",checked:true)
        #expect(ChromeProfiles.evidence([other],request:request)?.hasPrefix("No complete") == true)
        #expect(ChromeProfiles.evidence([other,Row("River")],request:request)?.contains("not checked") == true)
        #expect(ChromeProfiles.evidence([Row("River",checked:true)],request:request)?.contains("is checked") == true)
        #expect(ChromeProfiles.evidence([other,Row("River",checked:true)],request:request) == nil)
        #expect(ChromeProfiles.evidence([other,Row("River")],request:"draw a river") == nil)
    }
    @Test func selectOnlyAnExactUniqueEnabledMatch() async {
        let tests:[([Row],ChromeProfiles.Outcome)] = [
            ([Row("River East")],.missing), ([Row("North"),Row("RIVER")],.selected),
            ([Row("River"),Row("River ")],.ambiguous), ([Row("River",enabled:false)],.unavailable),
            ([Row("River",checked:true)],.current)
        ]
        for (rows,expected) in tests {
            let menu = Menu(rows)
            let result = await ChromeProfiles.choose("river",in:menu,until:.now.advanced(by:.seconds(1)))
            #expect(result == expected)
            #expect(menu.presses == (result == .selected ? 1 : 0))
        }
    }

    @Test func neverRetryAnUnverifiedPressOrUseAnInactiveMenu() async {
        for reason in ["unverified","rejected","inactive","access","changed"] {
            let menu = Menu([Row("River")])
            switch reason {
            case "inactive": menu.failure = .inactive
            case "access": menu.failure = .access
            case "changed": menu.failure = .changed
            case "rejected": menu.accepts = false
            default: menu.verify = false
            }
            let outcome = await ChromeProfiles.choose("River",in:menu,until:.now.advanced(by:.milliseconds(100)))
            #expect(menu.presses == (menu.failure == nil ? 1 : 0))
            #expect(outcome != .current && outcome != .selected)
        }
    }
    @MainActor @Test func launchAndSpokenFollowupAreLocalAndTransient() async {
        let name = "local.desktopassistant.test.profile." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName:name) }
        let store = SettingsStore(defaults:UserDefaults(suiteName:name)!)
        _ = store.set("effectSound","0")
        _ = store.set("localFast","1")
        var actions:[LocalRequest] = []
        let session = ComposerSession(run:{ request in
            actions.append(request)
            if case .chromeProfile = request { return .init("Switched Chrome profile",chromePID:99) }
            return .init("Opened Chrome",chromePID:99)
        },respond:{ _,_,_ in Issue.record("A local command reached the model"); return nil })
        session.canRecord = { true }
        for text in ["Open Chrome","Use my River account", "Select River"] {
            session.mode = .transcribing
            session.acceptTranscript(text,ask:true,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
            await session.waitForTask()
            #expect(session.recentChrome == 99 && session.draft.isEmpty)
            session.clearTray()
        }
        #expect(actions.count == 3 && actions.first == .app("Google Chrome"))
        session.stop()
        #expect(session.recentChrome == nil)
    }
}
#endif
