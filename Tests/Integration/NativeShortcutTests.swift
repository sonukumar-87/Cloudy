#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantCore
import AssistantScreenText
@testable import DesktopAssistant

struct NativeShortcutTests {
    @Test func explicitGenericBrowserKeepsWebTasksLocal() throws {
        let site = try #require(URL(string:"https://example.org/Arts?ref=Cloudy#Part2"))
        for prefix in ["the browser", "web browser", "my web browser", "the default browser"] {
            let visit = "In \(prefix), open example.org/Arts?ref=Cloudy#Part2"
            #expect(InstantCommand.parse(visit) == .website(.init(browser:nil,url:site)))
            let search = "Open \(prefix) and search for NASA satellite photos"
            #expect(InstantCommand.parse(search) == .search(.init(browser:nil,query:"NASA satellite photos",video:false)))
            #expect(BrowserSearch.parse("Search YouTube for C++ in \(prefix)") ==
                    .init(browser:nil,query:"C++",video:true))
        }
        for words in ["Search for a train", "In the browser, search my mail for receipts",
                      "Open the browser then search for these files", "In the browser, search for NASA in Chrome",
                      "In Firefox, search for NASA in the browser", "In the browser, search for NASA then copy it"] {
            #expect(BrowserSearch.parse(words) == nil, Comment(rawValue:words))
        }
        #expect(BrowserDestination.parse("In the browser, open example.org in Chrome") == nil)
        #expect(BrowserDestination.parse("In the browser, open example.org then copy") == nil)
    }

    @Test func websiteKeepsOneExactRecipientAndLiteralPath() throws {
        let raw="example.org/Guide?color=Blue&view=Dark#Part2"
        let expected=try #require(URL(string:"https://"+raw))
        for host in NativeShortcut.Host.allCases where host.browser {
            for name in host.names {
                for prompt in ["Visit "+raw+" in "+name,
                               "In "+name+", open "+raw,
                               "In "+name+" go to "+raw,
                               "Open "+name+" and go to "+raw,
                               "Launch "+name+", visit https://"+raw,
                               "Please open "+raw+" using "+name+" for me."] {
                    let command=try #require(InstantCommand.parse(prompt),Comment(rawValue:prompt))
                    #expect(command == .website(.init(browser:host,url:expected)))
                    #expect(RecentAction.instant(command) == .openWebsite)
                }
            }
        }
        let ordinary=try #require(BrowserDestination.parse("Go to example.org!"))
        #expect(ordinary.browser == nil && ordinary.url.absoluteString=="https://example.org")
        #expect(BrowserDestination.parse("Visit https://my-project.app") != nil)
    }

    @Test func literalWebPunctuationSurvivesDictationAndLocalHandoff() throws {
        for raw in ["example.org#Step.","https://example.org/Hello!", "example.org/?task=Done."] {
            let target = try #require(LocalRequest.directAddress(raw))
            #expect(BrowserDestination.parse("Open "+raw)?.url == target)
            #expect(LocalRequest.parse("Open "+raw) == .website(target))
        }
        for name in ["photo.heic.", "com.apple.Notes.", "org.mozilla.firefox.", "Budget.numbers."] {
            #expect(BrowserDestination.parse("Open "+name) == nil)
            #expect(LocalRequest.parse("Open "+name) == nil)
        }
        #expect(BrowserDestination.parse("Open Amazon.com.")?.url.host?.lowercased() == "amazon.com")
    }

    @Test func websiteDoesNotResolveAFilenameOrPartOfARequest() {
        for prompt in ["Open Budget.pdf in Safari","Open Notes.app in Chrome","Visit example.com and read the page",
                       "Visit http://example.org","Open https://name@example.org in Safari",
                       "Visit private.local","Open Calendar","Go to example.org in Notes","Open -wrong.org in Chrome",
                       "Open Firefox and visit example.org in Chrome","Open example.org and open another tab",
                       "In Chrome, open example.org in Safari","In Firefox, open example.org and read it",
                       "Explain how to visit example.org","Do not visit example.org","Open example.org in the background",
                       "Go to example.org\nOpen Mail","Search for example.org","Open http://localhost:3000",
                       "Open file:///tmp/example.txt","Visit \"example.org\""] {
            #expect(BrowserDestination.parse(prompt)==nil,Comment(rawValue:prompt))
        }
    }

    @MainActor @Test func scopedWebsiteLaunchCannotUseTheSystemBrowser() async throws {
        let site=try #require(BrowserDestination.parse("Open example.org in Chrome"))
        await #expect(throws:AgentFailure.blocked) {
            _=try await InstantCommand.website(site).run(allowBrowserActivation:false)
        }
        await #expect(throws:AgentFailure.blocked) {
            _=try await InstantCommand.website(site).run(allowBrowserActivation:true,
                repeatingTarget:FocusLease(pid:72,window:2,bounds:nil,focus:1))
        }
    }

    @Test func directBrowserSearchBindsRecipientAndQueryTogether() throws {
        for host in NativeShortcut.Host.allCases where host.browser {
            for name in host.names {
                let phrase="NASA satellite photos"
                let requests=["Open "+name+" and search "+phrase,
                              "In "+name+", search for "+phrase,
                              "Open "+name+", search "+phrase,
                              "Open "+name+", and search "+phrase,
                              "Cloudy, could you launch "+name+" and then search for "+phrase+"?",
                              "Search for "+phrase+" in "+name+" please."]
                for request in requests {
                    let plan=try #require(BrowserSearch.parse(request),Comment(rawValue:request))
                    #expect(plan.browser==host && plan.query==phrase && !plan.video)
                    #expect(InstantCommand.parse(request) == .search(plan))
                    #expect(plan.url.absoluteString=="https://www.google.com/search?q=NASA%20satellite%20photos")
                }
            }
        }
        let quoted=try #require(BrowserSearch.parse("Open Chrome and search YouTube for “C++ & stars and planets”"))
        #expect(quoted.browser == .chrome && quoted.video)
        #expect(quoted.url.absoluteString=="https://www.youtube.com/results?search_query=C%2B%2B%20%26%20stars%20and%20planets")
        let clip=try #require(BrowserSearch.parse("Open Chrome and search for NASA on YouTube"))
        #expect(clip.browser == .chrome && clip.video && clip.query=="NASA")
        let web=try #require(BrowserSearch.parse("Search the web for weather in Paris"))
        #expect(web.browser==nil && web.query=="weather in Paris")
    }

    @Test func screenReferencesAndCompoundRequestsStayOutOfDirectSearch() {
        for text in ["Search for orchids","Search Notes for receipts","Search this page for NASA",
                     "Search Google Drive for payroll","Search Google for invoices in Apple Mail",
                     "Open Chrome and search Google Photos for receipts",
                     "Open Chrome, search for “Budget.PDF”","Search Google for invoices in Gmail",
                     "Open Chrome and search for what is on screen","Open Chrome, open Safari and search NASA",
                     "Open Chrome and search NASA satellite photos then explain the first photo",
                     "Open Chrome and search for these photos","Open Chrome and search for this",
                     "Open Chrome and search for payroll in Notes","Open Chrome and search for NASA in Safari",
                     "In Chrome, search for NASA in Safari","In Firefox, search for this page",
                     "Search for pizza in the current tab","Open Safari and search in my history",
                     "Search Google for photos in a new tab","Search Google for it","Search for this in Chrome",
                     "Open Chrome and search for NASA in the background","Open Chrome and search for the selected text",
                     "Search Google for my clipboard","Don't open Chrome and search for this",
                     "Type open Chrome and search NASA","Open Chrome and search https://example.org",
                     "Open Chrome then search Notes for receipts","Open Chrome and search for “planets” then read them"] {
            #expect(BrowserSearch.parse(text)==nil,Comment(rawValue:text))
        }
    }

    @MainActor @Test func searchCannotActivateABrowserWhenWindowBound() async throws {
        let search=try #require(BrowserSearch.parse("Open Chrome and search NASA satellite photos"))
        await #expect(throws:AgentFailure.blocked) {
            _=try await InstantCommand.search(search).run(allowBrowserActivation:false)
        }
    }

    @Test func countingTabsSkipsSelectionWhileAdjacentTabsRequireIt() throws {
        for action in [NativeShortcut.newTab,.closeTab,.nextTab,.previousTab] {
            var reads=0
            let before=try #require(BrowserTabState.nativeStrip(pid:42,window:17,count:30,action:action) {
                reads+=1
                return 29
            })
            let delta=action == .newTab ? 1:action == .closeTab ? -1:0
            let after=try #require(BrowserTabState.nativeStrip(pid:42,window:17,count:30+delta,action:action) {
                reads+=1
                return action == .nextTab ? 0:28
            })
            #expect(reads == (delta==0 ? 2:0))
            #expect(before.confirms(action,after:after))
            #expect(!before.confirms(action,after:before))
        }
    }

    @MainActor private final class Application:ShortcutApplication {
        let processIdentifier:pid_t
        let bundleIdentifier:String?
        var activations=0
        var acceptsActivation=true
        init(_ pid:pid_t,_ host:NativeShortcut.Host) {
            processIdentifier=pid
            bundleIdentifier=host.rawValue
        }
        func activateForShortcut()->Bool {
            activations+=1
            return acceptsActivation
        }
    }

    private func newTab(pid:pid_t,key:String="t",row:Int=2,checked:Bool=false)->LiveMenu.Item {
        .init(pid:pid,indices:[2,row],path:["File","New Tab"],binding:.init(key,modifiers:0),
              checked:checked,identity:row,enabled:true)
    }

    @MainActor @Test func namedNewTabWaitsForExactlyOneBrowserThenUsesItsLiveBinding() async throws {
        let safari=Application(41,.safari),chrome=Application(42,.chrome)
        guard case let .shortcut(action,target)=InstantCommand.parse("Open a new tab in Chrome.") else {
            Issue.record("Expected the native shortcut path")
            return
        }
        var front=safari
        var waits=0
        let request=NativeShortcut.Request(action:action,app:target)
        let recipient=try await request.recipient(allowActivation:true,focused:{front},running:{host in
            #expect(host == .chrome)
            return [chrome]
        },wait:{_ in
            waits+=1
            if waits==2 {front=chrome}
        })
        #expect(recipient === chrome && waits==2)
        #expect(chrome.activations==1 && safari.activations==0)
        let remapped=newTab(pid:42,key:"h")
        var retries=0
        let menu=try await action.menu(pid:recipient.processIdentifier,first:.init(items:[],complete:false,bindings:[])) {
            retries+=1
            return .init(items:[newTab(pid:41),remapped],complete:true,bindings:[remapped.binding!])
        }
        #expect(retries==1 && menu.observed==remapped)
        #expect(menu.observed?.binding?.lines=="hold command\npress h\nrelease")
    }

    @MainActor @Test func yieldingComposerDoesNotForceAScreenRequestOrReopenTheBrowser() async throws {
        let chrome=Application(42,.chrome)
        for goal in ["Open a new tab","In Chrome, open a new tab","Zoom in","Focus the address bar"] {
            let request=try #require(NativeShortcut.request(goal))
            var reads=0
            let recipient=try await request.recipient(allowActivation:false,focused:{
                reads+=1
                if reads==1 {throw AgentFailure.inactive}
                return chrome
            },running:{_ in Issue.record("Already focused");return []},wait:{_ in})
            #expect(recipient === chrome && reads==2)
        }
        #expect(chrome.activations==0)
    }

    @MainActor @Test func unsafeOrAmbiguousTargetsCannotAcquireFocus() async throws {
        let notes=Application(41,.notes),chrome=Application(42,.chrome),other=Application(43,.chrome)
        for goal in ["New tab","Close this tab in Chrome","In Chrome go back","New document in Pages"] {
            let request=try #require(NativeShortcut.request(goal))
            await #expect(throws:InstantCommand.Fallback.self) {
                try await request.recipient(allowActivation:true,focused:{notes},running:{_ in Issue.record("Unexpected switch");return [chrome]})
            }
        }
        let request=try #require(NativeShortcut.request("Open a new tab in Chrome"))
        await #expect(throws:AgentFailure.privateInput) {
            try await request.recipient(allowActivation:true,focused:{throw AgentFailure.privateInput},running:{_ in [chrome]})
        }
        await #expect(throws:AgentFailure.inactive) {
            try await request.recipient(allowActivation:true,focused:{notes},running:{_ in [chrome,other]})
        }
        await #expect(throws:InstantCommand.Fallback.self) {
            try await request.recipient(allowActivation:true,focused:{notes},running:{_ in [notes]})
        }
        #expect(chrome.activations==0 && other.activations==0 && notes.activations==0)
    }

    @MainActor @Test func namedBrowserRequiresPermissionToChangeTheForeground() async throws {
        let safari=Application(41,.safari),chrome=Application(42,.chrome)
        let request=try #require(NativeShortcut.request("Open a new tab in Chrome"))
        await #expect(throws:InstantCommand.Fallback.self) {
            try await request.recipient(allowActivation:false,focused:{safari},running:{_ in
                Issue.record("A foreground switch was not authorized")
                return [chrome]
            })
        }
        var front=safari
        let target=try await request.recipient(allowActivation:true,focused:{front},running:{_ in
            front=chrome
            return [chrome]
        })
        #expect(target === chrome && chrome.activations==0 && safari.activations==0)
    }

    @MainActor @Test func activationFailureTimeoutAndFocusTheftNeverRetryOrRedirect() async throws {
        let safari=Application(41,.safari),chrome=Application(42,.chrome),other=Application(43,.chrome)
        let request=try #require(NativeShortcut.request("In Chrome, make another tab"))
        chrome.acceptsActivation=false
        await #expect(throws:AgentFailure.inactive) {
            try await request.recipient(allowActivation:true,focused:{safari},running:{_ in [chrome]},wait:{_ in Issue.record("Activation refused")})
        }
        chrome.acceptsActivation=true
        await #expect(throws:AgentFailure.inactive) {
            try await request.recipient(allowActivation:true,focused:{safari},running:{_ in [chrome]},wait:{_ in})
        }
        var front=safari
        await #expect(throws:AgentFailure.stale) {
            try await request.recipient(allowActivation:true,focused:{front},running:{_ in [chrome]},wait:{_ in front=other})
        }
        #expect(chrome.activations==3 && safari.activations==0 && other.activations==0)
    }

    @MainActor @Test func partialOrConflictingMenusCannotAuthorizeDefaultKeys() async throws {
        let tab=newTab(pid:42)
        let partial=LiveMenu.Catalog(items:[tab],complete:false,bindings:[tab.binding!])
        let complete=LiveMenu.Catalog(items:[tab],complete:true,bindings:[tab.binding!])
        let menu=try await NativeShortcut.newTab.menu(pid:42,first:complete) {
            Issue.record("Complete menus should not be scanned twice before dispatch")
            return partial
        }
        #expect(menu.observed==tab)
        for scan in [partial,.init(items:[tab,newTab(pid:42,row:3)],complete:true,bindings:[]),
                     .init(items:[newTab(pid:42,checked:true)],complete:true,bindings:[]),
                     .init(items:[],complete:true,bindings:[tab.binding!])] {
            await #expect(throws:InstantCommand.Fallback.self) {
                try await NativeShortcut.newTab.menu(pid:42,first:scan) {scan}
            }
        }
        await #expect(throws:AgentFailure.stale) {
            try await NativeShortcut.newTab.menu(pid:42,first:partial) {
                .init(items:[],complete:true,bindings:[])
            }
        }
    }

    @Test func completeRequestsProduceOneBalancedChord() throws {
        let examples:[(String,NativeShortcut,String)] = [
            ("Open the new tab.",.newTab,"t"),
            ("Cloudy, open the new tab",.newTab,"t"),
            ("Hey Cloudy, could you please make another tab for me?",.newTab,"t"),
            ("Open another tab",.newTab,"t"),
            ("Create a new tab",.newTab,"t"),
            ("Zoom in",.zoomIn,"equal"),
            ("Zoom out once",.zoomOut,"minus"),
            ("Reset the zoom",.resetZoom,"0"),
            ("Focus the address bar",.location,"l"),
            ("Select the location bar",.location,"l"),
            ("Go to the search bar",.location,"l"),
            ("Put the cursor in the address bar",.location,"l"),
            ("Focus the search field",.location,"l"),
            ("Focus on the URL bar",.location,"l"),
            ("Open the find bar",.find,"f"),
            ("Find on this page",.findPage,"f"),
            ("Find on the page",.findPage,"f"),
            ("Find in this document",.findDocument,"f"),
            ("Make a new note",.newNote,"n"),
            ("Create a new document",.newDocument,"n")
        ]
        for (request,shortcut,key) in examples {
            let command = try #require(InstantCommand.parse(request),Comment(rawValue:request))
            #expect(command == .shortcut(shortcut),Comment(rawValue:request))
            let parsed = try CommandParser.parse(try #require(command.lines),size:.init(width:400,height:300),pointer:.zero)
            #expect(parsed.map(\.kind) == [.hold,.press,.release])
            #expect(parsed.map(\.name) == ["command",key,""])
        }
    }

    @Test func neverExtractsCommandsFromContentOrModifiedGoals() {
        for goal in [
            "Don't open a new tab","Do not zoom in","Never close this tab","Please don't find",
            "Type open the new tab","Write “make another tab”","Explain how to zoom in",
            "Find the new tab","Search for open a new tab","Find pizza on this page",
            "In Safari, open a new tab","Open a new tab in Chrome","Open Chrome and make another tab",
            "Open a new incognito tab","Open the new tab in the background","Open another tab and search",
            "Open two new tabs","Open the tab","Go back two pages","Switch to tab 3",
            "Zoom in twice","Zoom to 150%","Zoom in on the photo","Reset zoom to 75%",
            "Focus the search bar on this page","Select the address bar and paste",
            "Close all tabs","Close that window","Close the other tab","Open a new tab\nand wait",
            "Underline the heading on screen without editing","Draw a line under the selected words"
        ] {
            #expect(NativeShortcut.words(goal).flatMap(NativeShortcut.parse) == nil,Comment(rawValue:goal))
        }
    }

    @Test func requiresMatchingFocusedApplication() {
        #expect(InstantCommand.parse("Open the new tab in Chrome") == .shortcut(.newTab,target:.chrome))
        #expect(InstantCommand.parse("In Safari, open a new tab") == .shortcut(.newTab,target:.safari))
        #expect(InstantCommand.parse("Open a new tab in Notes") == nil)
        #expect(InstantCommand.parse("In Chrome type open a tab") == nil)
        #expect(NativeShortcut.Host(rawValue:"com.google.Chrome.helper") == nil)
        #expect(NativeShortcut.Host(rawValue:"com.apple.Terminal") == nil)
        #expect(NativeShortcut.request("New tab")?.plan(for:nil) == nil)
        for app in [NativeShortcut.Host.chrome,.firefox,.safari,.edge,.brave,.chromium] {
            #expect(NativeShortcut.request("Open another tab")?.plan(for:app) == .newTab)
            #expect(NativeShortcut.request("Zoom in")?.plan(for:app) == .zoomIn)
            #expect(NativeShortcut.request("Create a new note")?.plan(for:app) == nil)
            #expect(NativeShortcut.request("Underline selected text")?.plan(for:app) == nil)
        }
        for app in [NativeShortcut.Host.notes,.pages,.textEdit] {
            for goal in ["New tab","Close tab","Go back","Select the location bar","Zoom in","Find on page"] {
                #expect(NativeShortcut.request(goal)?.plan(for:app) == nil,Comment(rawValue:goal))
            }
        }
        #expect(NativeShortcut.request("Cloudy, in Google Chrome, make another tab")?.plan(for:.chrome) == .newTab)
        #expect(NativeShortcut.request("Open a new tab in Safari")?.plan(for:.safari) == .newTab)
        #expect(NativeShortcut.request("In Chrome open a new tab")?.plan(for:.safari) == nil)
        #expect(NativeShortcut.request("Open Chrome and make another tab")?.plan(for:.chrome) == nil)
        #expect(NativeShortcut.request("Make a new note")?.plan(for:.textEdit) == nil)
        #expect(NativeShortcut.request("Make a new document")?.plan(for:.notes) == nil)
    }

    @MainActor @Test func tabReceiptStopsOnAWindowSwitchOrLostForeground() async throws {
        let before=try #require(BrowserTabState(pid:42,window:9,count:1,selected:0))
        var reads=0
        let confirmed=try await before.verify(.newTab,read:{pid in
            reads+=1
            return BrowserTabState(pid:pid,window:reads==1 ? 10:9,count:2,selected:1)
        },check:{})
        #expect(!confirmed && reads==1)
        var active=true
        await #expect(throws:AgentFailure.stale) {
            try await before.verify(.newTab,read:{pid in
                active=false
                return BrowserTabState(pid:pid,window:9,count:2,selected:1)
            },check:{if !active {throw AgentFailure.stale}})
        }
    }

    @MainActor @Test func aReplacementWindowCannotRedirectAShortcutToTheAgent() async throws {
        let target=FocusLease(pid:42,window:9,bounds:nil,focus:1)
        for replacement in [FocusLease(pid:42,window:10,bounds:nil,focus:1),
                            FocusLease(pid:43,window:9,bounds:nil,focus:1)] {
            await #expect(throws:AgentFailure.stale) {
                try await InstantCommand.nextTab.routeInput(allowBrowserActivation:true,repeatingTarget:nil) {
                    try NativeShortcut.requireWindow(target,pid:replacement.pid,window:replacement.window)
                    throw InstantCommand.Fallback.needsAgent
                }
            }
        }
    }

    @MainActor @Test func unreadableTabStripCannotHideAWindowSwitch() async throws {
        let before=try #require(BrowserTabState(pid:42,window:9,count:3,selected:0))
        var reads=0
        await #expect(throws:AgentFailure.stale) {
            try await BrowserTabState.verifyForeground(.nextTab,before:before,read:{pid in
                reads+=1
                return reads==1 ? nil : BrowserTabState(pid:pid,window:9,count:3,selected:1)
            },current:{
                FocusLease(pid:42,window:reads==1 ? 10:9,bounds:nil,focus:1)
            })
        }
        #expect(reads==1)
    }

    @MainActor @Test func uncheckableTabActionCannotSupplyARepeatReceipt() async throws {
        for before in [nil,BrowserTabState(pid:42,window:9,count:3,selected:nil),
                       BrowserTabState(pid:42,window:9,count:1,selected:0)] {
            let confirmed=try await BrowserTabState.verifyForeground(.nextTab,before:before,read:{_ in
                Issue.record("A later strip cannot supply the missing baseline")
                return nil
            },current:{FocusLease(pid:42,window:9,bounds:nil,focus:1)})
            #expect(!confirmed)
        }
    }

    @MainActor @Test func firstContradictoryTabChangeEndsVerification() async throws {
        let before=try #require(BrowserTabState(pid:42,window:9,count:3,selected:0))
        func tabs(_ count:Int,_ selected:Int?) -> BrowserTabState? {
            BrowserTabState(pid:42,window:9,count:count,selected:selected)
        }
        for (action,wrong,later) in [(NativeShortcut.nextTab,tabs(3,2),tabs(3,1)),
                                     (.previousTab,tabs(3,1),tabs(3,2)),
                                     (.nextTab,tabs(4,1),tabs(3,1)),
                                     (.closeTab,tabs(1,nil),tabs(2,nil))] {
            var reads=0
            let confirmed=try await before.verify(action,read:{_ in
                reads+=1
                return reads==1 ? wrong:later
            },check:{})
            #expect(!confirmed && reads==1)
        }
    }

    @MainActor @Test func delayedTabSelectionCanChangeChildFocusInTheOriginalWindow() async throws {
        let before=try #require(BrowserTabState(pid:42,window:9,count:3,selected:2))
        var reads=0
        let verified=try await BrowserTabState.verifyForeground(.nextTab,before:before,read:{pid in
            reads+=1
            if reads==1 {return before}
            return BrowserTabState(pid:pid,window:9,count:3,selected:reads==2 ? nil:0)
        },current:{FocusLease(pid:42,window:9,bounds:nil,focus:reads)})
        #expect(verified && reads==3)
    }

    @Test func tabCountAndSelectionBelongToOneWindowAndCannotBeReplayed() throws {
        func tabs(_ count:Int,_ selected:Int?,_ window:Int=9)->BrowserTabState {
            BrowserTabState(pid:88,window:window,count:count,selected:selected)!
        }
        #expect(BrowserTabState(pid:88,window:9,count:1,selected:1)==nil)
        #expect(!tabs(1,0).canCheck(.closeTab))
        #expect(!tabs(2,nil).canCheck(.nextTab))
        #expect(tabs(1,0).confirms(.newTab,after:tabs(2,1)))
        #expect(!tabs(1,0).confirms(.newTab,after:tabs(2,1,10)))
        #expect(!tabs(1,0).confirms(.newTab,after:tabs(3,1)))
        #expect(tabs(2,nil).confirms(.closeTab,after:tabs(1,0)))
        #expect(!tabs(3,1).confirms(.previousTab,after:tabs(3,2)))
        #expect(!tabs(3,1).confirms(.nextTab,after:tabs(3,1)))
        #expect(tabs(3,2).confirms(.nextTab,after:tabs(3,0)))
        #expect(tabs(3,0).confirms(.previousTab,after:tabs(3,2)))
    }

    @Test func editorActionsAlwaysRequireAnObservation() throws {
        for (goal,key) in [("Select all","a"),("Copy the selection","c"),("Bold the selected text","b"),
                           ("Italicize selected words","i"),("Underline the selection","u"),("Undo","z"),("Redo","z")] {
            #expect(InstantCommand.parse(goal) == nil)
            let plan = try #require(NativeShortcut.request(goal)?.plan(for:.textEdit))
            #expect(plan.needsObservation)
            #expect(plan.lines?.hasSuffix("press \(key)\nrelease") == true)
        }
        #expect(NativeShortcut.redo.lines == "hold command\nhold shift\npress z\nrelease")
        #expect(NativeShortcut.previousTab.lines == "hold command\nhold shift\npress left_bracket\nrelease")
        #expect(NativeShortcut.nextTab.lines == "hold command\nhold shift\npress right_bracket\nrelease")
    }
}
#endif
