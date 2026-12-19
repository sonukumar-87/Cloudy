#if DEBUG
import AppKit
import AssistantCore
import AssistantScreenText
import AssistantControl

/// Only called by the isolated signed integration fixtures. No text, image,
/// speech or other user data is transmitted or written by these checks.
@MainActor enum LiveMenuSelfTest {
    /// Read the menus of unlaunched, system-provided apps. No windows, labels,
    /// documents or account data are included in the output. No actions are sent.
    static func checkSystemMenus() async -> Int32 {
        guard AXIsProcessTrusted() else {print("Menu audit needs Accessibility access.");return 2}
        let items:[(String,String,[String])]=[
            ("Calculator","com.apple.calculator",["Basic","Scientific","Programmer","Show History"]),
            ("Freeform","com.apple.freeform",["New Board","Zoom In","Zoom Out","Actual Size"]),
            ("Notes","com.apple.Notes",["New Note","Zoom In","Zoom Out","Make Text Smaller"]),
            ("TextEdit","com.apple.TextEdit",["New","Bigger","Smaller","Zoom In"])
        ]
        let workspace=NSWorkspace.shared
        let initial=workspace.frontmostApplication?.processIdentifier
        print("app,goal,budget_ms,elapsed_ms,items,complete,timed_out,matched,shortcut")
        for (name,identifier,goals) in items {
            let url=URL(fileURLWithPath:"/System/Applications/\(name).app")
            guard NSRunningApplication.runningApplications(withBundleIdentifier:identifier).isEmpty,
                  Bundle(url:url)?.bundleIdentifier==identifier else {print("Skipped \(name)");continue}
            let options=NSWorkspace.OpenConfiguration()
            options.activates=false
            options.hides=true
            options.addsToRecentItems=false
            options.promptsUserIfNeeded=false
            guard let app=try? await workspace.openApplication(at:url,configuration:options) else {
                print("Unavailable \(name)");continue
            }
            defer {
                if app.isHidden && !app.isActive && !app.isTerminated {app.terminate()}
            }
            try? await Task.sleep(for:.seconds(2))
            for budget in [85,240,800] {
                for goal in goals {
                    guard !app.isTerminated,!app.isActive,
                          initial==workspace.frontmostApplication?.processIdentifier else {
                        print("Foreground changed");return 3
                    }
                    let pid=app.processIdentifier,start=ContinuousClock.now
                    let scan=await LiveMenu.scan(pid:pid,budget:.milliseconds(budget),goal:goal)
                    let choices=LiveMenu.choices(scan.items,pid:pid,goal:goal,includeBindings:true)
                    let found=LiveMenu.direct(goal,catalog:scan.items,offered:choices,pid:pid,app:name,lookup:true)
                    let bound=found.map{choices[$0-1].binding != nil} ?? false
                    let time=Int(start.duration(to:.now) / .milliseconds(1))
                    print("\(name),\(goal),\(budget),\(time),\(scan.items.count),\(scan.complete),\(scan.timedOut),\(found != nil),\(bound)")
                }
            }
        }
        return 0
    }

