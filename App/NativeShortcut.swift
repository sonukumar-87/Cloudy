import AppKit
import AssistantScreenText

/// A complete operation, independent of the name of the app or the contents of a page.
/// The local path and the screenshot agent use the same vocabulary and key recipes.
enum NativeShortcut: Equatable {
    case newTab, closeTab, nextTab, previousTab, back, forward
    case reload, pageScroll(PageScroll)
    case zoomIn, zoomOut, resetZoom, location, find, findPage, findDocument
    case newDocument, newNote, selectAll, copySelection, bold, italic, underline, undo, redo

    enum Host:String,CaseIterable {
        case chrome = "com.google.Chrome", chromium = "org.chromium.Chromium"
        case safari = "com.apple.Safari", firefox = "org.mozilla.firefox"
        case edge = "com.microsoft.edgemac", brave = "com.brave.Browser"
        case textEdit = "com.apple.TextEdit", notes = "com.apple.Notes", pages = "com.apple.iWork.Pages"

        var browser:Bool {
            switch self {
            case .chrome,.chromium,.safari,.firefox,.edge,.brave:true
            case .textEdit,.notes,.pages:false
            }
        }
        /// For compound goals, offer capabilities without selecting an action
        /// or interpreting quoted text as a subtask.
        var capabilities:String {
            if browser {
                return "Focused browser shortcuts, only for explicitly requested steps. Use Command-T for a new tab instead of clicking +, Command-L for the address bar, Command-F for Find and Command-equal/minus/0 for page zoom. Use the observed Reload menu for refresh. Scroll over the intended page."
            }
            return "Focused editor shortcuts, only for explicitly requested steps. Command-N creates a \(self == .notes ? "note" : "document"). Command-F opens Find. Verify the selected text before Command-B/I/U for formatting."
        }
        var names:[String] {
            switch self {
            case .chrome:["chrome","google chrome"]
            case .chromium:["chromium"]
            case .safari:["safari"]
            case .firefox:["firefox","mozilla firefox"]
            case .edge:["edge","microsoft edge"]
            case .brave:["brave","brave browser"]
            case .textEdit:["textedit","text edit"]
            case .notes:["notes","apple notes"]
            case .pages:["pages","apple pages"]
            }
        }
    }

    /// Consume only an address, politeness and punctuation at token boundaries.
    /// Keep quotes, negation, counts, destinations and all user content significant.
    static func words(_ raw:String) -> [String]? {
        guard raw.utf8.count <= 560,raw.count <= 140,!raw.contains(where:\.isNewline) else {return nil}
        let punctuation=CharacterSet(charactersIn:",.!?")
        var words = raw.lowercased().split(whereSeparator:\.isWhitespace).map { token in
            let word=token.trimmingCharacters(in:punctuation)
            // A leading separator can belong to a number or a control
            // label. Never turn ".1 page" into "1 page" or ".NET" into "NET".
            if token.first != word.first {return String(token)}
            return word
        }
        if ["hey","hi","ok","okay"].contains(words.first ?? "") {words.removeFirst()}
        if words.first == "cloudy" {words.removeFirst()}
        if words.first == "please" {words.removeFirst()}
        if ["can","could","will","would"].contains(words.first ?? ""),words.dropFirst().first == "you" {words.removeFirst(2)}
        if words.first == "please" {words.removeFirst()}
        if words.last == "please" {words.removeLast()}
        if words.suffix(2) == ["for","me"] {words.removeLast(2)}
        guard !words.isEmpty,!words.contains("") else {return nil}
        return words
    }

    struct PageScroll:Equatable {
        enum Direction:String {case up,down}
        enum Distance {case full,half}
        let direction:Direction
        let distance:Distance

        init?(_ words:[String]) {
            guard words.count>=2 else {return nil}
            var amount=words.dropFirst()
            if words.first=="page",amount.count==1,let value=Direction(rawValue:words[1]) {
                direction=value
                distance = .full
                return
            }
            guard words.first=="scroll" else {return nil}
            if let value=Direction(rawValue:words[1]) {
                direction=value
                amount=amount.dropFirst()
            } else if let value=Direction(rawValue:words.last ?? "") {
                direction=value
                amount=amount.dropLast()
            } else {return nil}
            if amount.first=="by" {amount=amount.dropFirst()}
            guard amount.last=="page" else {return nil}
            switch amount.dropLast().joined(separator:" ") {
            case "a","one","1","a full","one full": distance = .full
            case "half","a half","half a","half of a": distance = .half
            default:return nil
            }
        }

