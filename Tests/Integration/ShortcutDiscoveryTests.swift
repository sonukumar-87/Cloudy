#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
@testable import DesktopAssistant
@testable import AssistantCore

@MainActor struct ShortcutDiscoveryTests {
    private func item(_ path:[String],_ raw:String="p",mods:Int=8,row:Int=1,checked:Bool=false)->LiveMenu.Item {
        LiveMenu.Item(pid:89,indices:Array(repeating:3,count:path.count-1)+[row],path:path,
                      binding:.init(raw,modifiers:mods),checked:checked,identity:row,enabled:true,
                      toolKey:LiveMenu.Binding.toolHint(raw,modifiers:mods))
    }
    @Test func bareToolsUseTheirExactMenuWithoutTyping() async throws {
        let push=item(["Tools","Solid Tools","Push/Pull"])
        let box=item(["Draw","Shapes","Rectangle"],"r",row:2)
        #expect(push.binding==nil && push.keyLabel=="P")
        #expect(LiveMenu.render([box]).contains("R, menu only"))
        #expect(!push.backgroundEligible)
        #expect(LiveMenu.direct("Switch to the push pull tool in SketchUp",catalog:[push,box],
                                offered:[push,box],pid:89,app:"SketchUp")==1)
        #expect(LiveMenu.direct("Choose Rectangle tool",catalog:[box],offered:[box],pid:89)==1)
        #expect(LiveMenu.direct("Use Rectangle to draw a house",catalog:[box],offered:[box],pid:89)==nil)
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.catalog=[box]
            world.afterCommand={_,w in w.catalog=[item(["Draw","Shapes","Rectangle"],"r",row:2,checked:true)]}
            let route=AgentRoute(store:store,profiles:AgentProfiles(owner:store.profile),custom:nil)
            let loop=AgentLoop(world:world,store:store,route:route){_,_,_ in throw CredentialIssue.missing}
            let outcome=try await loop.run("Choose the rectangle tool",spoken:true)
            #expect(outcome.completed && outcome.calls==0)
            #expect(world.performed.map(\.name)==["menu"])
        }
    }
    @Test func shortcutsAreAnswersAndNeverActions() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.catalog=[item(["Tools","Orbit"],"o",checked:true)]
            let loop=AgentLoop(world:world,store:store){_,_,_ in throw CredentialIssue.missing}
            let result=try await loop.run("What is the keyboard shortcut for Orbit?",spoken:true)
            #expect(result.answer.contains("Tools › Orbit  O") && result.calls==0)
            #expect(world.performed.isEmpty)
        }
    }
    @Test func anUnseenCompetitorCannotOwnTheSameChord() {
        let command=item(["Edit","Group"],"k",mods:0)
        let excluded=item(["File","Save"],"k",mods:0,row:2)
        #expect(!excluded.offered)
        #expect(!LiveMenu.unambiguous(command,in:[command,excluded],complete:true))
        let first=item(["View","Zoom"],"=",mods:1), second=item(["Edit","Other"],"+",mods:1,row:2)
        #expect(!LiveMenu.unambiguous(first,in:[first,second],complete:true))
        let unknown=LiveMenu.Catalog(items:[],complete:false,bindings:[])
        #expect(!unknown.defaultAvailable(.newTab,pid:89))
        let empty=LiveMenu.Catalog(items:[],complete:true,bindings:[])
        #expect(empty.defaultAvailable(.zoomIn,pid:89))
        let duplicate=LiveMenu.Catalog(items:[],complete:true,bindings:[.init("t",modifiers:0)!])
        #expect(!duplicate.defaultAvailable(.newTab,pid:89))
    }
    @Test func nestedMenusRetainAnExactPath() {
        var deep=item(["Tools","Shapes","Edit","Faces","Surface","Fillet"],"f",mods:1)
        deep.submenuIndices=[0,2,0,1]
        #expect(deep.offered)
        var other=deep
        other.submenuIndices=[0,1,0,1]
        #expect(!deep.matches(other))
        #expect(!LiveMenu.unambiguous(deep,in:[deep,other],complete:true))
        #expect(LiveMenu.direct("Tools > Shapes > Edit > Faces > Surface > Fillet",catalog:[deep],offered:[deep],pid:89)==1)
        let select=item(["Edit","Select All"],"a",mods:0)
        #expect(LiveMenu.direct("Select All",catalog:[select],offered:[select],pid:89)==1)
        #expect(select.needsEditorContext)
        #expect(LiveMenu.Binding("e\u{301}",modifiers:0)?.key=="é")
        #expect(LiveMenu.Binding("ß",modifiers:0)?.display=="⌘ß")
    }
    @Test func searchReranksAFreshPictureAndNeverDispatches() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let usual=(1...20).map {item(["Edit","Tool "+String($0)],"k",mods:0,row:$0)}
            world.catalog=usual+[item(["Draw","Isometric View"],"y",mods:0,row:50)]
            let loop=AgentLoop(world:world,store:store){_,input,emit in
                if world.frames==1 {
                    #expect(!input.text.contains("Isometric View"))
                    emit("menus isometric\nmenu #1\n",0)
                } else {
                    #expect(input.text.contains("menu #1") && input.text.contains("Isometric View"))
                    emit("finish [answer] It is in the Draw menu.",0)
                }
                return nil
            }
            _=try await loop.run("Which tool changes this perspective?",spoken:false)
            #expect(world.frames==2 && world.performed.isEmpty)
        }
        for invalid in ["menus #1","menus ","hold shift\nmenus zoom\nrelease","menus "+String(repeating:"z",count:101)] {
            #expect(throws:CommandError.self) {try CommandParser.parse(invalid,size:.init(width:32,height:32),pointer:.zero)}
        }
    }
    @Test func privateLocalizedItemsStayOutOfOffers() {
        for path in [["Ablage","Benutzte Dokumente","Example"],["Historique","Exemple"],["Édition","Supprimer"],
                     ["Ablage","Sichern"],["Archivo","Guardar"],["Window","Example"],["File","a/b"]] {
            #expect(!item(path,"s",mods:0).offered)
        }
        for label in ["Coller","Einsetzen","Pegar","Copiar"] {
            #expect(!item(["Edit",label],"v",mods:0).backgroundEligible)
        }
        let tab=item(["Window","Show Next Tab"],"]",mods:1)
        #expect(tab.offered && !tab.backgroundEligible)
        #expect(LiveMenu.index(of:.newTab,in:[item(["Fichier","Nouvel onglet"],"t",mods:0)],pid:89)==0)
    }
}
#endif