    private final class Ephemeral:UserDefaults {
        override func data(forKey key:String)->Data? {nil}
        override func set(_ value:Any?,forKey key:String) {}
    }
    private static func command(_ text:String,on frame:AgentFrame) throws -> DesktopCommand {
        let batch=try CommandParser.parse(text,size:frame.space.size,pointer:frame.pointer)
        guard batch.count==1,let command=batch.first else {throw AgentFailure.invalid}
        return command
    }
    private static func require(_ app:NSRunningApplication) throws {
        guard !app.isTerminated,app.isActive,try AgentCapture.foreground().processIdentifier==app.processIdentifier
        else {throw AgentFailure.interrupted}
    }
    private static func desktop()->AgentDesktop {
        AgentDesktop(settings:SettingsStore(defaults:Ephemeral()),ink:AgentInk(),onTakeover:{})
    }
    private static func snapshot(_ world:AgentDesktop,_ app:NSRunningApplication) async throws -> AgentFrame {
        try require(app)
        let frame=try await world.observeSettledWindow {try require(app)}
        try require(app)
        guard frame.ax.lease.pid==app.processIdentifier else {throw AgentFailure.interrupted}
        return frame
    }
    private static func choose(_ name:String,frame:inout AgentFrame) throws -> DesktopCommand {
        frame.offeredMenus=LiveMenu.choices(frame.menuItems,pid:frame.ax.lease.pid,goal:name)
        let matches=frame.offeredMenus.indices.filter{frame.offeredMenus[$0].label==name}
        print("Menu read",frame.menuItems.count,"offered",frame.offeredMenus.count,"exact",matches.count)
        guard matches.count==1,let index=matches.first else {throw AgentFailure.invalid}
        let target=frame.offeredMenus[index]
        print("Fixture route",target.route,target.binding?.display ?? "AX",target.checked ? "checked":"unchecked")
        return try command("menu #\(index+1)",on:frame)
    }
    static func fixture(receiver:NSRunningApplication,result:URL) async throws -> Int32 {
        let world=desktop()
        defer {world.release();world.endInteraction(completed:false)}
        let mouse=CGEvent(source:nil)?.location
        var frame=try await snapshot(world,receiver)
        guard !frame.menuItems.contains(where:{$0.label=="Disabled Action"}) else {return 10}
        let input=try choose("Offset Frame",frame:&frame)
        guard frame.offeredMenus.first(where:{$0.label=="Offset Frame"})?.binding?.display=="⌥⇧⌘K" else {return 11}
        let delivered=try await world.execute(input,on:frame)
        guard delivered.contains("shortcut") else {return 12}
        try await Task.sleep(for:.milliseconds(150))
        guard try String(contentsOf:result,encoding:.utf8).contains("keyReceipt") else {return 13}
        do {
            _=try await world.execute(input,on:frame)
            return 14
        } catch AgentFailure.stale {print("Stale action declined after menu changed")}
        if CommandLine.arguments.contains("--default-shortcuts") {
            let settings=SettingsStore(defaults:Ephemeral())
            guard !settings.enabled("localFast") else {return 17}
            let route=AgentRoute(store:settings,profiles:AgentProfiles(owner:settings.profile),custom:nil)
            let loop=AgentLoop(world:world,store:settings,limit:1,route:route) {_,_,_ in
                throw CredentialIssue.missing
            }
            let began=ContinuousClock.now
            let selection=try await loop.run("Please choose Snap to Guides from the Canvas menu",spoken:true)
            let posts=try String(contentsOf:result,encoding:.utf8).split(separator:" ")
            let key=posts.filter{$0=="bindingReceipt"}.count
            let same=CGEvent(source:nil)?.location==mouse
            print("Default menu verified",selection.completed,"control option G",key,
                  "stationary",same,"calls",selection.calls,"elapsed",began.duration(to:.now))
            guard key==1,!posts.contains("unexpectedInput"),selection.completed,selection.calls==0,same else {return 18}
        }
        frame=try await snapshot(world,receiver)
        let nested=try choose("Group Layers",frame:&frame)
        if CommandLine.arguments.contains("--local-loop") {
            // Real foreground menu and real effect. This transport never
            // contacts an API and must not be called by the local planner.
            let loop=AgentLoop(world:world,store:SettingsStore(defaults:Ephemeral()),limit:1,preferLocal:true) {_,_,_ in
                throw CredentialIssue.missing
            }
            let began=ContinuousClock.now
            let selection=try await loop.run("Please group layers",spoken:false)
            print("Local menu end to end",selection.completed,"calls",selection.calls,"steps",selection.steps,
                  "elapsed",began.duration(to:.now))
            guard selection.completed,selection.calls==0,selection.steps==1 else {return 15}
        } else {
            let receipt=try await world.execute(nested,on:frame)
            guard receipt.contains("menu action") else {return 15}
        }
        try await Task.sleep(for:.milliseconds(140))
        let posts=try String(contentsOf:result,encoding:.utf8).split(separator:" ")
        let same=CGEvent(source:nil)?.location==mouse
        let key=posts.filter{$0=="keyReceipt"}.count,menu=posts.filter{$0=="menuReceipt"}.count
        frame=try await snapshot(world,receiver)
        let checked=frame.menuItems.contains{$0.label=="Group Layers" && $0.checked}
        print("Isolated key receipts",key,"nested menu receipts",menu,"checked",checked,"stationary",same)
        return key==1 && menu==1 && same && checked ? 0 : 16
    }
    static func layout(_ app:NSRunningApplication) async throws {
        let world=desktop()
        defer {world.release();world.endInteraction(completed:false)}
        let mouse=CGEvent(source:nil)?.location
        let diagnose=CommandLine.arguments.contains("--layout-observe")
        var success=true
        func external()->CGRect? {
            let windows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]]
            guard let row=windows?.first(where:{ $0[kCGWindowOwnerPID as String] as? Int==Int(app.processIdentifier) &&
                                                $0[kCGWindowLayer as String] as? Int==0 }),
                  let bounds=row[kCGWindowBounds as String] as? [String:Any],
                  let rect=CGRect(dictionaryRepresentation:bounds as CFDictionary) else {return nil}
            return rect
        }
        for placement in [WindowPlacement.left,.left,.right,.fill,.left] {
            if diagnose {print("Begin placement",placement.rawValue)}
            let frame=try await snapshot(world,app)
            guard let start=frame.ax.lease.bounds,let area=frame.workArea,
                  let target=WindowPlacement.target(placement,in:area,current:start) else {throw AgentFailure.stale}
            let now=ContinuousClock.now
            if diagnose {print("Initial AX",start,"CG",external() ?? .zero)}
            let cmd=try command("window "+placement.rawValue,on:frame)
            let receipt=try await world.execute(cmd,on:frame)
            let elapsed=now.duration(to:.now)
            try await Task.sleep(for:.milliseconds(115))
            try require(app)
            let lease=try WindowReader.lease(pid:app.processIdentifier)
            guard let end=lease.bounds else {throw AgentFailure.stale}
            let verified=WindowPlacement.matches(end,target:target) && WindowPlacement.matches(external() ?? .zero,target:target)
            let stationary=mouse==CGEvent(source:nil)?.location
            print("Isolated Chrome",receipt,"independent",verified,"stationary",stationary,"elapsed",elapsed)
            if diagnose {print("Final AX",end,"CG",external() ?? .zero)}
            success=success && verified && receipt.contains("verified")
            guard (success || diagnose),stationary,lease.window==frame.ax.lease.window else {throw AgentFailure.invalid}
        }
        if !success {print("Layout mismatch in diagnostic run")}
    }
    static func newTab(_ app:NSRunningApplication) async throws {
        let world=desktop()
        defer {world.release();world.endInteraction(completed:false)}
        var frame=try await snapshot(world,app)
        let input=try choose("New Tab",frame:&frame)
        print("Isolated Chrome",try await world.execute(input,on:frame))
    }
}
#endif