        /// Keep a little overlap. Measure only the part of the recipient
        /// window visible on the display containing the pointer.
        func lines(window:CGRect,display:CGRect,pointer:CGPoint) -> String? {
            guard !window.isInfinite,!display.isInfinite,!window.isEmpty,!display.isEmpty else {return nil}
            let visible=window.intersection(display)
            let delta=visible.height * 0.85 / (distance == .half ? 2 : 1)
            guard visible.contains(pointer),let pixels=Int32(exactly:delta.rounded()),pixels>0 else {return nil}
            return "scroll \(direction == .down ? -pixels:pixels)"
        }
    }

    static func parse(_ words:[String]) -> Self? {
        guard let first = words.first else {return nil}
        if first=="reload" || first=="refresh" {
            if words.count==1 {return .reload}
            guard words.last=="page" || words.last=="tab" else {return nil}
            switch words.dropFirst().dropLast().joined(separator:" ") {
            case "","this","the","current","the current":return .reload
            default:return nil
            }
        }
        if first=="page" || first=="scroll" {return PageScroll(words).map(Self.pageScroll)}
        let create = ["open","create","make","add"].contains(first)
        var object = words.dropFirst()
        if first == "open",object.first == "up" {object = object.dropFirst()}
        if create && object.first == "me" {object = object.dropFirst()}
        if create && object.elementsEqual(["a","tab"]) {return .newTab}
        if ["the","a"].contains(object.first ?? "") {object = object.dropFirst()}
        let noun = object.joined(separator:" ")
        if create {
            switch noun {
            case "new tab","another tab","another new tab":return .newTab
            case "new document","another document":return .newDocument
            case "new note","another note":return .newNote
            default:break
            }
        }
        let focusPrefixes = [["focus","on"],["go","to"],["jump","to"],["put","the","cursor","in"],
                             ["move","focus","to"],["focus"],["select"],["highlight"],["open"],["activate"]]
        if let prefix = focusPrefixes.first(where:{words.starts(with:$0)}) {
            var target = words.dropFirst(prefix.count)
            if target.first == "the" {target = target.dropFirst()}
            if target.elementsEqual(["omnibox"]) {return .location}
            if target.count == 2,["address","location","url","search"].contains(target.first ?? ""),
               ["bar","field"].contains(target.last ?? "") {return .location}
            if ["find","find bar","find dialog","find box"].contains(target.joined(separator:" ")) {return .find}
        }
        if ["bold","italicize","italicise","underline","copy"].contains(first),
           ["selection","selected text","selected words"].contains(noun) {
            switch first {
            case "bold":return .bold
            case "underline":return .underline
            case "copy":return .copySelection
            default:return .italic
            }
        }
        // Only consume the optional article after a complete navigation prefix.
        var tab=words[...]
        if tab.starts(with:["go","to"]) || tab.starts(with:["switch","to"]) {
            tab=tab.dropFirst(2)
            if tab.first=="the" {tab=tab.dropFirst()}
        }
        if tab.elementsEqual(["next","tab"]) {return .nextTab}
        if tab.elementsEqual(["previous","tab"]) {return .previousTab}
        switch words.joined(separator:" ") {
        case "new tab":return .newTab
        case "close tab","close this tab","close the tab","close the current tab":return .closeTab
        case "go back":return .back
        case "go forward":return .forward
        case "zoom in","zoom in once","increase page zoom":return .zoomIn
        case "zoom out","zoom out once","decrease page zoom":return .zoomOut
        case "reset zoom","reset the zoom","reset page zoom","reset zoom to 100%":return .resetZoom
        case "find":return .find
        case "find on page","find on the page","find on this page","find in page","find in this page","search this page":return .findPage
        case "find in document","find in the document","find in this document":return .findDocument
        case "new document":return .newDocument
        case "new note":return .newNote
        case "select all","select all text","select all the text":return .selectAll
        case "undo":return .undo
        case "redo":return .redo
        default:return nil
        }
    }

