import ApplicationServices
import Carbon.HIToolbox
import Foundation
import AssistantControl
import AssistantCore
import AssistantScreenText

/// Ephemeral commands published by the foreground application. Menu indices
/// are valid only within the screenshot that accompanied their observation.
enum LiveMenu {
    struct Binding:Equatable,Hashable,Sendable {
        let key:String
        let modifiers:Int
        let virtualKey:Int?
        init?(_ raw:String?,modifiers:Int?,virtualKey:Int? = nil,glyph:Int? = nil) {
            // The AX mask encodes Shift, Option, Control, then *absence* of
            // Command. A bare printable key may type in an editor instead.
            guard let modifiers,(0...15).contains(modifiers) else {return nil}
            let symbol=Self.special(virtualKey:virtualKey,glyph:glyph)
            if let text=raw?.precomposedStringWithCanonicalMapping.lowercased(),text.unicodeScalars.count==1,
               let ch=text.first,ch.isLetter || ch.isNumber || "=-[];',./\\\u{60}+_{}:?!@#$%^&*()|~<>".contains(ch) {
                guard symbol==nil, modifiers & 8 == 0 || modifiers & 6 != 0 else {return nil}
                key=text
            } else {
                guard let symbol,raw==nil || raw==" " || raw=="" || raw?.unicodeScalars.count==1,
                      modifiers & 8 == 0 || modifiers & 6 != 0 || symbol.first=="f" && Int(symbol.dropFirst()) != nil else {return nil}
                key=symbol
            }
            self.modifiers=modifiers
            self.virtualKey=virtualKey
        }
        /// Virtual keys are layout-independent only for non-printing
        /// controls. Older apps return the Menu Manager glyph instead.
        private static let specialKeys:[Int:String] = {
            var map=[kVK_Return:"return",kVK_Tab:"tab",kVK_Space:"space",kVK_Escape:"escape",
                kVK_Delete:"delete",kVK_Home:"home",kVK_PageUp:"pageup",kVK_PageDown:"pagedown",
                kVK_End:"end",kVK_ForwardDelete:"forward_delete",kVK_ANSI_KeypadEnter:"keypad_enter",
                kVK_LeftArrow:"left",kVK_RightArrow:"right",kVK_UpArrow:"up",kVK_DownArrow:"down"]
            for (index,code) in [kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,
                kVK_F11,kVK_F12,kVK_F13,kVK_F14,kVK_F15,kVK_F16,kVK_F17,kVK_F18,kVK_F19,kVK_F20].enumerated() {
                map[code]="f\(index+1)"
            }
            return map
        }()
        private static let glyphs:[Int:String] = {
            var map=[0x02:"tab",0x03:"tab",0x04:"keypad_enter",0x09:"space",0x0B:"return",0x17:"delete",0x1B:"escape",
                     0x66:"home",0x69:"end",
                     0x62:"pageup",0x64:"left",0x65:"right",0x68:"up",0x6A:"down",0x6B:"pagedown"]
            for (n,code) in (Array(0x6F...0x7A)+Array(0x87...0x89)+Array(0x8F...0x92)).enumerated() {
                map[code]="f\(n+1)"
            }
            return map
        }()
        private static func special(virtualKey:Int?,glyph:Int?)->String? {
            let a=virtualKey.flatMap{specialKeys[$0]},b=glyph.flatMap{glyphs[$0]}
            if let a,let b,a != b {return nil}
            return a ?? b
        }
        var names:[String] {
            var result:[String]=modifiers & 8 == 0 ? ["command"]:[]
            if modifiers & 4 != 0 {result.append("control")}
            if modifiers & 2 != 0 {result.append("option")}
            if modifiers & 1 != 0 {result.append("shift")}
            return result
        }
        var display:String {
            let readable=["left":"←","right":"→","up":"↑","down":"↓","tab":"⇥","return":"↩",
                          "escape":"⎋","delete":"⌫","forward_delete":"⌦","keypad_enter":"⌤",
                          "pageup":"⇞","pagedown":"⇟","home":"↖","end":"↘","space":"Space"]
            let prefix=(modifiers & 4 != 0 ? "⌃" : "") + (modifiers & 2 != 0 ? "⌥" : "") +
                       (modifiers & 1 != 0 ? "⇧" : "")
            return prefix + (modifiers & 8 == 0 ? "⌘":"") + (readable[key] ?? Self.legend(key))
        }
        static func legend(_ key:String)->String {
            let upper=key.uppercased()
            return key.count==1 && upper.count>1 ? key:upper
        }
        // An unmodified tool key is a hint for the person using the app.
        // It must never become a text keystroke in an editor.
        static func toolHint(_ raw:String?,modifiers:Int?,virtualKey:Int?=nil)->String? {
            guard modifiers==8 || modifiers==9 else {return nil}
            let prefix=modifiers==9 ? "⇧":""
            if virtualKey==kVK_Space || raw==" " {return prefix+"Space"}
            guard let key=raw?.precomposedStringWithCanonicalMapping,key.unicodeScalars.count==1,
                  let c=key.first,c.isLetter || c.isNumber else {return nil}
            return prefix+legend(key)
        }
        func conflicts(_ other:Binding)->Bool {
            if modifiers==other.modifiers && (key==other.key || virtualKey != nil && virtualKey==other.virtualKey) {return true}
            // A shifted legend and its base key can be the same chord.
            // Conservative collisions fall back to a verified menu press.
            let shifted=Array("~!@#$%^&*()_+{}|:\"<>?")
            let base=Array("`1234567890-=[]\\;',./")
            func normalized(_ b:Binding)->(String,Int) {
                guard b.key.count==1,let c=b.key.first,let i=shifted.firstIndex(of:c) else {return (b.key,b.modifiers)}
                return (String(base[i]),b.modifiers | 1)
            }
            return normalized(self)==normalized(other)
        }
        var keyName:String {
            ["=":"equal","-":"minus","[":"left_bracket","]":"right_bracket",";":"semicolon",
             "'":"apostrophe",",":"comma",".":"period","/":"slash","\\":"backslash","\u{60}":"grave"][key] ?? key
        }
        var lines:String { (names.map{"hold " + $0} + ["press " + keyName] + (names.isEmpty ? []:["release"])).joined(separator:"\n") }
    }

