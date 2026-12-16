#if DEBUG
import AppKit
import AssistantScreenText
import AssistantCore
import AssistantControl

/// Exercise the production command path on a private, disposable Chrome
/// window. Do not inspect, select, type into or quit an existing browser.
@MainActor enum ShortcutSelfTest {
    private static func attribute(_ node:AXUIElement,_ key:String)->CFTypeRef? {
        var result:CFTypeRef?
        AXUIElementSetMessagingTimeout(node,0.10)
        guard AXUIElementCopyAttributeValue(node,key as CFString,&result) == .success else {return nil}
        return result
    }
    private static func tabs(_ app:NSRunningApplication)->(count:Int,first:Bool)? {
        guard app.isActive,NSWorkspace.shared.frontmostApplication?.processIdentifier==app.processIdentifier else {return nil}
        let root=AXUIElementCreateApplication(app.processIdentifier)
        guard let target=attribute(root,"AXFocusedWindow"),CFGetTypeID(target)==AXUIElementGetTypeID() else {return nil}
        let window=target as! AXUIElement
        let testTitle=(attribute(window,"AXTitle") as? String)?.contains("Cloudy isolated shortcut check") == true
        var queue=[window],cursor=0,buttons=0
        var paths=[""],printed=0
        while cursor<queue.count,cursor<200 {
            let node=queue[cursor]
            cursor+=1
            let role=attribute(node,"AXRole") as? String ?? ""
            if role=="AXWebArea" {continue}
            let sub=(attribute(node,"AXSubrole") as? String) ?? ""
            let path=paths[cursor-1]+"/"+role+(sub.hasPrefix("AX") ? ":"+sub : "")
            if CommandLine.arguments.contains("--tab-roles"),printed<3,
               ["AXRadioButton","AXTab","AXTabGroup"].contains(role) {
                print("Chrome tab structure",path,"value",attribute(node,"AXValue") as? Bool as Any,"selected",attribute(node,"AXSelected") as? Bool as Any)
                printed+=1
            }
            if role=="AXTabGroup",let list=attribute(node,"AXTabs") as? [AXUIElement],!list.isEmpty {
                return (list.count,testTitle)
            }
            if role=="AXRadioButton" || role=="AXTab" {buttons+=1}
            if let more=attribute(node,"AXChildren") as? [AXUIElement] {
                queue.append(contentsOf:more.prefix(80))
                paths.append(contentsOf:repeatElement(path,count:min(80,more.count)))
            }
        }
        return (buttons,testTitle)
    }

