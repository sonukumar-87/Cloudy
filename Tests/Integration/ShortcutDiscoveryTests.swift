#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantScreenText
@testable import DesktopAssistant
@testable import AssistantCore

@MainActor struct ShortcutDiscoveryTests {
    /// Counts menu reads separately from full observations and input.
    @MainActor private final class MenuProbe:ShortcutMenuWorld {
        let desktop=SimulatedDesktop()
        var owner=FocusLease(pid:89,window:1,bounds:CGRect(x:-1000,y:0,width:1000,height:800),focus:2)
        var inventory=LiveMenu.Catalog(items:[],complete:true,bindings:[])
        var duringScan:(()->Void)?
        var failure:AgentFailure?
        var owners=0
        var scans=0
        var interrupted:Bool {desktop.interrupted}
        func shortcutOwner() async throws -> (app:String,lease:FocusLease) {
            owners+=1
            if let failure {throw failure}
            return (desktop.app,owner)
        }
        func shortcutCatalog(pid:pid_t,goal:String) async -> LiveMenu.Catalog {
            #expect(pid==owner.pid)
            scans+=1
            duringScan?()
            return inventory
        }
        func observe() async throws -> AgentFrame {try await desktop.observe()}
        func validate(_ frame:AgentFrame) throws {try desktop.validate(frame)}
        func execute(_ command:DesktopCommand,on frame:AgentFrame) async throws -> String {
            try await desktop.execute(command,on:frame)
        }
        func review(_ commands:[DesktopCommand],on frame:AgentFrame) async throws {
            try await desktop.review(commands,on:frame)
        }
        func release() {desktop.release()}
    }

    private func item(_ path:[String],_ raw:String="p",mods:Int=8,row:Int=1,checked:Bool=false,
                      pid:pid_t=89,enabled:Bool=true)->LiveMenu.Item {
        LiveMenu.Item(pid:pid,indices:Array(repeating:3,count:path.count-1)+[row],path:path,
                      binding:.init(raw,modifiers:mods),checked:checked,identity:row,enabled:enabled,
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
            #expect(result.outcome == .answer && world.frames==1) // Adapter without the menu-only capability.
            #expect(world.performed.isEmpty)
        }
    }
    @Test func shortcutAnswerNeedsOnlyTheLiveMenu() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=MenuProbe()
            world.desktop.missing=true
            world.inventory = .init(items:[item(["Tools","Orbit"],"o",checked:true)],complete:true,bindings:[])
            let loop=AgentLoop(world:world,store:store){_,_,_ in throw CredentialIssue.missing}
            let result=try await loop.run("What is the keyboard shortcut for Orbit?",spoken:true)
            #expect(result.outcome == .answer && result.answer=="Tools › Orbit  O")
            #expect(result.steps==1 && result.calls==0 && result.verification==nil)
            #expect(result.operations.isEmpty && !result.drew)
            #expect(loop.firstRecipient==world.owner && loop.checkpoint.lastApplication=="Example")
            #expect(world.scans==1 && world.owners==2 && world.desktop.frames==0)
            #expect(world.desktop.performed.isEmpty && world.desktop.reviewed==0)
        }
    }
    @Test func uncertainShortcutReadsFallBackToAFreshObservation() async throws {
        try await AgentLoopTests().usingStore {store in
            let old=item(["Tools","Orbit"],"o")
            let other=item(["View","Orbit"],"v",row:2)
            for catalog in [LiveMenu.Catalog(items:[old],complete:false,bindings:[]),
                            .init(items:[old],complete:true,bindings:[],timedOut:true),
                            .init(items:[old,other],complete:true,bindings:[]),
                            .init(items:[item(["Tools","Orbit"],"o",pid:90)],complete:true,bindings:[]),
                            .init(items:[item(["Tools","Orbit"],"o",enabled:false)],complete:true,bindings:[]),
                            .init(items:[item(["Tools","Orbit"],"")],complete:true,bindings:[]),
                            .init(items:[],complete:true,bindings:[])] {
                let world=MenuProbe()
                world.inventory=catalog
                world.desktop.catalog=[other]
                let loop=AgentLoop(world:world,store:store){_,_,_ in throw CredentialIssue.missing}
                let result=try await loop.run("Shortcut for Orbit",spoken:false)
                #expect(result.answer=="View › Orbit  V" && result.calls==0)
                #expect(world.scans==1 && world.desktop.frames==1 && world.desktop.performed.isEmpty)
            }
        }
    }
    @Test func menuAnswerCannotSurviveAChangedRecipientOrLostAccess() async {
        await AgentLoopTests().usingStore {store in
            for failure in [AgentFailure.stale,.permissions,.privateInput,.interrupted] {
                let world=MenuProbe()
                world.inventory = .init(items:[item(["Tools","Orbit"],"o")],complete:true,bindings:[])
                world.duringScan={ [unowned world] in
                    switch failure {
                    case .stale:
                        world.owner=FocusLease(pid:89,window:1,bounds:world.owner.bounds,focus:3)
                    case .interrupted:world.desktop.interrupted=true
                    default:world.failure=failure
                    }
                }
                let loop=AgentLoop(world:world,store:store){_,_,_ in throw CredentialIssue.missing}
                await #expect(throws:failure) {try await loop.run("Shortcut for Orbit",spoken:false)}
                #expect(loop.firstRecipient==nil && loop.callCount==0)
                #expect(world.scans==1 && world.desktop.frames==0 && world.desktop.performed.isEmpty)
            }
        }
    }
    @Test func clarificationDuringMenuReadDiscardsTheOriginalAnswer() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=MenuProbe()
            world.inventory = .init(items:[item(["Tools","Orbit"],"o")],complete:true,bindings:[])
            let loop=AgentLoop(world:world,store:store){_,input,emit in
                #expect(input.text.contains("describe the label"))
                emit("finish [answer] Sample 1.",0)
                return nil
            }
            world.duringScan={ [unowned loop] in loop.clarify("instead describe the label") }
            let result=try await loop.run("Shortcut for Orbit",spoken:true)
            #expect(result.answer=="Sample 1." && result.calls==1)
            #expect(world.scans==1 && world.desktop.frames==1 && world.desktop.performed.isEmpty)
        }
    }
    @Test func repeatsAndRequestsForActionUseNormalObservation() async throws {
        try await AgentLoopTests().usingStore {store in
            for repeatQuestion in [false,true] {
                let world=MenuProbe()
                world.inventory = .init(items:[item(["Tools","Orbit"],"o")],complete:true,bindings:[])
                world.desktop.catalog=world.inventory.items
                let loop=AgentLoop(world:world,store:store,preferLocal:true){_,_,_ in throw CredentialIssue.missing}
                world.desktop.afterCommand={_,w in w.catalog=[item(["Tools","Orbit"],"o",checked:true)]}
                let result=try await loop.run(repeatQuestion ? "Shortcut for Orbit":"Choose Orbit",spoken:false,
                                              repeatingTarget:repeatQuestion ? world.owner:nil)
                #expect(result.calls==0 && world.scans==0 && world.desktop.frames>0)
                #expect(world.desktop.performed.map(\.name)==(repeatQuestion ? []:["menu"]))
            }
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
