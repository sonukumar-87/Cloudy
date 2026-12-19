import ApplicationServices
import Foundation
import AssistantScreenText

/// Structural evidence only. Never read tab titles, URLs, profile names or
/// web content, and never infer the number of tabs from page radio buttons.
struct BrowserTabState:Equatable,Sendable {
    let pid:pid_t
    let window:Int
    let count:Int
    let selected:Int?

    init?(pid:pid_t,window:Int,count:Int,selected:Int?) {
        guard pid>0,window != 0,count>0,selected.map({ (0..<count).contains($0) }) ?? true else {return nil}
        self.pid=pid
        self.window=window
        self.count=count
        self.selected=selected
    }
    static func relevant(_ action:NativeShortcut)->Bool {
        [.newTab,.closeTab,.nextTab,.previousTab].contains(action)
    }
    func canCheck(_ action:NativeShortcut)->Bool {
        switch action {
        case .newTab:return true
        case .closeTab:return count>1
        case .previousTab,.nextTab:return count>1 && selected != nil
        default:return false
        }
    }
    func confirms(_ action:NativeShortcut,after next:Self)->Bool {
        guard canCheck(action),pid==next.pid,window==next.window else {return false}
        switch action {
        case .newTab:return next.count==count+1
        case .closeTab:return next.count==count-1
        case .previousTab,.nextTab:
            guard let selected,let now=next.selected,next.count==count else {return false}
            return now==(selected+(action == .nextTab ? 1:count-1))%count
        default:return false
        }
    }

    // Opening and closing need the count alone. On large strips, looking
    // for a selection can otherwise spend the entire read budget on AX calls.
    static func selectionNeeded(for action:NativeShortcut)->Bool {
        action == .nextTab || action == .previousTab
    }
    static func nativeStrip(pid:pid_t,window:Int,count:Int,action:NativeShortcut,
                            selected:()->Int?) -> Self? {
        Self(pid:pid,window:window,count:count,selected:selectionNeeded(for:action) ? selected():nil)
    }
    // The traversal only gets topology. In particular, even if a group
    // includes an address field, we never ask for that field's value.
    struct Structure<Node> {
        let role:String
        var subrole:String? = nil
        var children:[Node] = []
        var tabs:[Node] = []
    }

    /// Chromium can put the tab buttons under layout groups or expose
    /// them as siblings without AXTabs. Keep their order within one strip.
    /// An unreadable member, a truncated branch or a second strip is not
    /// evidence of a count. Never descend into a document or web area.
    static func structure<Node:Hashable>(root:Node,read:(Node)->Structure<Node>?) -> (group:Node,tabs:[Node])? {
        var visited=Set<Node>()
        var owner:Node?
        var tabs=[Node]()
        func visit(_ node:Node, parent:Node?, strip:Node?, depth:Int) -> Bool {
            guard depth<=20,visited.count<320,visited.insert(node).inserted,
                  let row=read(node) else {return false}
            if tabRole(row.role,subrole:row.subrole) {
                guard let group=strip ?? parent,owner==nil || owner==group else {return false}
                owner=group
                tabs.append(node)
                return true
            }
            let enclosing:Node?
            let role = row.subrole == "AXTabGroup" ? "AXTabGroup" : row.role
            switch role {
            case "AXTabGroup","AXTabBar","AXTabList":
                if !row.tabs.isEmpty {
                    guard owner==nil,Set(row.tabs).count==row.tabs.count else {return false}
                    owner=node
                    tabs=row.tabs
                    return true
                }
                enclosing=strip ?? node
            case "AXWindow":
                guard depth==0 else {return true}
                enclosing=nil
            case "AXGroup","AXToolbar","AXScrollArea","AXSplitGroup","AXList","AXRadioGroup","AXLayoutArea":
                enclosing=strip
            case "AXRadioButton":
                return strip==nil || row.subrole != nil
            default:return true
            }
            guard row.children.count<=256 else {return false}
            for child in row.children {
                guard visit(child,parent:node,strip:enclosing,depth:depth+1) else {return false}
            }
            return true
        }
        guard visit(root,parent:nil,strip:nil,depth:0),let owner,!tabs.isEmpty else {return nil}
        return (owner,tabs)
    }

    @concurrent static func read(pid:pid_t,for action:NativeShortcut,budget:Duration = .milliseconds(55)) async -> Self? {
        try? scan(pid:pid,for:action,budget:budget,mainWindow:nil)
    }

