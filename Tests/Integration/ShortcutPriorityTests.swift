#if SWIFT_PACKAGE
import Carbon.HIToolbox
import Testing
import Foundation
import AssistantControl
import AssistantScreenText
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct ShortcutPriorityTests {
    private func item(_ label:String,key:String="k",menu:String="Fixture",checked:Bool=false,enabled:Bool=true)->LiveMenu.Item {
        .init(pid:89,indices:[3,4],path:[menu,label],binding:.init(key,modifiers:3),
              checked:checked,identity:984,enabled:enabled)
    }
    @Test func unmodifiedPrintableKeyNeverLeaksFromAMenu() throws {
        #expect(LiveMenu.Binding("+",modifiers:1)?.display=="⇧⌘+")
        #expect(LiveMenu.Binding("å",modifiers:2)?.key=="å")
        #expect(LiveMenu.Binding(nil,modifiers:8,virtualKey:kVK_ForwardDelete)==nil)
        #expect(LiveMenu.Binding("w",modifiers:8)==nil)
        #expect(LiveMenu.Binding("w",modifiers:9)==nil)
        #expect(LiveMenu.Binding("w",modifiers:16)==nil)
        #expect(LiveMenu.Binding("g",modifiers:12)?.lines=="hold control\npress g\nrelease")
        #expect(LiveMenu.Binding("g",modifiers:10)?.display=="⌥G")
        #expect(LiveMenu.Binding("g",modifiers:15)?.display=="⌃⌥⇧G")
        #expect(LiveMenu.Binding(nil,modifiers:4,virtualKey:kVK_RightArrow,glyph:0x65)?.display=="⌃⌘→")
        #expect(LiveMenu.Binding(nil,modifiers:12,virtualKey:kVK_Tab)?.display=="⌃⇥")
        #expect(LiveMenu.Binding(nil,modifiers:8,virtualKey:kVK_Return)==nil)
        #expect(LiveMenu.Binding(nil,modifiers:0,virtualKey:kVK_LeftArrow,glyph:0x65)==nil)
        #expect(LiveMenu.Binding(nil,modifiers:0,glyph:0x7F)==nil)
    }
    @Test func functionAndNavigationKeysSurviveTheRealCommandParser() throws {
        let keys=[kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,
                  kVK_F11,kVK_F12,kVK_F13,kVK_F14,kVK_F15,kVK_F16,kVK_F17,kVK_F18,kVK_F19,kVK_F20]
        for (i,k) in keys.enumerated() {
            let function=try #require(LiveMenu.Binding("",modifiers:8,virtualKey:k))
            #expect(function.lines=="press f\(i+1)")
            let result=try CommandParser.parse(function.lines,size:.init(width:1,height:1),pointer:.zero)
            #expect(result.count==1 && result[0].name=="f\(i+1)")
        }
        for code in [kVK_LeftArrow,kVK_RightArrow,kVK_UpArrow,kVK_DownArrow,kVK_Tab,kVK_Escape,kVK_PageUp,kVK_PageDown,kVK_Delete,
                     kVK_ANSI_KeypadEnter,kVK_Home,kVK_End,kVK_ForwardDelete] {
            let key=try #require(LiveMenu.Binding(nil,modifiers:3,virtualKey:code))
            let batch=try CommandParser.parse(key.lines,size:.init(width:1,height:1),pointer:.zero)
            #expect(batch.count==5 && batch[3].kind == .press && batch.last?.kind == .release)
        }
    }
    @Test func exactMenuLabelsWinWithoutAnAppSpecificRecipe() async throws {
        try await AgentLoopTests().usingStore {store in
            #expect(!store.enabled("localFast"))
            let profiles=AgentProfiles(owner:store.profile)
            let route=AgentRoute(store:store,profiles:profiles,custom:nil)
            for (label,key) in [("Ripple Edit","e"),("Add Marker","m"),("Snap to Guides","g"),("Group Layers","k")] {
                let world=SimulatedDesktop()
                world.catalog=[item(label,key:key)]
                world.afterCommand={ _,world in world.catalog=[item(label,key:key,checked:true)] }
                let loop=AgentLoop(world:world,store:store,route:route){_,_,_ in throw CredentialIssue.missing}
                let result=try await loop.run("Cloudy, please click on the "+label,spoken:true)
                #expect(result.completed && result.calls==0 && result.steps==1)
                #expect(world.performed.count==1 && world.performed[0].options["menu"]=="1")
            }
        }
    }
    @Test func neverGuessBetweenNamesOrAcceptAnInstructionTail() {
        let first=item("Ripple Edit")
        let other=item("Ripple Edit",key:"l",menu:"Timeline")
        for words in ["Edit","try Ripple Edit","Don't click Ripple Edit","click Ripple Edit and move this","click Ripple Edit twice"] {
            #expect(LiveMenu.direct(words,catalog:[first],offered:[first],pid:89)==nil)
        }
        #expect(LiveMenu.direct("Ripple Edit",catalog:[first,other],offered:[first],pid:89)==nil)
        #expect(LiveMenu.direct("Ripple Edit",catalog:[first],offered:[first],pid:90)==nil)
    }
    @Test func behindWindowUsesAddressedMenusOnly() {
        let good=item("Group Layers")
        let rows=WindowMenuSurface.options([good,item("New Window"),item("Share Layers"),item("Open…"),
            item("Cut"),item("Paste"),item("Edit",enabled:false),item("Close Window")],pid:89,goal:"")
        #expect(rows==[good])
        #expect(WindowMenuSurface.options([good],pid:12,goal:"Group Layers").isEmpty)
        #expect(BrowserTabState.tabRole("AXRadioButton",subrole:"AXTabButton"))
        #expect(!BrowserTabState.tabRole("AXRadioButton",subrole:""))
        #expect(!BrowserTabState.tabRole("AXButton",subrole:"AXTabButton"))
    }
    @Test func anExplicitMenuPathCanDisambiguateARepeatedLabel() {
        let first=item("Group",menu:"Timeline")
        let second=item("Group",key:"j",menu:"Arrange")
        let all=[first,second]
        for goal in ["In Example, choose Group from the Arrange menu", "Arrange > Group",
                     "Arrange->Group","Arrange › Group in Example","Please select Arrange › Group"] {
            let match=LiveMenu.direct(goal,catalog:all,offered:all,pid:89,app:"Example")
            #expect(match==2)
        }
        for goal in ["Group","Group in Other","Choose Group from the Edit menu","Arrange › Group then delete"] {
            #expect(LiveMenu.direct(goal,catalog:all,offered:all,pid:89,app:"Example")==nil)
        }
        let options=LiveMenu.choices(all,pid:89,goal:"Combine these layers",includeBindings:true)
        #expect(options.count==2)
        #expect(LiveMenu.direct("Combine these layers",catalog:all,offered:options,pid:89)==nil)
    }
    @Test func anAppToolbarCommandUsesTheMatchingShortcutButWebLinksNeverDo() async throws {
        let world=SimulatedDesktop()
        let choice=item("Group Layers",key:"g",menu:"Arrange")
        world.catalog=[choice]
        var frame=try await world.observe()
        frame.offeredMenus=[choice]
        let cmd=try #require(try CommandParser.parse("press #1",size:frame.space.size,pointer:frame.pointer).first)
        @MainActor func rewrite(role:String,app:String="local.fixture",partial:Bool=false,
                               disabled:Bool=false,goal:String="Group layers and then rotate",ancestor:String?=nil) -> DesktopCommand? {
            let target=WindowText.Node(path:"1.1",role:role,label:"Group Layers",state:disabled ? "disabled":"AXPress",
                                       bounds:CGRect(x:-990,y:4,width:80,height:80))
            var tree=[target]
            if let ancestor {tree.append(.init(path:"1",role:ancestor,label:"",state:"",bounds:nil))}
            let updated=AgentFrame(space:frame.space,time:frame.time,image:frame.image,
                      ax:WindowText(lease:frame.ax.lease,nodes:tree,partial:partial),
                      app:"Fixture",pointer:frame.pointer,menuItems:frame.menuItems,offeredMenus:[choice],bundleID:app)
            return LiveMenu.keyboardAlternative(cmd,in:updated,pointer:frame.pointer,goal:goal)
        }
        #expect(rewrite(role:"AXButton",ancestor:"AXToolbar")?.options["menu"]=="1")
        #expect(rewrite(role:"AXMenuItem",ancestor:"AXMenuBar")?.options["menu"]=="1")
        #expect(rewrite(role:"AXButton")==nil)
        #expect(rewrite(role:"AXMenuItem")==nil)
        #expect(rewrite(role:"AXMenuItem",goal:"Sort by date",ancestor:"AXMenuBar")==nil)
        #expect(rewrite(role:"AXLink")==nil)
        #expect(rewrite(role:"AXButton",app:"com.google.Chrome")==nil)
        #expect(rewrite(role:"AXButton",partial:true)==nil)
        #expect(rewrite(role:"AXButton",disabled:true,ancestor:"AXToolbar")==nil)
        #expect(rewrite(role:"AXButton",goal:"Sort by date",ancestor:"AXToolbar")==nil)
        frame.menuItems.append(item("Group Layers",key:"k",menu:"Layer"))
        #expect(rewrite(role:"AXButton",ancestor:"AXToolbar")==nil)
    }
    @Test func menuEquivalentWorksInAnAppThatHasNoBuiltinShortcutRecipe() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.catalog=[item("Zoom In",key:"u")]
            world.afterCommand={_,w in w.catalog=[item("Zoom In",key:"u",checked:true)]}
            let route=AgentRoute(store:store,profiles:AgentProfiles(owner:store.profile),custom:nil)
            let loop=AgentLoop(world:world,store:store,route:route) {_,_,_ in throw CredentialIssue.missing}
            let answer=try await loop.run("Increase page zoom",spoken:true)
            #expect(answer.calls==0 && answer.completed)
            #expect(world.performed.map(\.name)==["menu"])
        }
    }
    @Test func browserTabBarIsDistinctFromAnIdenticallyNamedButtonOnAPage() async throws {
        let world=SimulatedDesktop()
        let frame=try await world.observe()
        let menu=item("New Tab",key:"t",menu:"File")
        let press=try #require(try CommandParser.parse("press #1",size:frame.space.size,pointer:frame.pointer).first)
        @MainActor func alternative(insidePage:Bool,role:String="AXButton")->DesktopCommand? {
            var rows=[WindowText.Node(path:"1.2.3.1",role:role,label:"New Tab",state:"AXPress",bounds:.init(x:-986,y:4,width:82,height:55)),
                      WindowText.Node(path:"1.2.3",role:"AXTabGroup",label:"Tabs",state:"enabled",bounds:nil)]
            if insidePage {rows.append(.init(path:"1.2",role:"AXWebArea",label:"",state:"",bounds:nil))}
            let updated=AgentFrame(space:frame.space,time:frame.time,image:frame.image,ax:WindowText(lease:frame.ax.lease,nodes:rows,partial:true),
                                   app:"Google Chrome",pointer:frame.pointer,menuItems:[menu],offeredMenus:[menu],bundleID:"com.google.Chrome")
            return LiveMenu.keyboardAlternative(press,in:updated,pointer:updated.pointer,goal:"Open a new tab and go to my page")
        }
        #expect(alternative(insidePage:false)?.options["menu"]=="1")
        #expect(alternative(insidePage:true)==nil)
        #expect(alternative(insidePage:true,role:"AXMenuItem")==nil)
    }
}
#endif
