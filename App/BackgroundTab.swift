import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Automatic mode only. The caller owns routing, pins and task arbitration.
/// Keep the browser's real AX main window across discovery and delivery.
/// No window title, frame or tab index is used to choose a recipient.
@MainActor enum BackgroundTab {
    typealias Failure = WindowWorkspace.Failure
    private typealias Handle = WindowWorkspaceAX.Handle

    static func open(host:NativeShortcut.Host,pid:pid_t) async throws -> MacActions.Result {
        guard host.browser,pid>0,pid != ProcessInfo.processInfo.processIdentifier,
              let app=NSRunningApplication(processIdentifier:pid),
              app.bundleIdentifier==host.rawValue,let launched=app.launchDate,
              let url=app.bundleURL else {throw Failure.stale}

        func validate() throws {
            guard !Task.isCancelled,!app.isTerminated,!app.isHidden,app.isFinishedLaunching,
                  app.activationPolicy == .regular,
                  let current=NSRunningApplication(processIdentifier:pid),current.isEqual(app),
                  current.launchDate==launched,current.bundleURL==url,
                  current.bundleIdentifier==host.rawValue else {throw Failure.stale}
            guard AXIsProcessTrusted() else {throw Failure.permissions}
            guard !IsSecureEventInputEnabled(),
                  WindowWorkspacePolicy.allowed(bundle:host.rawValue,name:current.localizedName ?? "")
            else {throw Failure.blocked}
            let front=NSWorkspace.shared.frontmostApplication
            try WindowWorkspacePolicy.background(pid:pid,bundle:host.rawValue,active:current.isActive,
                                                 frontPID:front?.processIdentifier,frontBundle:front?.bundleIdentifier)
        }

        try validate()
        let original=NSWorkspace.shared.frontmostApplication
        let chromium=WindowAccessibilitySession.requestsBrowserPages(host.rawValue)
        let session=WindowAccessibilitySession(isCurrent:{candidate in
            candidate==pid && !app.isTerminated && !app.isActive
        })
        defer {session.finish()}
        if chromium {session.select(pid)}
        do {
            return try await execute(pid:pid,warming:chromium,recipient:{
                try validate()
                let main=try mainWindow(pid:pid)
                try validate()
                return main
            },menu:{
                await LiveMenu.tabCommand(.newTab,pid:pid)
            },scan:{ main in
                try BrowserTabState.scan(pid:pid,for:.newTab,mainWindow:main)
            },press:{ item,main in
                try LiveMenu.pressBackgroundNewTab(item,pid:pid,expected:main,validate:validate)
            },foreground:{ main in
                // Automatic mode only. Nothing has been dispatched. Keep
                // the same running instance and AX window across activation.
                try validate()
                guard chromium else {throw Failure.unsupported}
                guard let original,!original.isTerminated,
                      try AgentCapture.foreground().isEqual(original),
                      try mainWindow(pid:pid)==main else {throw Failure.stale}
                return try await InstantCommand.foregroundTab(host:host,app:app,from:original,window:main)
            })
        } catch let failure as Failure {throw failure}
        catch {throw Failure.stale}
    }

    // A missing baseline can promote the request to the foreground.
    // After delivery, only read-only verification is available.
    static func execute<Window:Equatable>(
        pid:pid_t, warming:Bool=false, recipient:() throws -> Window, menu:() async -> LiveMenu.Item?,
        scan:(Window) throws -> BrowserTabState?, press:(LiveMenu.Item,Window) throws -> Void,
        settle:() async throws -> Void = {try await Task.sleep(for:.milliseconds(180))},
        foreground:(@MainActor (Window) async throws -> MacActions.Result)? = nil
    ) async throws -> MacActions.Result {
        try Task.checkCancellation()
        ShortcutTrace.mark(.lease)
        let pinned=try recipient()
        func check() throws {
            try Task.checkCancellation()
            guard try recipient()==pinned else {throw Failure.stale}
        }
        ShortcutTrace.mark(.menu)
        let item=await menu()
        try check()
        guard let item,item.pid==pid,item.backgroundEligible,
              LiveMenu.isNewTabCommand(item,pid:pid) else {
            ShortcutTrace.mark(.noMenu)
            throw Failure.unsupported
        }
        ShortcutTrace.mark(.tabBaseline)
        let before:BrowserTabState
        do {
            before=try await BrowserTabState.newTabBaseline(pid:pid,warming:warming,read:{try scan(pinned)},check:check)
        } catch Failure.unsupported {
            guard let foreground else {throw Failure.unsupported}
            try check()
            return try await foreground(pinned)
        }
        try check()
        try press(item,pinned)
        ShortcutTrace.mark(.readback)
        do {
            try check()
            try await settle()
            try check()
            if warming {
                let verified=try await before.verify(.newTab,background:true,read:{_ in try scan(pinned)},check:check)
                guard verified else {throw Failure.uncertain}
            } else {
                let after=try scan(pinned)
                try check()
                guard let after,before.confirms(.newTab,after:after) else {throw Failure.uncertain}
            }
        } catch {
            ShortcutTrace.mark(.noTabChange)
            throw Failure.uncertain
        }
        ShortcutTrace.mark(.tabChanged)
        return .init("Tab change verified")
    }