    private static func clickFixture(_ browser:NSRunningApplication) async throws -> Bool {
        let pid=browser.processIdentifier
        for iteration in 0..<34 {
            guard try AgentCapture.foreground().processIdentifier==pid else {throw AgentFailure.stale}
            let tree=try await WindowReader.snapshot(pid:pid)
            if iteration==0 || iteration==15 || iteration==33 {
                print("Chrome AX",iteration,"count",tree.nodes.count,"partial",tree.partial,
                      "web",tree.nodes.contains{$0.role=="AXWebArea"},
                      "depth",tree.nodes.map{$0.path.split(separator:".").count}.max() ?? 0,
                      "fixture",tree.nodes.first{$0.label.contains("Cloudy local test button")}?.role ?? "absent")
            }
            if let box=tree.nodes.first(where:{$0.role=="AXButton" && $0.label.contains("Cloudy local test button")})?.bounds {
                let target=CGPoint(x:box.midX,y:box.midY)
                guard tree.lease.bounds?.contains(target)==true,
                      let display=NSScreen.screens.compactMap(AgentCapture.displayID).first(where:{CGDisplayBounds($0).contains(target)})
                else {return false}
                let rect=CGDisplayBounds(display)
                let space=PictureSpace(displayID:display,bounds:rect,size:rect.size)
                let point=space.picture(target)
                let input=DesktopInput(space:space,pointer:point,motion:"Balanced",keyDelay:0,pressMS:30,
                    symbolic:false,guardTarget:{
                        guard try AgentCapture.foreground().processIdentifier==pid,
                              try WindowReader.lease(pid:pid).sameWindow(as:tree.lease)
                        else {throw AgentFailure.stale}
                    },cursor:{_,_,_ in})
                input.useIndependentPointer(refreshHz:60)
                try input.start()
                defer {input.stop()}
                var move=DesktopCommand(.move,line:1)
                move.points=[point]
                try await input.execute(move)
                try await input.execute(DesktopCommand(.click,line:2))
                for _ in 0..<15 {
                    try await Task.sleep(for:.milliseconds(40))
                    let after=try await WindowReader.snapshot(pid:pid)
                    if after.nodes.contains(where:{$0.role=="AXButton" && $0.label.contains("Clicked once")}) {return true}
                }
                print("Chrome fixture click receipt missing")
                return false
            }
            try await Task.sleep(for:.milliseconds(70))
        }
        print("Chrome fixture button unavailable")
        return false
    }
    private static func finish(_ browser:NSRunningApplication,base:URL) {
        browser.terminate()
        let limit=Date().addingTimeInterval(3)
        while !browser.isTerminated,Date()<limit {RunLoop.current.run(until:Date().addingTimeInterval(0.05))}
        if browser.isTerminated {try? FileManager.default.removeItem(at:base)}
    }
    static func run() async ->Int32 {
        let chrome=URL(fileURLWithPath:"/Applications/Google Chrome.app")
        guard AXIsProcessTrusted(),CGPreflightPostEventAccess(),CGPreflightListenEventAccess(),
              Bundle(url:chrome)?.bundleIdentifier=="com.google.Chrome" else {print("Missing Chrome or existing input access");return 2}
        let prior=NSRunningApplication.runningApplications(withBundleIdentifier:"com.google.Chrome").map(\.processIdentifier)
        let base=Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/Fixtures/ChromeCheck-"+UUID().uuidString,isDirectory:true)
        let page=base.appendingPathComponent("index.html")
        let profile=base.appendingPathComponent("data",isDirectory:true)
        do {
            try await VoiceEncoder.shared.prime()
            await SpeechAudience.shared.prepare()
            print("Local model ready",Bundle.main.url(forResource:"wespeaker_v2",withExtension:"mlmodelc",subdirectory:"VoiceMatch") != nil)
            try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try "<title>Cloudy isolated shortcut check</title><h2>Cloudy shortcut check</h2><button style='padding:20px' onclick='this.textContent=++window.clickCount===1?&quot;Clicked once&quot;:&quot;Duplicate&quot;'>Cloudy local test button</button><script>window.clickCount=0</script>".write(to:page,atomically:true,encoding:.utf8)
            let config=NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance=true
            config.arguments=["--user-data-dir="+profile.path,"--incognito","--disable-sync","--disable-background-networking",
                              "--no-first-run","--no-default-browser-check","--disable-default-apps","--disable-extensions",
                              "--host-resolver-rules=MAP * ~NOTFOUND","--window-size=740,500",page.absoluteString]
            let browser=try await NSWorkspace.shared.openApplication(at:chrome,configuration:config)
            let pid=browser.processIdentifier
            guard !prior.contains(pid),browser.bundleURL?.standardizedFileURL.path==chrome.path else {return 2}
            defer {finish(browser,base:base)}
            let session=WindowAccessibilitySession()
            defer {session.finish()}
            if !browser.isActive {
                _=browser.activate(options:[])
            }
            var ready=false
            for _ in 0..<55 {
                try await Task.sleep(for:.milliseconds(120))
                if browser.isActive {
                    if session.select(pid) {print("Chrome page accessibility requested")}
                    if let tree=tabs(browser),tree.first,tree.count==1 {ready=true;break}
                }
            }
            guard ready else {
                let tree=tabs(browser)
                print("Chrome fixture not ready",browser.isActive,tree?.count ?? -1,tree?.first ?? false,"terminated",browser.isTerminated,"launched",browser.isFinishedLaunching)
                return 1
            }
            let mouse=CGEvent(source:nil)?.location
            if CommandLine.arguments.contains("--with-layout") {
                try await LiveMenuSelfTest.layout(browser)
            }
            if CommandLine.arguments.contains("--with-click") {
                let receipt=try await clickFixture(browser)
                let stationary=CGEvent(source:nil)?.location==mouse
                print("Chrome page button confirmed",receipt,"stationary",stationary)
                guard receipt,stationary else {return 9}
            }
            // Feed already-final command text through a single continuous
            // session. No recording, speaker samples, or planner calls.
            let suite="Cloudy.isolated.chrome."+UUID().uuidString
            guard let defaults=UserDefaults(suiteName:suite) else {return 3}
            defer {defaults.removePersistentDomain(forName:suite)}
            let store=SettingsStore(defaults:defaults)
            let composer=ComposerSession(respond:{_,_,_ in throw AgentFailure.invalid})
            composer.canRecord={true}
            let input=VoiceSession()
            composer.bindLiveVoice(input,store:store,reference:nil)
            defer {composer.stop()}
            input.onWords={ n,text in
                composer.acceptLocalFinal(text,turn:n,store:store,accepted:input.acceptedDirective)
            }
            var sent=[InstantCommand]()
            var receipt:MacActions.Result?
            composer.runInstant={action in
                guard try AgentCapture.foreground().processIdentifier==pid,
                      browser.isActive,!browser.isTerminated else {throw AgentFailure.inactive}
                sent.append(action)
                do {
                    let result=try await action.run()
                    receipt=result
                    return result
                } catch InstantCommand.Fallback.needsAgent {
                    print("Local command required a screen recheck")
                    throw AgentFailure.invalid
                } catch let issue as AgentFailure {
                    print("Local command failed",issue)
                    throw issue
                } catch let issue as DesktopInputFailure.AtLine {
                    print("Local command failed",issue.reason)
                    throw issue
                } catch {
                    print("Local command failed",String(describing:type(of:error)))
                    throw error
                }
            }
            for (utterance,expected,first) in [("Open a new tab in Chrome",2,false),("Go to the previous tab",2,true),
                                                ("Go to the next tab",2,false),("Cloudy, make another tab",3,false),
                                                ("In Chrome open the new tab",4,false)] {
                try await Task.sleep(for:.milliseconds(175))
                guard let action=InstantCommand.parse(utterance),case .shortcut=action,
                      try AgentCapture.foreground().processIdentifier==pid else {return 3}
                let start=DispatchTime.now().uptimeNanoseconds
                let before=sent.count
                receipt=nil
                input.receiveCaption(utterance,final:true)
                await composer.waitForTask()
                guard sent.count==before+1,sent.last==action,let status=receipt,
                      composer.mode == .recording,composer.queuedSpeech.isEmpty else {
                    print("Final command did not finish in the same session",before,sent.count,receipt != nil,composer.mode,composer.queuedSpeech.count)
                    return 11
                }
                print("Final to shortcut return ms",(DispatchTime.now().uptimeNanoseconds-start)/1_000_000)
                print("Chrome structural receipt",status.title)
                if CommandLine.arguments.contains("--require-tab-receipt"), status.title != "Tab change verified" {return 10}
                guard !status.problem else {return 4}
                var confirmed=false
                for _ in 0..<24 {
                    try await Task.sleep(for:.milliseconds(35))
                    if let tree=tabs(browser),tree.count==expected,tree.first==first {confirmed=true;break}
                }
                let elapsed=(DispatchTime.now().uptimeNanoseconds-start)/1_000_000
                let result=tabs(browser)
                let stationary=CGEvent(source:nil)?.location==mouse
                print("Chrome keyboard",expected,"observed",result?.count ?? -1,"verified",confirmed,"stationary",stationary,"ms",elapsed)
                guard confirmed,stationary,result?.count==expected else {return 5}
            }
            if CommandLine.arguments.contains("--with-layout") {
                try await LiveMenuSelfTest.newTab(browser)
                var observed=false
                for _ in 0..<24 {
                    try await Task.sleep(for:.milliseconds(45))
                    if tabs(browser)?.count==5 {observed=true;break}
                }
                print("Chrome menu fifth tab independently verified",observed,"stationary",CGEvent(source:nil)?.location==mouse)
                guard observed,CGEvent(source:nil)?.location==mouse else {return 10}
            }
            session.finish()
            guard try AgentCapture.foreground().processIdentifier==pid else {return 3}
            let root=AXUIElementCreateApplication(pid)
            if let flag=attribute(root,"AXEnhancedUserInterface") as? Bool {
                print("Chrome accessibility after release",flag)
            }
            return 0
        } catch is InstantCommand.Fallback {print("Chrome shortcut declined before posting");return 6}
        catch let e as DesktopInputFailure.AtLine {print("Shortcut error",e.line,e.reason);return 7}
        catch let e as DesktopInputFailure {print("Shortcut check input error",e);return 7}
        catch {print("Shortcut check stopped",String(describing:type(of:error)),(error as NSError).code,(error as? LocalizedError)?.errorDescription ?? "");return 8}
    }
}
#endif