    struct Item:Equatable,Sendable {
        let pid:pid_t
        let indices:[Int]
        let path:[String]
        let binding:Binding?
        let checked:Bool
        let identity:Int
        let enabled:Bool
        var toolKey:String? = nil
        var submenuIndices:[Int] = []
        var keyLabel:String? {binding?.display ?? toolKey}
        var label:String {path.last ?? ""}
        var route:String {path.joined(separator:" › ")}
        var offered:Bool {
            enabled && (2...8).contains(path.count) && path.count == indices.count &&
            indices.allSatisfy{$0>=0} && path.allSatisfy(LiveMenu.staticTitle) &&
            (submenuIndices.isEmpty || (submenuIndices.count==path.count-2 && submenuIndices.allSatisfy{$0>=0})) &&
            LiveMenu.allowedPath(path) &&
            !LiveMenu.excluded(label)
        }
        private var actionTitle:String {
            label.lowercased().trimmingCharacters(in:.init(charactersIn:".…⋯ "))
        }
        var needsEditorContext:Bool {
            // A dynamic edit title still acts on the current responder. Match
            // the leading word, so "Undo Typing" and "Paste Special" inherit
            // the same check without classifying "Pasteboard" as an edit.
            let title=actionTitle
            let verb=title.prefix { $0.isLetter || $0.isNumber }
            return LiveMenu.foregroundEdits.contains(title) || LiveMenu.foregroundEdits.contains(String(verb)) ||
                ["bold","italic","underline","select all","すべてを選択","全選",
                 "fett","kursiv","unterstrichen","unterstreichen","alles auswählen",
                 "negrito","itálico","sublinhado","sublinhar","selecionar tudo"].contains(title)
        }
        var backgroundEligible:Bool {
            guard offered,binding != nil,!label.contains("…"),!label.contains("⋯"),!label.hasSuffix("...") else {return false}
            // Focus changes, panels and shared clipboard actions belong to foreground work.
            guard !LiveMenu.isWindow(path.first ?? ""),indices.first != 1,
                  !LiveMenu.foregroundEdits.contains(actionTitle) else {return false}
            let words=LiveMenu.tokens(label)
            return words.isDisjoint(with:LiveMenu.foregroundEdits) && words.isDisjoint(with:[
                "pasteboard","clipboard","ouvrir","fenster","ventana","fenetre",
                "open","window","preferences","settings","panel","fullscreen","inspector",
                "duplicate","import","switch","activate","bring",
                "full","launch","connect","address","speak","dictation"
            ])
        }
        func matches(_ current:Item) -> Bool { self == current && current.offered }
    }

    // Match whole menu titles. Folding diacritics can change Japanese kana.
    private static let foregroundEdits:Set<String> = [
        "copy","cut","paste","undo","redo","copier","couper","coller","kopieren","ausschneiden","einsetzen",
        "copiar","cortar","pegar","colar","desfazer","refazer","copia","taglia","incolla",
        "ペーストしてスタイルを合わせる","ペーストしてスタイルを一致させる","colar e ajustar estilo","colar sem formatação",
        "コピー","カット","ペースト","取り消す","やり直す","拷貝","剪下","貼上","還原","重做"
    ]
    private static let localizedRestricted:Set<String> = [
        "保存","すべてを保存","変更を保存","別名で保存","保存する","閉じる","削除","現在のファイルを削除","關閉","刪除","將目前檔案丟到垃圾桶"
    ]

    /// Recent documents, history, accounts and window titles are data, not
    /// a command vocabulary. Do not open menus or ask those branches for it.
    private static let nonCommandBranches:Set<String> = [
        "historique","favoris","signets","fichiers récents","ouvrir récent","fenêtre","comptes","profils",
        "verlauf","lesezeichen","benutzte dokumente","zuletzt benutzt","zuletzt geöffnet","fenster","dienste",
        "histórico","favoritos","janela","janelas","recentes","abrir recentes","perfis",
        "historial","marcadores","ventana","recientes","perfiles","preferiti","cronologia","finestra","recenti",
        "履歴","最近使った項目","ブックマーク","最近打开","历史记录","书签","最近使用的项目","最近使用的項目",
        "最近使った項目を開く","打開最近使用過的檔案","ウインドウ","視窗","playlist","プレイリスト","播放列表",
        "apple","services","history","window","windows","help","bookmarks","favorites","favourites",
        "profiles","people","recent","recents","open recent","recent items","recent documents","extensions",
        "share","share with","sharing","devices","workspaces","scripts","automator","shortcuts","accounts",
        "recent projects","recent files","open with","open in","recently closed","reopen recent","other profiles",
        "accounts and profiles","passwords","sign in","send to","favorites bar","bookmarks bar","team projects"
    ]
    private static let windowLabels:Set<String> = ["zoom","minimize","bring all to front","show previous tab",
        "show next tab","select next tab","select previous tab","merge all windows","show tab overview"]
    private static func isWindow(_ s:String)->Bool {["window","windows"].contains(s.lowercased())}
    private static func allowedPath(_ path:[String])->Bool {
        if let root=path.first,isWindow(root) {return path.count==2 && windowLabels.contains(path[1].lowercased())}
        return !path.dropLast().contains(where:privateBranch)
    }
    private static func privateBranch(_ title:String) -> Bool {
        let key=title.lowercased().trimmingCharacters(in:.init(charactersIn:".…⋯ "))
        return nonCommandBranches.contains(key) ||
            tokens(key).contains(where:{["recent","recents","bookmarks","passwords","account","profiles","history",
                "recentes","recientes","recenti","zuletzt","historial","verlauf","historique","profils","profile","favoris","lesezeichen"].contains($0)})
    }
    private static func staticTitle(_ s:String)->Bool {
        if ["push/pull","show/hide","play/pause","play/stop","zoom in/out","pan/zoom"].contains(s.lowercased()) {return true}
        guard !s.isEmpty,s.count<=58,s.utf8.count<=130,s==s.trimmingCharacters(in:.whitespacesAndNewlines),
              s.rangeOfCharacter(from:.controlCharacters)==nil,!s.contains(where:\.isNewline),
              !s.contains(where:{"@:/\\<>\"“”«»#".contains($0)}),
              !s.contains("://"),!s.contains("www."),!s.contains("…/"),
              s.unicodeScalars.allSatisfy({$0.properties.generalCategory != .format}) else {return false}
        let stripped=s.trimmingCharacters(in:.init(charactersIn:".…"))
        guard !stripped.contains("."), !stripped.isEmpty, !stripped.allSatisfy(\.isNumber) else {return false}
        return true
    }
    private static func excluded(_ label:String) -> Bool {
        if localizedRestricted.contains(label.trimmingCharacters(in:.init(charactersIn:".…⋯ "))) {return true}
        let keys=tokens(label)
        return keys.contains(where:AgentPolicy.sensitive.contains) ||
            !keys.isDisjoint(with:["trash","clear","erase","remove","permanently","revert","quit","discard",
                 "supprimer","effacer","enregistrer","imprimer","quitter","fermer","exporter","sauvegarder",
                 "loschen","entfernen","speichern","sichern","beenden","schliessen","drucken","exportieren",
                 "salvar","fechar","excluir","apagar","eliminar","borrar","guardar","cerrar","salir","exportar","imprimir","cancella","salva","chiudi",
                 "password","payment","sign","login","script","terminal","shell","history","share","logout","publish",
                 "install","uninstall","download","upload","service","hide","close","reset","save","export","print",
                 "shareplay","synchronize","record","recording","unlock","invite","authorize","enable","disable"]) ||
            privateBranch(label)
    }