    static func uniqueMain<Window:Equatable>(_ main:Window,in windows:[Window]) throws {
        guard (1...64).contains(windows.count),windows.filter({$0==main}).count==1 else {throw Failure.stale}
    }

    static func requireFocused(pid:pid_t,expected:WindowWorkspaceAX.Handle) throws {
        let fields=try read(AXUIElementCreateApplication(pid),[kAXFrontmostAttribute,kAXFocusedWindowAttribute])
        guard fields[kAXFrontmostAttribute] as? Bool == true else {throw Failure.stale}
        let window=try element(fields[kAXFocusedWindowAttribute],pid:pid)
        try WindowWorkspaceAX.requireRecipient(Handle(window),expected:expected)
    }

    private static func mainWindow(pid:pid_t) throws -> Handle {
        let app=AXUIElementCreateApplication(pid)
        let fields=try read(app,[kAXFrontmostAttribute,kAXMainWindowAttribute,kAXWindowsAttribute,
                                 kAXFocusedUIElementAttribute])
        guard fields[kAXFrontmostAttribute] as? Bool == false else {throw Failure.foreground}
        guard let list=fields[kAXWindowsAttribute] as? [Any],list.count<=64 else {throw Failure.stale}
        let window=try element(fields[kAXMainWindowAttribute],pid:pid)
        let main=Handle(window)
        try uniqueMain(main,in:list.map {Handle(try element($0,pid:pid))})
        try inspect(window,main:main,pid:pid)
        if let focused=fields[kAXFocusedUIElementAttribute] {
            let child=try element(focused,pid:pid)
            if Handle(child) != main {try inspect(child,main:main,pid:pid)}
        }
        try WindowWorkspaceAX.requireRecipient(WindowWorkspaceAX.menuRecipient(pid:pid),expected:main)
        return main
    }

    private static func element(_ value:Any?,pid:pid_t) throws -> AXUIElement {
        guard let value,CFGetTypeID(value as CFTypeRef)==AXUIElementGetTypeID() else {throw Failure.stale}
        let node=value as! AXUIElement
        var owner:pid_t=0
        guard AXUIElementGetPid(node,&owner) == .success,owner==pid else {throw Failure.stale}
        return node
    }

    // Only inspect protection and ownership metadata. Never read the field's
    // value, select a page control or use AXFocusedWindow to choose the window.
    private static func inspect(_ node:AXUIElement,main:Handle,pid:pid_t) throws {
        let fields=try read(node,[kAXRoleAttribute,kAXSubroleAttribute,kAXModalAttribute,
                                  kAXMinimizedAttribute,kAXWindowAttribute,"AXProtectedContent","AXSheets"])
        guard let role=fields[kAXRoleAttribute] as? String else {throw Failure.stale}
        let subrole=fields[kAXSubroleAttribute] as? String ?? ""
        let protected=fields["AXProtectedContent"].map {($0 as? Bool) != false} ?? false
        try WindowWorkspacePolicy.checkNode(role:role,subrole:subrole,protected:protected,
            modal:fields[kAXModalAttribute] as? Bool == true,labels:[])
        if let sheets=fields["AXSheets"],(sheets as? [Any])?.isEmpty != true {throw Failure.blocked}
        if Handle(node)==main {
            guard role==kAXWindowRole,subrole==kAXStandardWindowSubrole,
                  fields[kAXModalAttribute] as? Bool == false,
                  fields[kAXMinimizedAttribute] as? Bool == false else {throw Failure.stale}
        } else {
            guard try Handle(element(fields[kAXWindowAttribute],pid:pid))==main else {throw Failure.stale}
        }
    }

    private static func read(_ node:AXUIElement,_ names:[String]) throws -> [String:Any] {
        var raw:CFArray?
        guard !Task.isCancelled,AXUIElementSetMessagingTimeout(node,0.06) == .success,
              AXUIElementCopyMultipleAttributeValues(node,names as CFArray,[],&raw) == .success,
              let values=raw as? [Any],values.count==names.count else {throw Failure.stale}
        var fields=[String:Any]()
        for (key,value) in zip(names,values) {
            if value is NSNull {continue}
            if CFGetTypeID(value as CFTypeRef)==AXValueGetTypeID(),
               AXValueGetType(value as! AXValue) == .axError {
                var error=AXError.failure
                guard AXValueGetValue(value as! AXValue,.axError,&error),
                      error == .attributeUnsupported || error == .noValue else {throw Failure.stale}
                continue
            }
            fields[key]=value
        }
        return fields
    }
}
