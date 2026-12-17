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
    @concurrent static func read(pid:pid_t,for action:NativeShortcut,budget:Duration = .milliseconds(55)) async -> Self? {
        try? scan(pid:pid,for:action,budget:budget,mainWindow:nil)
    }

    // Background reads run synchronously on the actor that owns the pinned
    // AX window. A known switch must stop verification even if it switches back.
    static func scan(pid:pid_t,for action:NativeShortcut,budget:Duration = .milliseconds(55),
                     mainWindow:WindowWorkspaceAX.Handle?) throws -> Self? {
        guard pid>0,relevant(action),AXIsProcessTrusted() else {return nil}
        let selection=selectionNeeded(for:action)
        let until=ContinuousClock.now.advanced(by:budget)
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
        var queue=[window]
        var i=0
        while i<queue.count,i<120,ContinuousClock.now<until,!Task.isCancelled {
            let item=queue[i]
            i+=1
            guard let fields=values(item,[kAXRoleAttribute,kAXChildrenAttribute]),
                  let role=fields[0] as? String,role != "AXWebArea",role != "AXDocument" else {continue}
            if role=="AXTabGroup" {
                let data=values(item,selection ? ["AXTabs",kAXValueAttribute]:["AXTabs"])
                let tabs=data?.first as? [AXUIElement] ?? []
                if tabs.isEmpty {
                    // Chromium exposes AXTabButton radio children directly
                    // under AXTabGroup on macOS 26, with no AXTabs array.
                    // Never count unrelated radio controls or partial reads.
                    guard let children=fields[1] as? [AXUIElement],(1...128).contains(children.count) else {continue}
                    let names = selection ? [kAXRoleAttribute,kAXSubroleAttribute,kAXSelectedAttribute,kAXValueAttribute]
                                          : [kAXRoleAttribute,kAXSubroleAttribute]
                    var count=0, selected:Int?, ambiguous=false
                    for child in children {
                        guard let row=values(child,names) else {return nil}
                        guard tabRole(row[0] as? String,subrole:row[1] as? String) else {continue}
                        if selection && (row[2] as? Bool==true || row[3] as? Bool==true) {
                            if selected != nil {ambiguous=true}
                            selected=count
                        }
                        count+=1
                    }
                    guard count>0 else {continue}
                    return Self(pid:pid,window:id,count:count,selected:ambiguous ? nil:selected)
                }
                return nativeStrip(pid:pid,window:id,count:tabs.count,action:action) {
                    if let data,data.count>1,CFGetTypeID(data[1] as CFTypeRef)==AXUIElementGetTypeID(),
                       let i=tabs.firstIndex(where:{CFEqual($0,data[1] as CFTypeRef)}) {return i}
                    guard tabs.count<=36 else {return nil}
                    for (index,tab) in tabs.enumerated() {
                        if let status=values(tab,[kAXSelectedAttribute,kAXValueAttribute]),
                           status[0] as? Bool == true || status[1] as? Bool == true {return index}
                    }
                    return nil
                }
            }
            if let children=fields[1] as? [AXUIElement],queue.count<160 {
                queue.append(contentsOf:children.prefix(min(60,160-queue.count)))
            }
        }
        return nil
    }
    static func tabRole(_ role:String?,subrole:String?)->Bool {
        role=="AXTab" || (role==kAXRadioButtonRole && subrole=="AXTabButton")
    }
    /// Retry read-only queries to tolerate a delayed tab strip. Never send a
    /// second keystroke. A possibly delivered command is not safe to replay.
    @MainActor func verify(_ action:NativeShortcut,
                           read:(pid_t) async throws -> Self?,
                           check:()throws->Void) async throws ->Bool {
        for delay in [0,30,55,100,150] {
            if delay>0 {try await Task.sleep(for:.milliseconds(delay))}
            try Task.checkCancellation()
            try check()
            guard let next=try await read(pid) else {continue}
            // A switch to another window invalidates this receipt, even if
            // the original window becomes focused again during the wait.
            guard next.pid==pid,next.window==window else {return false}
            if confirms(action,after:next) {
                try Task.checkCancellation()
                try check()
                return true
            }
        }
        return false
    }
}