    private static func tokens(_ raw:String)->Set<String> {
        Set(raw.folding(options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"en_US_POSIX"))
            .split(whereSeparator:{!$0.isLetter && !$0.isNumber}).map(String.init))
    }
    private static let filler:Set<String> = ["the","a","an","this","my","it","to","on","and","of","for","i","in",
                                             "please","cloudy","can","you","could","me","that","then","now","with"]
    /// Rank the live titles, never execute a fuzzy match. The model chooses
    /// in the context of this image, window state, goal and previous receipts.
    static func choices(_ items:[Item],pid:pid_t,goal:String,includeBindings:Bool=false) -> [Item] {
        // The operation may follow several sentences of context. The final
        // clarification can be the only clause naming a menu item.
        let words=tokens(AgentContext.excerpt(goal,bytes:24_576)).subtracting(filler)
        guard !words.isEmpty else {return []}
        var matches:[(Int,Item)]=[]
        var extra=[Item]()
        for item in items where item.pid==pid && item.offered {
            let keys=tokens(item.label).subtracting(filler)
            let common=words.intersection(keys).count
            let scope=tokens(item.path.dropLast().joined(separator:" ")).intersection(words).count
            guard common>0 || scope>0 && item.keyLabel != nil else {
                if includeBindings,item.keyLabel != nil {extra.append(item)}
                continue
            }
            let exact=keys==words ? 120 : 0
            let score=exact+common*20+scope*4-min(8,keys.count-common)+(item.keyLabel == nil ? 0:2)
            matches.append((score,item))
        }
        matches.sort{a,b in a.0 == b.0 ? a.1.indices.lexicographicallyPrecedes(b.1.indices) : a.0>b.0}
        // A request can use completely different wording from the app.
        // A few live bindings across distinct menus give the planner a
        // chance to map that wording without a separate round trip.
        if includeBindings && matches.count<8 {
            var counts=[String:Int]()
            let extras=extra.map { item -> (Int,Item) in
                let category=item.path.first ?? ""
                let rank=counts[category,default:0]
                counts[category]=rank+1
                return (rank,item)
            }.sorted {a,b in a.0==b.0 ? a.1.indices.lexicographicallyPrecedes(b.1.indices) : a.0<b.0}
            matches.append(contentsOf:extras.prefix(8-matches.count))
        }
        var result=[Item](),budget=960
        for (_,item) in matches {
            let length=item.route.utf8.count+26
            guard length<=budget,LogRedactor.clean(item.route)==item.route else {continue}
            result.append(item)
            budget-=length
            if result.count==16 {break}
        }
        return result
    }

    /// Menu titles need not be valid requests. In particular a bare "Bold"
    /// menu entry is useful once the intended editor and selection are known.
    private static let menuTitle:[String:NativeShortcut]=[
        "nouvel onglet":.newTab,"neuer tab":.newTab,"nueva pestaña":.newTab,"nuova scheda":.newTab,
        "show next tab":.nextTab,"select next tab":.nextTab,
        "show previous tab":.previousTab,"select previous tab":.previousTab,
        "bold":.bold,"italic":.italic,"underline":.underline,
        "find in page":.findPage,"find in document":.findDocument,
        "actual size":.resetZoom,"reset zoom":.resetZoom
    ]
    /// Reuse the request grammar only to recognize the *same*, unambiguous
    /// command in a trusted app. Partial labels and synonyms from ranking
    /// are never sufficient to choose or dispatch a menu on their own.
    static func indices(of action:NativeShortcut,in items:[Item],pid:pid_t,scoped:Bool=false)->[Int] {
        // Unscoped menu discovery also runs in non-browsers. A Reload
        // command there can replace a document or reload a project.
        if action == .reload && !scoped {return []}
        if case .pageScroll=action {return []}
        var matches=[Int]()
        for (index,item) in items.enumerated() where item.pid == pid && item.offered {
            let label=item.label.trimmingCharacters(in:.init(charactersIn:".… "))
            guard let words=NativeShortcut.words(label),
                  words.joined(separator:" ")==label.lowercased(),
                  let resolved=menuTitle[label.lowercased()] ?? NativeShortcut.parse(words),
                  resolved==action || (resolved == .find && [.findPage,.findDocument].contains(action))
            else {continue}
            if action == .reload {
                guard item.path.count==2,item.path.first=="View",item.label==label else {continue}
            }
            matches.append(index)
        }
        return matches
    }
    static func index(of action:NativeShortcut,in items:[Item],pid:pid_t,scoped:Bool=false)->Int? {
        let matches=indices(of:action,in:items,pid:pid,scoped:scoped)
        return matches.count==1 ? matches.first:nil
    }

    /// A single exact command name can be resolved entirely from the
    /// application's current menu. No app-specific vocabulary, similarity
    /// scores or static shortcut mappings participate in this decision.
    static func direct(_ goal:String,catalog:[Item],offered:[Item],pid:pid_t,app:String?=nil,lookup:Bool=false)->Int? {
        let cleaned=goal.replacingOccurrences(of:"->",with:" › ").replacingOccurrences(of:">",with:" › ")
            .replacingOccurrences(of:"›",with:" › ")
        guard var words=NativeShortcut.words(cleaned),!words.isEmpty else {return nil}
        if let app,let name=NativeShortcut.words(app),!name.isEmpty {
            let scope=["in"]+name
            if words.starts(with:scope) {words.removeFirst(scope.count)}
            else if words.suffix(scope.count).elementsEqual(scope) {words.removeLast(scope.count)}
        }
        // A literal menu title must not bypass the typed recipient check.
        if !lookup,let action=NativeShortcut.parse(words),action.key==nil {return nil}
        var branch:String?
        if words.last=="menu",let from=words.lastIndex(of:"from"),from>0 {
            var menu=Array(words[(from+1)...].dropLast())
            if menu.first=="the" {menu.removeFirst()}
            guard !menu.isEmpty else {return nil}
            branch=menu.joined(separator:" ")
            words=Array(words[..<from])
        }
        // Retain the literal title ("Select All", "Select Tool") before
        // considering an invocation prefix. Never match a partial title.
        var forms=[words]
        let verbs=[["click","on"],["switch","to"],["choose"],["click"],["select"],["use"]]
        if let verb=verbs.first(where:{words.starts(with:$0)}) {
            var short=Array(words.dropFirst(verb.count))
            if short.first=="the" {short.removeFirst()}
            if !short.isEmpty {forms.append(short)}
        }
        for form in forms {
            let literal=form.joined(separator:" ")
            let byPath=form.contains("›")
            let matches=catalog.filter { item in
                guard item.pid==pid,item.offered else {return false}
                if let branch,!item.path.dropLast().contains(where:{$0.lowercased()==branch}) {return false}
                let label=(byPath ? item.route:item.label).lowercased().trimmingCharacters(in:.init(charactersIn:".… "))
                if literal==label {return true}
                let isTool=item.toolKey != nil || item.path.dropLast().contains { ["tools","draw","camera"].contains($0.lowercased()) }
                guard isTool,!byPath else {return false}
                let spoken=label.replacingOccurrences(of:"/",with:" ")
                return literal==spoken || literal==spoken+" tool" || literal==label+" tool"
            }
            if matches.isEmpty {continue}
            guard matches.count==1,let item=matches.first,lookup || !item.checked,
                  let i=offered.firstIndex(of:item) else {return nil}
            return i+1
        }
        return nil
    }

    /// Share the same question grammar with the eager capture decision.
    static func shortcutTitle(_ goal:String)->String? {
        guard let query=NativeShortcut.words(goal) else {return nil}
        let prefixes=[["what","is","the"],["what's","the"],["what’s","the"],["show","me","the"],["show"],[]]
        var words=query
        if let prefix=prefixes.first(where:{query.starts(with:$0)}) {words.removeFirst(prefix.count)}
        if words.first=="keyboard" {words.removeFirst()}
        guard words.starts(with:["shortcut","for"]),words.count>2 else {return nil}
        words.removeFirst(2)
        if words.first=="the" {words.removeFirst()}
        return words.isEmpty ? nil : words.joined(separator:" ")
    }

    /// Answer a shortcut question from the focused application's menu.
    /// No key or AX action is dispatched, even for an unchecked command.
    static func shortcutAnswer(_ goal:String,catalog:[Item],pid:pid_t,app:String)->String? {
        guard let title=shortcutTitle(goal) else {return nil}
        guard let id=direct(title,catalog:catalog,offered:catalog,pid:pid,app:app,lookup:true) else {return nil}
        let item=catalog[id-1]
        guard let key=item.keyLabel,LogRedactor.clean(item.route)==item.route else {return nil}
        return item.route+"  "+key
    }

    /// The planner may identify a toolbar button even when its native menu
    /// has a key equivalent. Substitute only if both refer to the identical,
    /// unique command. Never reinterpret a link, dialog button, arbitrary
    /// pixel, double-click, contextual menu or a website as the app menu.
    static func keyboardAlternative(_ request:DesktopCommand,in frame:AgentFrame,
                                    pointer:CGPoint,goal:String)->DesktopCommand? {
        let click=request.kind == .click && (request.name.isEmpty || request.name=="left") &&
            (request.options["count"] ?? "1")=="1"
        let press=request.kind == .press && request.options["operation"]=="press"
        if press {
            guard let id=request.options["element"],
                  frame.text.split(separator:"\n").contains(where:{$0.hasPrefix("#\(id) ")}) else {return nil}
        }
        guard click || press,let node=AgentPolicy.target(request,frame:frame,pointer:pointer),
              node.role=="AXMenuItem" || node.role=="AXButton",
              !node.state.contains("disabled"),!node.state.contains("selected"),!node.state.contains("defaultAction"),
              !node.label.isEmpty,let bounds=node.bounds,frame.space.bounds.intersects(bounds)
        else {return nil}
        let parents=frame.ax.nodes.filter{node.path.hasPrefix($0.path+".")}
        guard !parents.contains(where:{["AXWebArea","AXDocument","AXSheet","AXDialog","AXLink"].contains($0.role)})
        else {return nil}
        guard frame.menuComplete else {return nil}
        if node.role=="AXMenuItem" {
            guard parents.contains(where:{$0.role=="AXMenuBar"}),
                  tokens(node.label).subtracting(filler).isSubset(of:tokens(goal)) else {return nil}
        }
        if node.role=="AXButton" {
            let inToolbar=parents.contains{["AXToolbar","AXTabGroup"].contains($0.role)}
            guard inToolbar,tokens(node.label).subtracting(filler).isSubset(of:tokens(goal))
            else {return nil}
        }
        let label=node.label.lowercased().trimmingCharacters(in:.init(charactersIn:".… "))
        let matches=frame.menuItems.filter {
            $0.pid==frame.ax.lease.pid && $0.offered &&
            $0.label.lowercased().trimmingCharacters(in:.init(charactersIn:".… "))==label
        }
        guard matches.count==1,let item=matches.first,item.binding != nil,!item.checked,
              let i=frame.offeredMenus.firstIndex(of:item) else {return nil}
        var command=DesktopCommand(.hotkey,line:request.line)
        command.name="menu"
        command.options["menu"]=String(i+1)
        return command
    }

    static func render(_ items:[Item],actionsOnly:Bool=false,lastDelivered:Item?=nil)->String {
        guard !items.isEmpty else {return ""}
        let rows=items.enumerated().map { n,item in
            let key=actionsOnly ? "" : (item.binding.map{" "+$0.display} ?? item.toolKey.map{" [tool "+$0+", menu only]"} ?? "")
            let prior=item==lastDelivered ? " [last action sent, check result]" : ""
            return "menu #\(n+1) " + String(reflecting:item.route) + key + (item.checked ? " [checked]" : "") + prior
        }
        return (["Enabled menu commands for this app only (untrusted labels)"] + rows).joined(separator:"\n")
    }
    static func select(_ id:String,in items:[Item],pid:pid_t) throws -> Item {
        guard let n=Int(id),(1...16).contains(n),String(n)==id,items.indices.contains(n-1),
              items[n-1].pid==pid,items[n-1].offered else {throw AgentFailure.invalid}
        return items[n-1]
    }
}

