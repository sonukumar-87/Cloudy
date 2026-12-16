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
    @Test func aLastRowOutsideTheMenuBudgetCannotProveUniqueness() {
        let first=item(["Format","Emphasis"],"b",mods:0,row:4)
        let last=item(["Format","Bold"],"b",mods:0,row:119)
        // One single-row menu and three full 120-row menus precede this one.
        // Seven of the last eight rows fit. The eighth might bind the same key.
        for priority in [false,true] {
            let end=LiveMenu.menuSliceEnd(offset:112,count:120,priority:priority,visited:473)
            #expect(end==119)
            #expect(!LiveMenu.unambiguous(first,in:[first],complete:end==120))
            let exact=LiveMenu.menuSliceEnd(offset:112,count:120,priority:priority,visited:472)
            #expect(exact==120)
            #expect(LiveMenu.unambiguous(first,in:[first],complete:exact==120))
            #expect(!LiveMenu.unambiguous(first,in:[first,last],complete:exact==120))
        }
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
    @Test func localizedCommandsKeepTheirSafetyChecksAfterRemapping() {
        for (root,label) in [("ファイル","閉じる"),("ファイル","現在のファイルを削除"),("編集","削除"),
                             ("檔案","關閉"),("檔案","將目前檔案丟到垃圾桶"),("編輯","刪除")] {
            let action=item([root,label],"k",mods:3)
            #expect(!action.offered && !action.backgroundEligible)
        }
        let actions=["コピー","カット","ペースト","取り消す","やり直す"].map {item(["編集",$0],"g",mods:0)}
            + ["拷貝","剪下","貼上","還原","重做"].map {item(["編輯",$0],"g",mods:0)}
        for action in actions {
            #expect(action.offered && action.needsEditorContext && !action.backgroundEligible)
        }
        #expect(!item(["ファイル","閉じる"],"w",mods:0).offered)
        #expect(!item(["編集","コピー"],"c",mods:0).backgroundEligible)
        #expect(!item(["檔案","打開⋯"],"o",mods:0).backgroundEligible)
        #expect(item(["編集","すべてを選択"],"a",mods:0).needsEditorContext)
        #expect(item(["編輯","全選"],"a",mods:0).needsEditorContext)
        let safe=item(["再生","プレイリストを繰り返し再生"],"g",mods:0)
        for goal in ["","コピー"] {
            #expect(WindowMenuSurface.options(actions+[safe],pid:89,goal:goal)==[safe])
        }
    }
    @Test func localizedEditorAndFileActionsKeepTheSameSemanticsWhenRemapped() {
        for path in [["Arquivo","Salvar"],["Arquivo","Salvar como…"],["ファイル","保存"],
                     ["ファイル","別名で保存…"],["Arquivo","Abrir Recentes","Example"],
                     ["Arquivo","Mais","Documentos Recentes","Draft"]] {
            let action=item(path,"g",mods:3)
            #expect(!action.offered && !action.backgroundEligible)
        }
        for label in ["Colar","Desfazer","Refazer"] {
            let action=item(["Editar",label],"k",mods:0)
            #expect(action.offered && action.needsEditorContext && !action.backgroundEligible)
        }
        for label in ["Fett","Kursiv","Unterstrichen","Negrito","Itálico","Sublinhado"] {
            let action=item(["Format",label],"k",mods:0)
            #expect(action.offered && action.needsEditorContext)
        }
    }
    @Test func recentDocumentsAndPlaylistTitlesStayPrivateAtAnyDepth() {
        for branch in ["最近使った項目を開く","打開最近使用過的檔案","ウインドウ","視窗","Playlist","プレイリスト","播放列表"] {
            for path in [[branch,"Draft"],["File",branch,"Draft"],["File","More",branch+"…","Draft"]] {
                let row=item(path,"d",mods:0)
                #expect(!row.offered && !row.backgroundEligible)
                #expect(LiveMenu.choices([row],pid:89,goal:"Draft",includeBindings:true).isEmpty)
            }
        }
    }
    @Test func menuResolutionRechecksTheExactInactiveRecipientBeforeDelivery() throws {
        let selected=WindowWorkspace.Choice(id:10,pid:89,name:"Document")
        let sibling=WindowWorkspace.Choice(id:11,pid:89,name:"Document")
        var current=selected, active=false, deliveries=[Int]()
        func attempt(_ change:() -> Void) throws {
            try LiveMenu.submitBehind(expected:selected,recipient:{
                guard !active else {throw WindowWorkspace.Failure.foreground}
                return current
            },resolve:{
                change()
                return 42
            },press:{deliveries.append($0)})
        }
        #expect(throws:WindowWorkspace.Failure.stale) {try attempt {current=sibling}}
        #expect(throws:WindowWorkspace.Failure.stale) {try attempt {}}
        current=selected
        #expect(throws:WindowWorkspace.Failure.foreground) {try attempt {active=true}}
        #expect(deliveries.isEmpty)
        active=false
        try attempt {}
        #expect(deliveries==[42])
    }
    @Test func cancellationDuringFinalMenuCheckPreventsDelivery() async {
        let task=Task { @MainActor in
            var pressed=false
            do {
                try LiveMenu.submitBehind(expected:10,recipient:{
                    withUnsafeCurrentTask { $0?.cancel() }
                    return 10
                },resolve:{42},press:{_ in pressed=true})
                Issue.record("Expected cancellation before pressing the menu")
            } catch is CancellationError {
                #expect(!pressed)
            } catch {
                Issue.record(error)
            }
        }
        await task.value
    }
    @Test func unconfirmedMenuDeliveryIsNeverReplayed() {
        var presses=0
        #expect(throws:WindowWorkspace.Failure.uncertain) {
            try LiveMenu.submitBehind(expected:10,recipient:{10},resolve:{42}) { _ in
                presses+=1
                throw WindowWorkspace.Failure.uncertain
            }
        }
        #expect(presses==1)
    }
}
#endif