    func supports(_ host:Host) -> Bool {
        switch self {
        case .find:return true
        case .newNote:return host == .notes
        case .newDocument:return host == .textEdit || host == .pages
        case .findDocument,.selectAll,.copySelection,.bold,.italic,.underline,.undo,.redo:return !host.browser
        default:return host.browser
        }
    }

    /// Keep the named target across observations, including a switch from
    /// one browser to another with exactly the same shortcuts.
    struct Request {
        let action:NativeShortcut
        let app:Host?

        func plan(for host:Host?) -> NativeShortcut? {
            guard let host,app == nil || app == host,action.supports(host) else {return nil}
            return action
        }
    }
    static func request(_ goal:String) -> Request? {
        guard let tokens = words(goal) else {return nil}
        if let action = parse(tokens) {return Request(action:action,app:nil)}
        guard tokens.contains("in") || tokens.first == "on" else {return nil}
        for host in Host.allCases {
            for name in host.names {
                let parts = name.split(separator:" ").map(String.init)
                let length = parts.count+1
                if ["in","on"].contains(tokens.first ?? ""),tokens.dropFirst().starts(with:parts),
                   let rest = words(tokens.dropFirst(length).joined(separator:" ")),let action = parse(rest) {
                    return Request(action:action,app:host)
                }
                if tokens.suffix(length).elementsEqual(["in"]+parts),
                   let action = parse(Array(tokens.dropLast(length))) {
                    return Request(action:action,app:host)
                }
            }
        }
        return nil
    }

    func guidance(in frame:AgentFrame,attempted:Bool) -> String {
        if attempted {return "Check the previous input on the fresh picture. Do not repeat the operation."}
        if self == .closeTab {
            // The instant path could not prove Command-W means Close Tab.
            return "Verify the intended active tab. Use its own close control only. Never guess a window shortcut. If uncertain, ask."
        }
        if case .pageScroll(let page)=self {
            guard let bounds=frame.ax.lease.bounds,
                  let lines=page.lines(window:bounds,display:frame.space.bounds,pointer:frame.space.global(frame.pointer))
            else {return "Locate the intended page and its scroll area before scrolling."}
            return "Verify the pointer is over the requested page. If needed, use \(lines) once and inspect the result."
        }
        let condition:String
        if needsObservation {
            guard frame.ax.nodes.contains(where: {
                let states = $0.state.split(separator:",")
                return $0.role == "AXTextArea" && states.contains("focused") && !states.contains("disabled")
            }) else {return "Verify and focus the intended document editor first. Preserve the selection and inspect again."}
            condition = "Verify the intended editor, selection and edit state first. Never toggle an existing format off."
        } else {
            condition = "Verify the intended window is active with no sheet or dialog."
        }
        let catalog=frame.menuItems.isEmpty ? frame.offeredMenus:frame.menuItems
        let candidates=LiveMenu.indices(of:self,in:catalog,pid:frame.ax.lease.pid,scoped:true)
        guard frame.menuComplete,candidates.count<=1 else {
            return "Menu discovery was incomplete or ambiguous. Confirm the exact visible target. Never guess a default shortcut."
        }
        if self == .reload {
            guard let match=candidates.first,!catalog[match].checked,
                  LiveMenu.unambiguous(catalog[match],in:catalog,complete:frame.menuComplete) else {
                return "Verify the active page and its reload control. Never guess a shortcut."
            }
        }
        if let index=LiveMenu.index(of:self,in:frame.offeredMenus,pid:frame.ax.lease.pid,scoped:true) {
            return "\(condition) Use menu #\(index+1) once if needed. Its current binding takes precedence over default keys. Inspect the result."
        }
        guard candidates.isEmpty,let lines else {return "Use the observed menu path. Do not guess the default shortcut."}
        return """
        Keyboard plan for this request. \(condition) If still needed, send the following batch once and inspect a fresh picture. Skip pointer and AX actions.
        \(lines)
        """
    }

    /// Operations involving a selection, edit state or ambiguous target need the fresh picture.
    var needsObservation:Bool {
        switch self {
        case .selectAll,.copySelection,.bold,.italic,.underline,.undo,.redo:return true
        default:return false
        }
    }