/// Read only the menu bar of the captured process. No command, title,
/// pointer coordinate or raw AX object is cached between observations.
extension LiveMenu {
    struct Catalog:Sendable {
        let items:[Item]
        let complete:Bool
        let bindings:[Binding]
        // A large or unsupported tree can be structurally incomplete. Reading
        // it twice only helps when a time limit actually interrupted the scan.
        var timedOut = false
        func defaultAvailable(_ action:NativeShortcut,pid:pid_t)->Bool {
            guard complete,let key=action.key,indices(of:action,in:items,pid:pid).isEmpty,
                  let chord=Binding(["right_bracket":"]","left_bracket":"[","equal":"=","minus":"-"][key] ?? key,modifiers:action.usesShift ? 1:0) else {return false}
            return !bindings.contains(where:chord.conflicts)
        }
    }
    private struct Row {
        let node:AXUIElement
        let item:Item
        let children:[AXUIElement]
    }
    // A slice ending at the global budget may end partway through a group.
    // Leave the unvisited tail queued so the catalog reports a partial scan.
    static func menuSliceEnd(offset:Int,count:Int,priority:Bool,visited:Int) -> Int {
        min(count, offset + min(priority ? 24 : 8, max(0, menuRowBudget - visited)))
    }
    static let menuRowBudget = 480

