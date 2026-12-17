#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
@testable import AssistantCore
@testable import DesktopAssistant

struct LiveMenuTests {
    private func option(_ title:String,_ parents:[String]=["Edit"],key:String?=nil,
                        mods:Int=0,checked:Bool=false,enabled:Bool=true,pid:pid_t=89,
                        identity:Int=12,index:Int=2)->LiveMenu.Item {
        .init(pid:pid,indices:parents.indices.map{$0+2}+[index],path:parents+[title],
              binding:.init(key,modifiers:mods),checked:checked,identity:identity,enabled:enabled)
    }

    @Test func commandMenuMarksTheCorrectActionAfterReordering() {
        let zoom=option("Zoom In",["View"],key:"=")
        let other=option("Zoom Out",["View"],key:"-",index:3)
        #expect(LiveMenu.render([zoom]).contains("⌘"))
        let prompt=LiveMenu.render([other,zoom],actionsOnly:true,lastDelivered:zoom)
        #expect(!prompt.contains("⌘"))
        #expect(prompt.contains("menu #2 \"View › Zoom In\" [last action sent, check result]"))
        let different=option("Zoom In",["View"],key:"=",pid:456)
        #expect(!LiveMenu.render([different],actionsOnly:true,lastDelivered:zoom).contains("last action"))
    }

    @Test func tabMenuUsesOnlyTheNamedEnabledItemInTheLiveBranch() {
        let tab=option("New Tab",["File"],key:"t")
        let previous=option("Select Previous Tab",["Tab"])
        let next=option("Show Next Tab",["Window"])
        let list=[tab,previous,next]
        #expect(LiveMenu.directTab(.newTab,items:list,pid:89)==tab)
        #expect(LiveMenu.directTab(.previousTab,items:list,pid:89)==previous)
        #expect(LiveMenu.directTab(.nextTab,items:list,pid:89)==next)
        #expect(LiveMenu.directTab(.newTab,items:list,pid:2)==nil)
        #expect(LiveMenu.directTab(.newTab,items:list+[tab],pid:89)==nil)
        #expect(LiveMenu.directTab(.closeTab,items:[option("Close Tab",["File"])],pid:89)==nil)
        for item in [option("New Tab",["History"]),option("New Tab",["File","Other"]),
                     option("New Tab",["File"],enabled:false),option("New Tab",["File"],checked:true)] {
            #expect(LiveMenu.directTab(.newTab,items:[item],pid:89)==nil)
        }
    }

    @MainActor @Test func windowShortcutRequiresAUniqueEligibleMenuInThatBrowser() throws {
        let target=WindowWorkspace.Choice(id:19,pid:89,name:"Google Chrome",bundle:"com.google.Chrome")
        let tab=option("New Tab",["File"],key:"t")
        let other=option("New Tab",["File"],key:"t",index:4)
        func direct(_ goal:String,_ items:[LiveMenu.Item])->String? {
            WindowMenuSurface.menuPlan(goal:goal,target:target,catalog:items,offered:[tab])
        }
        let goal="Open a new tab in Chrome in the background"
        let plan=try #require(direct(goal,[tab]))
        #expect(try WindowPlan.parse(plan).actions == [.press(4001)])
        #expect(direct(goal,[tab,other])==nil)
        #expect(direct("Open a new tab in Safari",[tab])==nil)
        #expect(direct("Open a tab and search",[tab])==nil)
        #expect(direct(goal,[option("New Tab",key:"t",enabled:false)])==nil)
        #expect(direct(goal,[option("New Tab",key:"t",pid:77)])==nil)
    }