    /// Reload requires a published menu command. A wheel gesture needs
    /// geometry. Neither has an unconditional keyboard fallback.
    var key:String? {
        switch self {
        case .reload,.pageScroll:nil
        case .newTab:"t"
        case .closeTab:"w"
        case .nextTab:"right_bracket"
        case .previousTab:"left_bracket"
        case .back:"left_bracket"
        case .forward:"right_bracket"
        case .zoomIn:"equal"
        case .zoomOut:"minus"
        case .resetZoom:"0"
        case .location:"l"
        case .find,.findPage,.findDocument:"f"
        case .newDocument,.newNote:"n"
        case .selectAll:"a"
        case .copySelection:"c"
        case .bold:"b"
        case .italic:"i"
        case .underline:"u"
        case .undo,.redo:"z"
        }
    }

    var usesShift:Bool {self == .nextTab || self == .previousTab || self == .redo}

    /// LiveMenu prioritizes branches by their titles, not by key equivalents.
    /// This only affects scan order. A binding can live in any menu.
    var menuGoal:String {
        switch self {
        case .newTab,.closeTab,.newDocument,.newNote:"File"
        case .nextTab,.previousTab:"Tab Window"
        case .zoomIn,.zoomOut,.resetZoom,.location,.reload:"View"
        case .find,.findPage,.findDocument:"Edit Find"
        default:""
        }
    }

    /// A busy browser may not finish the first scan while coming forward.
    /// Retry discovery once, never input. Don't turn a disappearing or
    /// ambiguous command into permission to use the default chord.
    @MainActor func menu(pid:pid_t,first:LiveMenu.Catalog,
                         retry:() async throws -> LiveMenu.Catalog) async throws
        -> (catalog:[LiveMenu.Item],observed:LiveMenu.Item?) {
        try Task.checkCancellation()
        // Only this verified browser path may interpret File > Open Location
        // as the address bar. Keep it out of the general menu and speech grammar.
        func candidates(_ scan:LiveMenu.Catalog) throws -> [Int] {
            var matches=LiveMenu.indices(of:self,in:scan.items,pid:pid,scoped:true)
            if self == .location {
                for (i,item) in scan.items.enumerated() where item.pid==pid && item.offered {
                    if ["open location","open location…","open location..."].contains(item.label.lowercased()) {
                        guard item.path.count==2,item.path.first=="File" else {throw InstantCommand.Fallback.needsAgent}
                        matches.append(i)
                    }
                }
            }
            return matches
        }
        var scan=first
        if !first.complete {
            let matches=try candidates(first)
            guard matches.count<=1 else {throw InstantCommand.Fallback.needsAgent}
            scan=try await retry()
            try Task.checkCancellation()
            if let i=matches.first,!scan.items.contains(where:first.items[i].matches) {
                throw AgentFailure.stale
            }
        }
        guard scan.complete else {throw InstantCommand.Fallback.needsAgent}
        let matches=try candidates(scan)
        guard matches.count<=1 else {throw InstantCommand.Fallback.needsAgent}
        if let index=matches.first {
            let item=scan.items[index]
            guard !item.checked else {throw InstantCommand.Fallback.needsAgent}
            if self == .location || self == .reload {
                // The scan counts every enabled binding, including those whose
                // titles are private. A second owner rules out this shortcut.
                guard let key=item.binding,scan.bindings.filter(key.conflicts)==[key],
                      LiveMenu.unambiguous(item,in:scan.items,complete:scan.complete)
                else {throw InstantCommand.Fallback.needsAgent}
            }
            return (scan.items,item)
        }
        guard self != .location,scan.defaultAvailable(self,pid:pid) else {throw InstantCommand.Fallback.needsAgent}
        return (scan.items,nil)
    }

    var lines:String? {
        guard let key else {return nil}
        // A tab without a focused child still owns its window's Command
        // shortcuts. Control-Tab needs an active responder on some pages.
        let shift = usesShift ? "hold shift\n" : ""
        return "hold command\n\(shift)press \(key)\nrelease"
    }

    func usesTabMenu(in bundleID:String) -> Bool {
        guard !bundleID.isEmpty,InstantCommand.allowed(bundleID),!LiveMenu.tabBranches(for:self).isEmpty else {return false}
        if let host=Host(rawValue:bundleID) {return host.browser}
        return self == .newTab
    }