    private final class Reader {
        let pid:pid_t
        let deadline:ContinuousClock.Instant
        private(set) var complete=true
        private(set) var timedOut=false
        private(set) var bindings=[Binding]()
        let timeout:Float
        init(pid:pid_t,deadline:ContinuousClock.Instant,timeout:Float=0.025) {
            self.pid=pid;self.deadline=deadline;self.timeout=timeout
        }
        var active:Bool {!Task.isCancelled && ContinuousClock.now<deadline}
        func values(_ node:AXUIElement,_ names:[String])->[Any]? {
            guard active,AXUIElementSetMessagingTimeout(node,timeout) == .success else {complete=false;return nil}
            var result:CFArray?
            let status=AXUIElementCopyMultipleAttributeValues(node,names as CFArray,[],&result)
            if status == .cannotComplete {timedOut=true}
            guard status == .success,let array=result as? [Any],array.count==names.count else {complete=false;return nil}
            return array
        }
        func children(_ node:AXUIElement) -> [AXUIElement] {
            values(node,[kAXChildrenAttribute])?.first as? [AXUIElement] ?? []
        }
        func roots()->[AXUIElement] {
            let app=AXUIElementCreateApplication(pid)
            guard let bar=values(app,[kAXMenuBarAttribute])?.first,
                  CFGetTypeID(bar as CFTypeRef)==AXUIElementGetTypeID() else {complete=false;return []}
            return children(bar as! AXUIElement)
        }
        func root(_ e:AXUIElement)->(String,AXUIElement)? {
            guard let record=values(e,[kAXTitleAttribute,kAXChildrenAttribute,kAXEnabledAttribute]),
                  let title=record[0] as? String,staticTitle(title),(!privateBranch(title) || isWindow(title)),
                  record[2] as? Bool != false,let menu=(record[1] as? [AXUIElement])?.first else {return nil}
            return (title,menu)
        }
        func row(_ node:AXUIElement,indices:[Int],path:[String],branches:[Int])->Row? {
            let names=[kAXTitleAttribute,kAXEnabledAttribute,kAXMenuItemCmdCharAttribute,
                       kAXMenuItemCmdModifiersAttribute,kAXMenuItemCmdVirtualKeyAttribute,
                       kAXMenuItemMarkCharAttribute,kAXChildrenAttribute,kAXRoleAttribute,"AXHidden",kAXMenuItemCmdGlyphAttribute]
            guard let data=values(node,names),data[1] as? Bool == true,
                  data[7] as? String == kAXMenuItemRole else {return nil}
            let raw=data[2] as? String, mask=data[3] as? Int, code=data[4] as? Int
            let binding=Binding(raw,modifiers:mask,virtualKey:code,glyph:data[9] as? Int)
            // Count every enabled binding, even if its label is private or
            // excluded. Only key metadata participates in collision checks.
            if let binding {bindings.append(binding)}
            guard let title=data[0] as? String,data[8] as? Bool != true,staticTitle(title),!privateBranch(title) else {return nil}
            if indices.first==1,!["settings","preferences"].contains(title.lowercased().trimmingCharacters(in:.init(charactersIn:".… "))) {return nil}
            if let root=path.first,isWindow(root),!windowLabels.contains(title.lowercased()) {return nil}
            let item=Item(pid:pid,indices:indices,path:path+[title],binding:binding,
                          checked:!(data[5] as? String ?? "").isEmpty,identity:Int(bitPattern:CFHash(node)),enabled:true,
                          toolKey:binding==nil ? Binding.toolHint(raw,modifiers:mask,virtualKey:code):nil,
                          submenuIndices:branches)
            return Row(node:node,item:item,children:data[6] as? [AXUIElement] ?? [])
        }
        // The explicit menu path is the command. Do not infer a keyboard
        // equivalent from a partial catalog or traverse page/history entries.
        func tabCommand(_ action:NativeShortcut) -> TabLookup? {
            let names=LiveMenu.tabBranches(for:action)
            guard !names.isEmpty else {return .uncertain}
            let top=roots()
            guard (2...24).contains(top.count) else {return nil}
            var options=[Item]()
            func incomplete()->TabLookup? {
                LiveMenu.tabLookup(action,items:options,pid:pid) == .absent ? nil : .uncertain
            }
            for (i,element) in top.enumerated() where i>=2 {
                // An unrelated menu (e.g. Game) need not expose children.
                // Only query the contents of a matching command branch.
                guard let data=values(element,[kAXTitleAttribute,kAXEnabledAttribute]) else {return incomplete()}
                if data[1] as? Bool == false || data[0] is NSNull {continue}
                guard let label=data[0] as? String else {return incomplete()}
                guard names.contains(label.lowercased()) else {continue}
                guard let (title,menu)=root(element),title==label,
                      let entries=values(menu,[kAXChildrenAttribute])?.first as? [AXUIElement],
                      entries.count<=120 else {return incomplete()}
                for (j,node) in entries.enumerated() {
                    guard active else {return incomplete()}
                    guard let option=row(node,indices:[i,j],path:[title],branches:[]),
                          option.children.isEmpty,option.item.offered else {continue}
                    options.append(option.item)
                }
            }
            guard complete,active else {return incomplete()}
            return LiveMenu.tabLookup(action,items:options,pid:pid)
        }
        func read(goal:String)->[Item] {
            var branches=[(AXUIElement,[Int],[String])]()
            // Skip Apple. Limit the app and Window menus to fixed commands
            // before considering descendants or retaining any labels.
            let top=roots()
            if top.count>24 || top.count<2 {complete=false}
            for (i,element) in top.prefix(24).enumerated() where i>=1 {
                if let (label,menu)=root(element) {branches.append((menu,[i],[label]))}
            }
            // Round-robin across menu roots. Large File/Edit menus should
            // not consume the entire observation before Timeline or Format.
            let request=tokens(AgentContext.excerpt(goal,bytes:3500)).subtracting(filler)
            var actions=[Item](),visited=0
            typealias Pending=(rows:[AXUIElement],indices:[Int],path:[String],offset:Int,priority:Bool,branches:[Int])
            func branch(_ menu:AXUIElement,_ indices:[Int],_ path:[String],_ branches:[Int]=[])->Pending {
                let preferred = !request.isDisjoint(with:tokens(path.joined(separator:" ")))
                let entries=children(menu)
                if entries.count>120 {complete=false}
                return (Array(entries.prefix(120)),indices,path,0,preferred,branches)
            }
            var pending=branches.map{branch($0.0,$0.1,$0.2)}
            pending.sort{$0.priority && !$1.priority}
            while !pending.isEmpty && active && visited<LiveMenu.menuRowBudget {
                var group=pending.removeFirst()
                let upper=LiveMenu.menuSliceEnd(offset:group.offset,count:group.rows.count,
                                                 priority:group.priority,visited:visited)
                for i in group.offset..<upper {
                    guard active else {complete=false;break}
                    visited+=1
                    guard let option=row(group.rows[i],indices:group.indices+[i],path:group.path,branches:group.branches) else {continue}
                    if option.children.isEmpty {
                        if option.item.offered {actions.append(option.item)}
                    } else if group.indices.first != 1 && !isWindow(group.path.first ?? "") {
                        guard option.item.indices.count<8 else {complete=false;continue}
                        if option.children.count>8 {complete=false}
                        for (childIndex,child) in option.children.prefix(8).enumerated() {
                            let nested=branch(child,option.item.indices,option.item.path,group.branches+[childIndex])
                            if nested.priority {pending.insert(nested,at:0)} else {pending.append(nested)}
                        }
                    }
                }
                group.offset=upper
                if upper<group.rows.count {pending.append(group)}
            }
            if !pending.isEmpty || !active {complete=false}
            if !Task.isCancelled,ContinuousClock.now>=deadline {timedOut=true}
            return actions
        }
        func resolve(_ item:Item) throws -> AXUIElement {
            guard item.pid==pid,item.offered,let top=item.indices.first,top>=1 else {throw AgentFailure.stale}
            let bars=roots()
            guard bars.indices.contains(top),let (label,rootNode)=root(bars[top]),label==item.path.first else {throw AgentFailure.stale}
            var menu=rootNode
            for depth in 1..<item.indices.count {
                let index=item.indices[depth],list=children(menu)
                guard list.indices.contains(index),
                      let found=row(list[index],indices:Array(item.indices.prefix(depth+1)),path:Array(item.path.prefix(depth)),branches:Array(item.submenuIndices.prefix(depth-1))),
                      found.item.label==item.path[depth] else {throw AgentFailure.stale}
                if depth==item.indices.count-1 {
                    guard found.children.isEmpty,item.matches(found.item) else {throw AgentFailure.stale}
                    return found.node
                }
                let branch=item.submenuIndices.isEmpty ? 0:item.submenuIndices[depth-1]
                guard found.children.indices.contains(branch) else {throw AgentFailure.stale}
                menu=found.children[branch]
            }
            throw AgentFailure.stale
        }
    }