    // Background reads run synchronously on the actor that owns the pinned
    // AX window. A known switch must stop verification even if it switches back.
    static func scan(pid:pid_t,for action:NativeShortcut,budget:Duration = .milliseconds(55),
                     mainWindow:WindowWorkspaceAX.Handle?) throws -> Self? {
        guard pid>0,relevant(action),AXIsProcessTrusted() else {return nil}
        let until=ContinuousClock.now.advanced(by:action == .newTab ? max(budget,.milliseconds(180)) : budget)
        func values(_ element:AXUIElement,_ names:[String])->[Any]? {
            guard !Task.isCancelled,ContinuousClock.now<until,
                  AXUIElementSetMessagingTimeout(element,0.025) == .success else {return nil}
            var raw:CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element,names as CFArray,[],&raw) == .success,
                  let fields=raw as? [Any],fields.count==names.count else {return nil}
            return fields
        }
        let attribute=mainWindow == nil ? kAXFocusedWindowAttribute:kAXMainWindowAttribute
        guard let focused=values(AXUIElementCreateApplication(pid),[attribute])?.first,
              CFGetTypeID(focused as CFTypeRef)==AXUIElementGetTypeID() else {return nil}
        let window=focused as! AXUIElement
        if let mainWindow {
            try WindowWorkspaceAX.requireRecipient(WindowWorkspaceAX.Handle(window),expected:mainWindow)
        }
        let id=Int(bitPattern:CFHash(window))
        // Reject transport errors inside an otherwise successful AX
        // batch. An unsupported attribute is normal for a leaf.
        func missing(_ value:Any)->Bool {
            if value is NSNull {return true}
            guard CFGetTypeID(value as CFTypeRef)==AXValueGetTypeID(),
                  AXValueGetType(value as! AXValue) == .axError else {return false}
            var error=AXError.failure
            return AXValueGetValue(value as! AXValue,.axError,&error) &&
                (error == .noValue || error == .attributeUnsupported)
        }
        func inspect(_ key:Element)->Structure<Element>? {
            let node=key.node
            guard let fields=values(node,[kAXRoleAttribute,kAXSubroleAttribute,kAXChildrenAttribute]),
                  let role=fields[0] as? String else {return nil}
            var row=Structure<Element>(role:role,subrole:fields[1] as? String)
            if role=="AXWebArea" || role=="AXDocument" {return row}
            if role=="AXRadioButton",row.subrole==nil,!missing(fields[1]) {return nil}
            if role=="AXTabGroup" || role=="AXTabBar" || role=="AXTabList" || row.subrole=="AXTabGroup" {
                guard let data=values(node,["AXTabs"]) else {return nil}
                if let tabs=data[0] as? [AXUIElement] {
                    if !tabs.isEmpty {
                        row.tabs=tabs.map(Element.init)
                        return row
                    }
                } else if !missing(data[0]) {return nil}
            }
            if let children=fields[2] as? [AXUIElement] {
                guard children.count<=256 else {return nil}
                row.children=children.map(Element.init)
            } else if !missing(fields[2]) {return nil}
            return row
        }
        guard let strip=structure(root:Element(node:window),read:inspect),
              ContinuousClock.now<until,!Task.isCancelled else {return nil}
        return nativeStrip(pid:pid,window:id,count:strip.tabs.count,action:action) {
            let group=strip.group.node
            if let data=values(group,[kAXRoleAttribute])?.first as? String,data=="AXTabGroup",
               let selected=values(group,[kAXValueAttribute])?.first,
               CFGetTypeID(selected as CFTypeRef)==AXUIElementGetTypeID(),
               let index=strip.tabs.firstIndex(of:Element(node:selected as! AXUIElement)) {return index}
            var selected:Int?
            for (index,key) in strip.tabs.enumerated() {
                guard let status=values(key.node,[kAXSelectedAttribute,kAXValueAttribute]) else {return nil}
                if status[0] as? Bool == true || status[1] as? Bool == true {
                    guard selected==nil else {return nil}
                    selected=index
                }
            }
            return selected
        }
    }
    private struct Element:Hashable {
        let node:AXUIElement
        static func ==(lhs:Self,rhs:Self)->Bool {CFEqual(lhs.node,rhs.node)}
        func hash(into hasher:inout Hasher) {hasher.combine(CFHash(node))}
    }

    static func tabRole(_ role:String?,subrole:String?)->Bool {
        role=="AXTab" || role=="AXTabButton" || (role==kAXRadioButtonRole && subrole=="AXTabButton")
    }
    /// A missing strip cannot establish the effect of a subsequent press.
    /// Only missing reads are retried. A changed recipient throws immediately.
    @MainActor static func newTabBaseline(pid:pid_t,warming:Bool=false, read:() async throws -> Self?,
                                          check:()throws->Void) async throws -> Self {
        // Chromium debounces AXEnhancedUserInterface after activation.
        let delays=warming ? [0,50,120,220,350,480] : [0,40,100]
        for delay in delays {
            if delay>0 {try await Task.sleep(for:.milliseconds(delay))}
            try Task.checkCancellation()
            try check()
            let before=try await read()
            try Task.checkCancellation()
            try check()
            guard let before else {continue}
            guard before.pid==pid else {throw WindowWorkspace.Failure.stale}
            return before
        }
        throw WindowWorkspace.Failure.unsupported
    }

    /// A menu acknowledgement alone cannot make a relative tab action
    /// repeatable. The focused child may change, the owning window may not.
    @MainActor static func verifyForeground(_ action:NativeShortcut,before:Self?,
                                             read:(pid_t) async throws -> Self?,
                                             current:() throws -> FocusLease) async throws -> Bool {
        guard let before,before.canCheck(action) else {return false}
        return try await before.verify(action,read:read) {
            try NativeShortcut.requireWindow(current(),pid:before.pid,window:before.window)
        }
    }

    /// Retry read-only queries to tolerate a delayed tab strip. Never send a
    /// second keystroke. A possibly delivered command is not safe to replay.
    @MainActor func verify(_ action:NativeShortcut,background:Bool=false,
                           read:(pid_t) async throws -> Self?,
                           check:()throws->Void) async throws ->Bool {
        let newTab=action == .newTab
        var delays=[0,30,55,100,150]
        if newTab {delays += background ? [220,300] : [200,280]}
        for delay in delays {
            if delay>0 {try await Task.sleep(for:.milliseconds(delay))}
            try Task.checkCancellation()
            try check()
            let observed=try await read(pid)
            try Task.checkCancellation()
            try check()
            guard let next=observed else {continue}
            // A switch to another window invalidates this receipt, even if
            // the original window becomes focused again during the wait.
            guard next.pid==pid,next.window==window else {return false}
            // Wait only while unchanged or unreadable. A later change
            // cannot rescue a contradictory count or selection.
            if next.count != count {
                return confirms(action,after:next)
            }
            if Self.selectionNeeded(for:action),let now=next.selected,now != selected {
                return confirms(action,after:next)
            }
        }
        return false
    }
}