    @Test func localizedSaveAndPasteStayOffBackgroundMenus() {
        for title in ["すべてを保存","変更を保存"] {
            #expect(!option(title,key:"s").offered)
        }
        for title in ["ペーストしてスタイルを合わせる","ペーストしてスタイルを一致させる","Colar e Ajustar Estilo","Colar sem Formatação"] {
            let action=option(title,key:"v")
            #expect(!action.backgroundEligible && action.needsEditorContext)
        }
    }
    @Test func currentMenuRecheckPrefersAXForNewConflictsOrIncompleteScans() {
        let item=option("Make Symbol",key:"k")
        let other=option("Other Command",key:"k",index:3)
        #expect(LiveMenu.unambiguous(item,in:[item],complete:true))
        #expect(!LiveMenu.unambiguous(item,in:[item,other],complete:true))
        #expect(!LiveMenu.unambiguous(item,in:[item],complete:false))
        #expect(!LiveMenu.unambiguous(item,in:[other],complete:true))
        #expect(LiveMenu.unambiguous(item,in:[item,option("Something",key:"k",mods:1,index:6)],complete:true))
    }
    @Test func remappedNativeMenuNamesAndAlternateChords() throws {
        let custom=option("Show Next Tab",["Tab"],key:"h",mods:3)
        #expect(LiveMenu.index(of:.nextTab,in:[custom],pid:89)==0)
        #expect(LiveMenu.index(of:.previousTab,in:[option("Select Previous Tab")],pid:89)==0)
        #expect(LiveMenu.index(of:.italic,in:[option("Italic")],pid:89)==0)
        #expect(LiveMenu.index(of:.bold,in:[option("Bold")],pid:89)==0)
        #expect(LiveMenu.index(of:.bold,in:[option("Bold All")],pid:89)==nil)
        func recognized(_ lines:String,for action:NativeShortcut) throws -> Bool {
            var seen=LiveMenu.Chord()
            let commands=try CommandParser.parse(lines,size:CGSize(width:10,height:10),pointer:.zero)
            return commands.contains {seen.matches($0,action:action,menus:[custom],offered:[custom],pid:89)}
        }
        #expect(try recognized("hold ctrl\npress tab\nrelease",for:.nextTab))
        #expect(try recognized("hold control\nhold shift\npress tab\nrelease",for:.previousTab))
        #expect(try !recognized("hold control\nhold shift\npress tab\nrelease",for:.nextTab))
        #expect(try recognized("hold command\nhold shift\nhold option\npress h\nrelease",for:.nextTab))
        #expect(try !recognized("hold command\nrelease\npress t",for:.newTab))
        #expect(try !recognized("hold command\npress right_bracket\nrelease",for:.nextTab))
        #expect(try recognized("hold command\npress right_bracket\nrelease",for:.forward))
    }
    @Test func implicitCommandLayoutAndKeyRelease() throws {
        for m in 0...7 {
            let binding=try #require(LiveMenu.Binding("K",modifiers:m))
            #expect(binding.names.contains("command"))
            #expect(binding.names.contains("shift") == (m & 1 != 0))
            #expect(binding.names.contains("option") == (m & 2 != 0))
            #expect(binding.names.contains("control") == (m & 4 != 0))
            let actions=try CommandParser.parse(binding.lines,size:.init(width:1,height:1),pointer:.zero)
            #expect(actions.last?.kind == .release)
            #expect(actions.dropLast().last?.name=="k")
            #expect(actions.filter{$0.kind == .hold}.count==binding.names.count)
        }
        #expect(LiveMenu.Binding("x",modifiers:8)==nil)
        #expect(LiveMenu.Binding("x",modifiers:nil)==nil)
        #expect(LiveMenu.Binding("x\npress a",modifiers:0)==nil)
        #expect(LiveMenu.Binding("⇥",modifiers:0)==nil)
        #expect(LiveMenu.Binding("=",modifiers:0)?.lines.contains("press equal")==true)
    }
    @Test func changingTheActiveEditorsMenuChangesTheRecipeWithoutAnAppTable() throws {
        let one=option("Add Edit",["Sequence"],key:"k")
        let two=option("Add Edit",["Timeline"],key:"j",mods:3)
        let first=LiveMenu.choices([one,option("Toggle Track")],pid:89,goal:"Add an edit at the playhead")
        let second=LiveMenu.choices([two],pid:89,goal:"Add an edit at the playhead")
        #expect(try LiveMenu.select("1",in:first,pid:89).binding?.display=="⌘K")
        #expect(try LiveMenu.select("1",in:second,pid:89).binding?.display=="⌥⇧⌘J")
        #expect(!one.matches(two))
        let board=option("Group",["Arrange","Objects"],checked:true)
        let rows=LiveMenu.render(LiveMenu.choices([board],pid:89,goal:"Group my shapes"))
        #expect(rows.contains("Arrange › Objects › Group") && rows.contains("[checked]"))
        #expect(!rows.contains("⌘"))
        #expect(!board.matches(option("Group",["Arrange","Objects"])))
        #expect(!board.matches(option("Group",["Arrange","Objects"],checked:true,identity:13)))
    }
    @Test func existingShortcutsRespectCurrentBindingsAndLongFinalClauses() {
        let custom=option("New Tab",["File"],key:"h",mods:3)
        let other=option("New Tab Group",key:"t")
        let catalog=[other,option("New Tab",pid:90),custom]
        #expect(LiveMenu.index(of:.newTab,in:catalog,pid:89)==2)
        #expect(LiveMenu.index(of:.newTab,in:catalog+[custom],pid:89)==nil)
        #expect(LiveMenu.index(of:.newTab,in:[option("New Tab",enabled:false),other],pid:89)==nil)
        #expect(LiveMenu.index(of:.findPage,in:[option("Find…",key:"f")],pid:89)==0)
        let request=String(repeating:"Keep everything else as it was. ",count:90)+"Now group the objects."
        let group=option("Group Objects",["Arrange"],key:"g")
        // "New Tab Group" also contains the word "group". It should
        // never outrank the more specific final clause.
        #expect(LiveMenu.choices(catalog+[group],pid:89,goal:request)==[group,other])
    }
    @MainActor @Test func freshMenuGuidanceWinsAndCannotSuggestASecondDispatch() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.host = .chrome
            world.catalog=[option("New Tab",["File"],key:"h",mods:3)]
            let loop=AgentLoop(world:world,store:store){_,input,emit in
                #expect(!input.text.contains("press t\n"))
                if world.frames==1 {
                    #expect(input.text.contains("Use menu #1 once") && input.text.contains("⌥⇧⌘H"))
                    emit("menu #1\n",0)
                } else {
                    #expect(input.text.contains("Do not repeat the operation"))
                    emit("finish [done] New tab visible",0)
                }
                return nil
            }
            let result=try await loop.run("Open a new tab",spoken:true)
            #expect(result.completed && world.performed.count==1)
        }
    }
    @Test func skipPrivateDisabledAndForeignMenus() {
        let items=[option("New Tab",["File"],key:"t"),option("New Tab",enabled:false),
                   option("Open Notes",["History"]),option("Open Notes",["File","Open Recent"]),
                   option("New Tab",["Profiles"]),option("New Tab",pid:98),
                   option("team@example.test"),option("Notes.txt"),option("Delete Notes"),
                   option("New Tab\nopenApp Notes"),option("New Tab",["Window"]),option("https://example.test/page"),
                   option("New Tab",["Services"]),option("Purchase Notes"),option("My Notes",["Bookmarks"])]
        let choices=LiveMenu.choices(items,pid:89,goal:"New tab in Notes")
        #expect(choices == [items[0]])
        #expect(throws:AgentFailure.invalid) {try LiveMenu.select("2",in:choices,pid:89)}
        #expect(throws:AgentFailure.invalid) {try LiveMenu.select("1",in:choices,pid:90)}
        #expect(throws:AgentFailure.invalid) {try LiveMenu.select("1",in:[items[1]],pid:89)}
        let more=(0..<90).map{option("Arrange Shape Number \($0)",key:"o",index:$0)}
        let choices2=LiveMenu.choices(more,pid:89,goal:"Arrange shape")
        #expect(!choices2.isEmpty && choices2.count<=16)
        #expect(LiveMenu.render(choices2).utf8.count<1100)
    }
    @Test func addressesMustBelongToTheCurrentObservationAndCannotBeChainedToHeldInput() throws {
        let size=CGSize(width:1024,height:768)
        for line in ["menu 1","menu #0","menu #17","menu #-1","menu #01","menu #+3",
                     "menu #1 discard","menu #1.0","menu #१","menu File","menu ⌘X","hold shift\nmenu #1\nrelease",
                     "window","window fit","window left right","hold command\nwindow right\nrelease"] {
            #expect(throws:CommandError.self) {try CommandParser.parse(line,size:size,pointer:.zero)}
        }
        for placement in WindowPlacement.allCases {
            let commands=try CommandParser.parse("window "+placement.rawValue,size:size,pointer:.zero)
            #expect(commands.count==1 && commands[0].options["window"]==placement.rawValue)
        }
        var stream=CommandStream(repairFormatting:true)
        try stream.append("MENU # ")
        #expect(try stream.takeReady(size:size,pointer:.zero).isEmpty)
        try stream.append("12\nWINDOW top right\n")
        let ready=try stream.takeReady(size:size,pointer:.zero)
        #expect(ready.count==2 && ready[0].options["menu"]=="12" && ready[1].options["window"]=="top-right")
    }
    @MainActor @Test func promptIsScopedAndEveryNativeActionForcesFreshVerification() async throws {
        try await AgentLoopTests().usingStore {store in
            for command in ["menu #1","window right"] {
                let world=SimulatedDesktop()
                world.catalog=[option("Zoom to Selection",["View"],key:"j",mods:3),option("New Document",["Window"])]
                world.workArea=CGRect(x:-1000,y:0,width:1000,height:800)
                let loop=AgentLoop(world:world,store:store){_,input,emit in
                    if world.frames==1 {
                        #expect(input.text.contains("menu #1") && input.text.contains("View › Zoom to Selection"))
                        #expect(input.text.contains("⌥⇧⌘J") && !input.text.contains("New Document"))
                        #expect(input.text.contains("Placement fill"))
                        world.catalog=[]
                        if command=="window right" {world.windowBounds=CGRect(x:-500,y:0,width:500,height:800)}
                        emit(command+"\nclick\nfinish Unverified\n",0)
                    } else {
                        #expect(!input.text.contains("menu #1"))
                        emit("finish Verified",0)
                    }
                    return nil
                }
                let answer=try await loop.run("Zoom to selection",spoken:true)
                #expect(answer.answer=="Verified" && world.frames==2 && world.performed.count==1)
                #expect(world.prepares==1)
            }
        }
    }
    @MainActor @Test func anUnrelatedOrMissingMenuIdNeverFallsThroughToRawHotkey() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.catalog=[option("Zoom to Selection",["View"],key:"k")]
            let loop=AgentLoop(world:world,store:store){_,input,emit in
                if world.frames==1 {
                    #expect(!input.text.contains("menu #1"))
                    emit("menu #1\n",0)
                } else if world.frames==2 {
                    emit("press #1\n",0)
                } else {emit("finish Verified",0)}
                return nil
            }
            let result=try await loop.run("Activate the orange button",spoken:false)
            #expect(world.performed.count==1 && world.performed[0].options["element"]=="1")
            #expect(result.operations==["press"] && result.steps==2)
        }
    }
}
#endif