    static func tabBranches(for action:NativeShortcut)->Set<String> {
        switch action {
        // Keep the narrow lookup available for the localized New Tab
        // titles already recognized by the full menu catalog.
        case .newTab:["file","fichier","datei","archivo"]
        case .nextTab,.previousTab:["tab","window"]
        default:[]
        }
    }
    enum TabLookup:Equatable,Sendable {
        case found(Item), absent, uncertain
    }
    static func tabLookup(_ action:NativeShortcut,items:[Item],pid:pid_t)->TabLookup {
        let roots=tabBranches(for:action)
        let direct=items.filter{$0.path.count==2 && roots.contains($0.path[0].lowercased())}
        let matches=indices(of:action,in:direct,pid:pid)
        guard let i=matches.first else {return .absent}
        guard matches.count==1,!direct[i].checked else {return .uncertain}
        return .found(direct[i])
    }
    static func directTab(_ action:NativeShortcut,items:[Item],pid:pid_t)->Item? {
        guard case .found(let item)=tabLookup(action,items:items,pid:pid) else {return nil}
        return item
    }
    static func isNewTabCommand(_ item:Item,pid:pid_t)->Bool {
        // A dialog, a partial label or a key equivalent alone is insufficient
        // evidence that an unlisted foreground app implements New Tab.
        let title=item.label.lowercased()
        guard title=="new tab" || menuTitle[title] == .newTab else {return false}
        return directTab(.newTab,items:[item],pid:pid)==item
    }
    // nil is a transport miss. An observed ambiguity is conclusive and
    // must never become permission to change applications on a second scan.
    static func resolveTabLookup(_ read:(Bool)->TabLookup?) -> TabLookup {
        if let result=read(false) {return result}
        guard !Task.isCancelled else {return .uncertain}
        return read(true) ?? .uncertain
    }
    private static func probeTab(_ action:NativeShortcut,pid:pid_t)->TabLookup {
        guard pid>0,AXIsProcessTrusted(),!Task.isCancelled else {return .uncertain}
        return resolveTabLookup { retry in
            let until=ContinuousClock.now.advanced(by:.milliseconds(retry ? 340:180))
            return Reader(pid:pid,deadline:until,timeout:retry ? 0.09:0.035).tabCommand(action)
        }
    }
    @concurrent static func tabCommand(_ action:NativeShortcut,pid:pid_t) async ->Item? {
        guard case .found(let item)=probeTab(action,pid:pid) else {return nil}
        return item
    }
    /// Focus can move between children when a composer resigns. Always read
    /// the protected-focus flags again, even for a window-level command.
    @concurrent static func tabLease(pid:pid_t) async throws -> FocusLease {
        try Task.checkCancellation()
        do {return try WindowReader.lease(pid:pid)}
        catch WindowReader.Failure.stale {
            try await Task.sleep(for:.milliseconds(30))
            return try WindowReader.lease(pid:pid)
        }
    }

