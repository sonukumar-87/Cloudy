#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantCore
import AssistantScreenText
@testable import DesktopAssistant

struct NavigationShortcutTests {
    @Test func browserNavigationRequiresACompleteRequestAndMatchingHost() throws {
        for goal in ["Reload", "Refresh this page", "Reload the current tab", "Page down", "Scroll up half a page"] {
            let request = try #require(NativeShortcut.request(goal),Comment(rawValue:goal))
            #expect(InstantCommand.parse(goal) == .shortcut(request.action))
            for host in NativeShortcut.Host.allCases {
                #expect((request.plan(for:host) != nil) == host.browser)
            }
            #expect(request.plan(for:nil) == nil)
            #expect(InstantCommand.parse("In Safari, " + goal) == .shortcut(request.action,target:.safari))
            #expect(NativeShortcut.request(goal+" in Safari")?.plan(for:.chrome) == nil)
            #expect(InstantCommand.parse(goal+" in Notes") == nil)
        }
    }

    @Test func requestsWithExtraMeaningStayContextual() {
        for goal in ["Do not reload","Refresh all tabs","Reload ignoring cache","Refresh this page and scroll",
                     "Reload the project","What's the shortcut for Reload?", "Type “reload”","Refresh the selected text",
                     "Page down twice","Scroll up 3 pages","Scroll down by two pages","Next page","Go back a page",
                     "Scroll down half a page then click","Page up in Finder","Scroll down a page in the sidebar",
                     "Scroll down .1 page","Scroll down ,1 page","Reset zoom to .100%","Reset zoom to ,100%",
                     "Scroll half a page","Scroll up one page down","Scroll down to page 2","A little more"] {
            #expect(InstantCommand.parse(goal)==nil,Comment(rawValue:goal))
            #expect(NativeShortcut.request(goal)==nil,Comment(rawValue:goal))
        }
        #expect(InstantCommand.parse("Scroll up")?.lines == "scroll 460")
        #expect(InstantCommand.parse("Scroll down")?.lines == "scroll -460")
        #expect(InstantCommand.parse("Again") == .again)
        #expect(WindowDispatch.correctedTab("Actually, in Safari instead.",previous:"Refresh this page")==nil)
    }

    @MainActor private struct Focus:ShortcutApplication {
        let processIdentifier:pid_t=42
        let bundleIdentifier:String?
        func activateForShortcut() -> Bool {Issue.record("Relative request activated an app");return false}
    }