    /// An unknown app can advertise a literal File > New Tab action. It
    /// never inherits browser keys, navigation commands or tab semantics.
    func acceptsTarget(pid:pid_t,bundleID:String,directMenu:LiveMenu.Item?) -> Bool {
        guard pid>0,!needsObservation else {return false}
        if let host=Host(rawValue:bundleID) {return supports(host)}
        guard usesTabMenu(in:bundleID),let item=directMenu else {return false}
        return LiveMenu.isNewTabCommand(item,pid:pid)
    }

    // A different window is a lost recipient. Falling back to the visual
    // agent here would let it act on the replacement window.
    static func requireWindow(_ lease:FocusLease,pid:pid_t,window:Int) throws {
        guard window != 0,lease.pid==pid,lease.window==window else {throw AgentFailure.stale}
    }

    @concurrent func target(pid:pid_t,bundleID:String,pointer:CGPoint?=nil,
                            directMenu:LiveMenu.Item?=nil) async throws -> FocusLease {
        guard acceptsTarget(pid:pid,bundleID:bundleID,directMenu:directMenu) else {
            throw InstantCommand.Fallback.needsAgent
        }
        try Task.checkCancellation()
        let lease = try WindowReader.lease(pid:pid)
        let app = AXUIElementCreateApplication(pid)
        let deadline = ContinuousClock.now.advanced(by:.milliseconds(220))
        var unavailable = false
        func read(_ element:AXUIElement,_ key:String) -> CFTypeRef? {
            guard !Task.isCancelled,ContinuousClock.now < deadline,
                  AXUIElementSetMessagingTimeout(element,0.06) == .success else {unavailable = true;return nil}
            var value:CFTypeRef?
            switch AXUIElementCopyAttributeValue(element,key as CFString,&value) {
            case .success:return value
            case .noValue,.attributeUnsupported:return nil
            default:unavailable = true;return nil
            }
        }
        guard let focused = read(app,kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {throw InstantCommand.Fallback.needsAgent}
        try Self.requireWindow(lease,pid:pid,window:Int(bitPattern:CFHash(focused)))
        guard let bounds = lease.bounds,!bounds.isEmpty else {throw InstantCommand.Fallback.needsAgent}
        let window = focused as! AXUIElement
        guard read(window,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              read(window,kAXModalAttribute) as? Bool != true,
              (read(window,"AXSheets") as? [AXUIElement])?.isEmpty != false,!unavailable else {
            throw InstantCommand.Fallback.needsAgent
        }
        // Two windows of one browser can overlap. Bounds alone do not
        // prove that the wheel event will reach the focused one.
        if case .pageScroll=self {
            var hit:AXUIElement?
            guard let pointer,bounds.contains(pointer),ContinuousClock.now < deadline,
                  AXUIElementCopyElementAtPosition(app,Float(pointer.x),Float(pointer.y),&hit) == .success,
                  let hit,let owner=read(hit,kAXWindowAttribute),CFEqual(owner,window) else {
                throw InstantCommand.Fallback.needsAgent
            }
        }
        // Command-W can also mean Close Window. Require the app's own enabled
        // File > Close Tab equivalent. A localized or remapped menu needs inspection.
        if self == .closeTab {
            func children(_ element:AXUIElement) -> [AXUIElement] {
                read(element,kAXChildrenAttribute) as? [AXUIElement] ?? []
            }
            guard let bar = read(app,kAXMenuBarAttribute),CFGetTypeID(bar) == AXUIElementGetTypeID(),
                  let file = children(bar as! AXUIElement).first(where:{read($0,kAXTitleAttribute) as? String == "File"}),
                  let menu = children(file).first,
                  let tab = children(menu).first(where:{read($0,kAXTitleAttribute) as? String == "Close Tab"}),
                  read(tab,kAXEnabledAttribute) as? Bool == true,
                  (read(tab,kAXMenuItemCmdCharAttribute) as? String)?.lowercased() == key,
                  read(tab,kAXMenuItemCmdModifiersAttribute) as? Int == 0,!unavailable else {
                throw InstantCommand.Fallback.needsAgent
            }
        }
        try Task.checkCancellation()
        return lease
    }
}

extension AgentDesktop {
    func shortcutHost(for frame:AgentFrame) -> NativeShortcut.Host? {
        guard let id = NSRunningApplication(processIdentifier:frame.ax.lease.pid)?.bundleIdentifier else {return nil}
        return NativeShortcut.Host(rawValue:id)
    }
}