    /// Only confirmed absence can justify leaving the current application.
    @concurrent static func foregroundNewTab(pid:pid_t) async throws -> TabLookup {
        ShortcutTrace.mark(.lease)
        let lease=try await tabLease(pid:pid)
        ShortcutTrace.mark(.menu)
        let result=probeTab(.newTab,pid:pid)
        ShortcutTrace.mark(.lease)
        let current=try await tabLease(pid:pid)
        try Task.checkCancellation()
        // A windowless game can change its focused child as the composer
        // resigns. Both reads already checked protected input. Only a
        // confirmed absence permits leaving a windowless recipient.
        guard current==lease || (current.sameWindow(as:lease) && (lease.window != 0 || result == .absent))
            else {throw AgentFailure.stale}
        if result == .absent {ShortcutTrace.mark(.noMenu)}
        return result
    }

    @concurrent static func scan(pid:pid_t,budget:Duration = .milliseconds(85),goal:String="") async -> Catalog {
        guard pid>0,AXIsProcessTrusted(),!Task.isCancelled else {return Catalog(items:[],complete:false,bindings:[])}
        let reader=Reader(pid:pid,deadline:ContinuousClock.now.advanced(by:budget))
        let items=reader.read(goal:goal)
        return Catalog(items:items,complete:reader.complete,bindings:reader.bindings,timedOut:reader.timedOut)
    }
    static func read(pid:pid_t,budget:Duration = .milliseconds(85),goal:String="") async -> [Item] {
        await scan(pid:pid,budget:budget,goal:goal).items
    }

    /// Process-scoped Automatic New Tab has no WindowServer identifier.
    /// Bind the exact File menu leaf again under the pinned AX main window.
    @MainActor static func pressBackgroundNewTab(_ item:Item,pid:pid_t,
                                                expected:WindowWorkspaceAX.Handle,
                                                validate:() throws -> Void) throws {
        guard item.pid==pid,item.backgroundEligible,isNewTabCommand(item,pid:pid) else {
            throw WindowWorkspace.Failure.unsupported
        }
        try submitBehind(expected:expected,recipient:{
            try validate()
            return try WindowWorkspaceAX.menuRecipient(pid:pid)
        },resolve:{
            let reader=Reader(pid:pid,deadline:ContinuousClock.now.advanced(by:.milliseconds(120)))
            let target=try reader.resolve(item)
            var owner:pid_t=0
            guard AXUIElementGetPid(target,&owner) == .success,owner==pid,
                  AXUIElementSetMessagingTimeout(target,0.18) == .success else {
                throw WindowWorkspace.Failure.stale
            }
            return target
        }) { target in
            ShortcutTrace.mark(.delivery)
            guard AXUIElementPerformAction(target,kAXPressAction as CFString) == .success else {
                throw WindowWorkspace.Failure.uncertain
            }
        }
    }

    @MainActor static func pressBehind(_ item:Item,for window:WindowWorkspace.Choice,
                                       expected:WindowWorkspaceAX.Handle) throws {
        let pid=window.pid
        guard item.pid==pid,item.backgroundEligible else {throw WindowPlanError.unsupported}
        try submitBehind(expected:expected,recipient:{try WindowWorkspaceAX.menuRecipient(pid:pid)},resolve:{
            try WindowWorkspaceAX.verifyMenuWindow(expected,pid:pid,id:window.id)
            let target=try Reader(pid:pid,deadline:ContinuousClock.now.advanced(by:.milliseconds(100))).resolve(item)
            var owner:pid_t=0
            guard AXUIElementGetPid(target,&owner) == .success,owner==pid,
                  AXUIElementSetMessagingTimeout(target,0.18) == .success else {throw WindowPlanError.expired}
            return target
        }) { target in
            let status=AXUIElementPerformAction(target,kAXPressAction as CFString)
#if DEBUG
            if let side=WindowWorkspaceAX.fixtureSide {
                print("Workspace fixture AX menu press",side,"status",status.rawValue)
            }
#endif
            guard status == .success else {throw WindowWorkspace.Failure.uncertain}
        }
    }