    @MainActor @Test func navigationNeverSwitchesRecipients() async throws {
        for goal in ["Reload","Scroll down a page"] {
            let request=try #require(NativeShortcut.request(goal+" in Safari"))
            let safari=Focus(bundleIdentifier:NativeShortcut.Host.safari.rawValue)
            for bundle in [NativeShortcut.Host.chrome.rawValue,"com.apple.mail","com.apple.TextEdit"] {
                await #expect(throws:InstantCommand.Fallback.self) {
                    try await request.recipient(allowActivation:true,focused:{Focus(bundleIdentifier:bundle)},
                                                running:{_ in [safari]},wait:{_ in})
                }
            }
            let result=try await request.recipient(allowActivation:false,focused:{safari},running:{_ in []})
            #expect(result.bundleIdentifier==safari.bundleIdentifier)
        }
    }

    private func item(_ label:String,key:String?="r",parent:String="View",index:Int=1,
                      pid:pid_t=42,enabled:Bool=true,checked:Bool=false) -> LiveMenu.Item {
        .init(pid:pid,indices:[3,index],path:[parent,label],binding:.init(key,modifiers:0),
              checked:checked,identity:index,enabled:enabled)
    }

    @MainActor @Test func reloadRequiresTheBrowsersOwnLiveBinding() async throws {
        for name in ["Reload","Reload Page","Reload This Page","Refresh"] {
            let row=item(name,key:"j")
            let scan=LiveMenu.Catalog(items:[row],complete:true,bindings:[try #require(row.binding)])
            let resolved=try await NativeShortcut.reload.menu(pid:42,first:scan) {scan}
            #expect(resolved.observed==row)
            #expect(resolved.observed?.binding?.display=="⌘J")
            #expect(!scan.defaultAvailable(.reload,pid:42))
            #expect(LiveMenu.index(of:.reload,in:[row],pid:42)==nil)
            #expect(LiveMenu.direct(name,catalog:[row],offered:[row],pid:42)==nil)
            #expect(LiveMenu.shortcutAnswer("Shortcut for "+name,catalog:[row],pid:42,app:"Fixture")?.hasSuffix("⌘J")==true)
        }
        #expect(NativeShortcut.reload.lines==nil)
        let row=item("Reload Page")
        let binding=try #require(row.binding)
        let partial=LiveMenu.Catalog(items:[row],complete:false,bindings:[binding])
        let retry=LiveMenu.Catalog(items:[item("Reload Page",key:"j")],complete:true,bindings:[])
        await #expect(throws:AgentFailure.stale) {
            try await NativeShortcut.reload.menu(pid:42,first:partial) {retry}
        }
    }

    @MainActor @Test func reloadCannotGuessCommandR() async throws {
        let row=item("Reload This Page")
        let key=try #require(row.binding)
        let rejected:[[LiveMenu.Item]]=[
            [],[item("Reply",parent:"Message")],[item("Reload",parent:"File")],
            [item("Reload Page…")],[item("Force Reload")],[item("Reload All Tabs")],
            [item("Reload",pid:55)],[item("Reload",checked:true)],[item("Reload",enabled:false)],
            [item("Reload",key:nil)],[row,item("Refresh",key:"j",index:2)],
            [row,item("Other",index:2)]
        ]
        var scans=rejected.map {LiveMenu.Catalog(items:$0,complete:true,bindings:$0.compactMap(\.binding))}
        scans.append(.init(items:[row],complete:true,bindings:[key,key]))
        scans.append(.init(items:[row],complete:false,bindings:[key]))
        for scan in scans {
            #expect(!scan.defaultAvailable(.reload,pid:42))
            await #expect(throws:InstantCommand.Fallback.self) {
                try await NativeShortcut.reload.menu(pid:42,first:scan) {scan}
            }
        }
    }

    @Test func scrollUsesVisibleTargetGeometryAndPreservesDirection() throws {
        let window=CGRect(x:100,y:100,width:800,height:600)
        let display=CGRect(x:0,y:0,width:1280,height:800)
        let pointer=CGPoint(x:200,y:200)
        for (goal,expected) in [("Page down",-510),("Page up",510),("Scroll down a full page",-510),
                                ("Scroll up half a page",255),("Scroll by half a page down",-255),
                                ("Scroll one page up",510),("Scroll down by half a page",-255)] {
            let plan=try #require(NativeShortcut.request(goal)?.plan(for:.safari),Comment(rawValue:goal))
            guard case .pageScroll(let page)=plan else {Issue.record("Expected a page gesture");continue}
            #expect(plan.lines==nil && plan.key==nil)
            let lines=try #require(page.lines(window:window,display:display,pointer:pointer))
            let commands=try CommandParser.parse(lines,size:display.size,pointer:pointer)
            #expect(commands.count==1 && commands.first?.kind == .scroll)
            #expect(commands.first?.numbers == [Double(expected),0])
            var chord=LiveMenu.Chord()
            let matched=chord.matches(commands[0],action:plan,menus:[],offered:[],pid:42)
            #expect(matched)
            #expect(page.lines(window:window,display:display,pointer:.zero)==nil)
            #expect(page.lines(window:.zero,display:display,pointer:pointer)==nil)
            #expect(page.lines(window:window,display:.infinite,pointer:pointer)==nil)
        }
        let clipped=CGRect(x:-800,y:-100,width:800,height:900)
        let other=CGRect(x:-600,y:400,width:700,height:700)
        let page=try #require(NativeShortcut.PageScroll(["page","down"]))
        #expect(page.lines(window:other,display:clipped,pointer:CGPoint(x:-100,y:450))=="scroll -340")
    }

    @Test func observedNavigationDoesNotInviteBlindKeysOrASecondDelivery() throws {
        let bounds=CGRect(x:-900,y:0,width:900,height:800)
        let lease=FocusLease(pid:42,window:8,bounds:bounds,focus:12)
        let ax=WindowText(lease:lease,nodes:[],partial:false)
        let space=PictureSpace(displayID:7,bounds:bounds,size:bounds.size)
        var frame=AgentFrame(space:space,time:0,image:Data(),ax:ax,app:"Safari",pointer:CGPoint(x:200,y:200))
        let reload=NativeShortcut.reload
        #expect(!reload.guidance(in:frame,attempted:false).contains("press r"))
        let command=item("Reload Page",key:"j")
        frame.menuItems=[command]
        frame.offeredMenus=[command]
        #expect(reload.guidance(in:frame,attempted:false).contains("Use menu #1 once"))
        frame.menuItems.append(item("Other",key:"j",index:2))
        #expect(!reload.guidance(in:frame,attempted:false).contains("Use menu"))
        let gesture=try #require(NativeShortcut.request("Scroll down half a page")?.plan(for:.safari))
        #expect(gesture.guidance(in:frame,attempted:false).contains("scroll -340"))
        for action in [gesture,reload] {
            #expect(action.guidance(in:frame,attempted:true).contains("Do not repeat"))
        }
    }

    @Test func tabGoalsNeverBecomeApplicationNames() {
        for goal in ["Open a new tab and search for maps", "Open another tab in Chrome",
                     "Open a new incognito tab", "Open two new tabs", "Open a tab", "Open new tab",
                     "Open tab in Firefox", "Open a blank tab and look up recipes"] {
            #expect(LocalRequest.parse(goal) == nil,Comment(rawValue:goal))
        }
        #expect(LocalRequest.parse("Open TablePlus") == .app("TablePlus"))
        #expect(LocalRequest.parse("Open Tab Manager") == .app("Tab Manager"))
        #expect(LocalRequest.parse("Open Guitar Tab Pro") == .app("Guitar Tab Pro"))
        #expect(LocalRequest.parse("Search for new tab") == .search("new tab"))
    }
}
#endif