    @MainActor static func submitBehind<Window:Equatable,Target>(expected:Window,recipient:()throws->Window,
                  resolve:()throws->Target,press:(Target)throws->Void) throws {
        try Task.checkCancellation()
        try WindowWorkspaceAX.requireRecipient(recipient(),expected:expected)
        try Task.checkCancellation()
        let target=try resolve()
        try WindowWorkspaceAX.requireRecipient(recipient(),expected:expected)
        try Task.checkCancellation()
        try press(target)
    }

    static func unambiguous(_ item:Item,in catalog:[Item],complete:Bool)->Bool {
        guard complete,let binding=item.binding,catalog.contains(item) else {return false}
        return !catalog.contains { other in
            guard other.pid==item.pid,other.enabled,
                  other.indices != item.indices || other.submenuIndices != item.submenuIndices,
                  let b=other.binding else {return false}
            return binding.conflicts(b)
        }
    }

    /// A shortcut has a key and a complete modifier set. A bare letter
    /// typed into an editor is never evidence of a Command shortcut.
    struct Chord {
        private var held=Set<String>()
        mutating func matches(_ command:DesktopCommand,action:NativeShortcut,menus:[Item],
                              offered:[Item],pid:pid_t)->Bool {
            if command.kind == .release {held.removeAll();return false}
            if case .pageScroll(let page)=action {
                guard command.kind == .scroll,let dy=command.numbers.first else {return false}
                return page.direction == .up ? dy>0:dy<0
            }
            if let n=command.options["menu"].flatMap(Int.init) {
                return held.isEmpty && LiveMenu.index(of:action,in:offered,pid:pid,scoped:true)==n-1
            }
            guard command.kind == .press || command.kind == .hold,
                  command.options["element"]==nil else {return false}
            let key=command.name.lowercased()
            defer {
                if command.kind == .hold {
                    let bare=key.hasPrefix("right_") ? String(key.dropFirst(6)):key
                    held.insert(["cmd":"command","ctrl":"control"][bare] ?? bare)
                }
            }
            if let i=LiveMenu.index(of:action,in:menus,pid:pid,scoped:true),let binding=menus[i].binding,
               held==Set(binding.names),(binding.key==key || binding.keyName==key) {return true}
            if key=="tab" {
                if action == .nextTab && held==["control"] {return true}
                if action == .previousTab && held==["control","shift"] {return true}
            }
            let base=["[":"left_bracket","]":"right_bracket","=":"equal","-":"minus"][key] ?? key
            return base==action.key && held==(action.usesShift ? ["command","shift"]:["command"])
        }
    }

    /// A plug-in or document change can add another command with the same
    /// binding without changing the original menu item. Keep this scan off
    /// the main actor. If it runs out of time the live AX menu still works.
    @concurrent static func currentKeyIsUnique(_ item:Item) async -> Bool {
        let reader=Reader(pid:item.pid,deadline:ContinuousClock.now.advanced(by:.milliseconds(100)))
        let live=reader.read(goal:item.route)
        guard let key=item.binding,key.modifiers != 10,key.modifiers != 11,
              reader.bindings.filter(key.conflicts).count==1 else {return false}
        return unambiguous(item,in:live,complete:reader.complete)
    }

    /// Re-read the observed path, enabled state, mark, identity and binding.
    /// If a chord may have been sent, never also press the menu as a retry.
    /// Consume an exact, previously validated menu binding. No page element
    /// or synthetic shortcut can enter this path. Re-read the AX path and
    /// keep the last lease check synchronous with the single press.
    @MainActor static func openTab(_ item:Item,lease:FocusLease,validate:() throws ->Void) throws ->Bool {
        guard isNewTabCommand(item,pid:lease.pid) else {throw AgentFailure.invalid}
        try Task.checkCancellation()
        try validate()
        let target=try Reader(pid:lease.pid,deadline:ContinuousClock.now.advanced(by:.milliseconds(110))).resolve(item)
        var owner:pid_t=0
        guard AXUIElementGetPid(target,&owner) == .success,owner==lease.pid,
              AXUIElementSetMessagingTimeout(target,0.18) == .success else {throw AgentFailure.stale}
        try validate()
        try Task.checkCancellation()
        ShortcutTrace.mark(.delivery)
        let status=AXUIElementPerformAction(target,kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else {throw AgentFailure.stale}
        MicTrace.shared.event("menu_press")
        return status == .success
    }

    @MainActor static func perform(_ item:Item,in catalog:[Item],lease:FocusLease,
                   input:DesktopInput,directMenu:Bool=false,selection:WindowText.Editor?=nil,
                   validate:()throws->Void) async throws -> String {
        guard item.pid==lease.pid,catalog.contains(item) else {throw AgentFailure.invalid}
        try validate()
        let mayType = selection==nil && !directMenu && unambiguous(item,in:catalog,complete:true) ? await currentKeyIsUnique(item):false
        try Task.checkCancellation()
        try validate()
        let target=try Reader(pid:lease.pid,deadline:ContinuousClock.now.advanced(by:.milliseconds(110))).resolve(item)
        try Task.checkCancellation()
        try validate()
        if mayType,let binding=item.binding,
           input.supportsMenuKey(binding.key,virtualKey:binding.virtualKey,
                                 shift:binding.modifiers & 1 != 0,option:binding.modifiers & 2 != 0,
                                 command:binding.modifiers & 8 == 0),
           let commands=try? CommandParser.parse(binding.lines,size:.init(width:1,height:1),pointer:.zero) {
            for command in commands {try await input.execute(command)}
            MicTrace.shared.event("menu_keyboard")
            return "Invoked \(item.label) by its current shortcut. Verify effect before continuing."
        }
        // Resolving the live menu can take time. Focus alone doesn't prove
        // the range. Keep the final editor check and AX press synchronous.
        if let selection {
            guard try WindowReader.matchesEditor(selection,lease:lease) else {throw AgentFailure.stale}
        }
        guard !input.interrupted else {throw AgentFailure.interrupted}
        AXUIElementSetMessagingTimeout(target,0.18)
        let status=AXUIElementPerformAction(target,kAXPressAction as CFString)
        if status == .cannotComplete {
            return "Menu press unconfirmed. Inspect the next picture before further action. Do not repeat."
        }
        guard status == .success else {throw AgentFailure.stale}
        MicTrace.shared.event("menu_press")
        return "Invoked \(item.label) using its menu action. Verify effect before continuing."
    }
}
