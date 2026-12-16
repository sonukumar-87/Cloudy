#if DEBUG
import AppKit
import AssistantControl
import AssistantScreenText
import SwiftUI

/// Debug-only native integration test. All commands are fixed, and the lease
/// requires the separate project fixture to stay in front for every event.
@MainActor enum PointerSelfTest {
    static func run() async -> Int32 {
        if CommandLine.arguments.contains("--isolated-chrome") {return await ShortcutSelfTest.run()}
        if CommandLine.arguments.contains("--preview-controls") { return preview() }
        if let option = CommandLine.arguments.firstIndex(of:"--electron-runtime"),
           CommandLine.arguments.indices.contains(option+1) {
            let app = URL(fileURLWithPath: CommandLine.arguments[option+1],isDirectory:true)
            guard app.lastPathComponent=="Electron.app",Bundle(url:app)?.bundleIdentifier=="com.github.Electron" else {return 2}
            return await run(web:true,chromium:app)
        }
        let native = await run(web:false)
        guard native==0,!CommandLine.arguments.contains("--menus") else {return native}
        return await run(web:true)
    }
    private static func preview()->Int32 {
        let url = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("Previews/Cloudy-controls.png")
        let sample = VStack(spacing:32) {
            HStack(spacing:30) {
                CloudActivity(title:"",recording:true,complete:false,level:0.42,motion:true,
                              expand:{},stop:{},handsFree:true)
                CloudActivity(title:"",recording:false,complete:false,level:0.13,motion:true,
                              expand:{},stop:{},handsFree:true,sharing:true,stage:.writing)
                CloudActivity(title:"Done",recording:false,complete:true,level:0,motion:false,
                              expand:{},stop:{})
            }
            CloudActivity(title:"",recording:true,complete:false,level:0.67,motion:true,expand:{},stop:{},
                          handsFree:true,caption:"And then open Notes")
            CloudActivity(title:"",recording:false,complete:false,level:0.08,motion:false,expand:{},stop:{},
                          handsFree:true,prompt:.paused("Paused",resume:{},cancel:{}))
            HStack(spacing:36) {
                ForEach(0..<3,id:\.self) { index in
                    let down = index == 1
                    let shape = Path(CursorFlight.outline(contact:down))
                        .applying(.init(a:1,b:0,c:0,d:-1,tx:down ? 13 : 8,ty:down ? 13 : 8))
                    shape.fill(.black).overlay(shape.stroke(.white,style:.init(lineWidth:1.2,lineJoin:.round)))
                        .frame(width:26,height:26).shadow(color:.black.opacity(0.38),radius:2.1,y:1.3)
                }
            }
        }
        .fixedSize().padding(36)
        .background(LinearGradient(colors:[.init(white:0.21),.init(white:0.55),.init(white:0.94)],
                                   startPoint:.topLeading,endPoint:.bottomTrailing))
        let renderer = ImageRenderer(content:sample)
        renderer.scale = 2
        guard let image=renderer.cgImage,let data=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:])
        else {return 1}
        do {try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try data.write(to:url,options:.atomic)
            return 0
        } catch {return 2}
    }
    private static func run(web:Bool,chromium:URL?=nil) async -> Int32 {
        guard CGPreflightPostEventAccess(),CGPreflightListenEventAccess(),AXIsProcessTrusted(),
              let screen = NSScreen.screens.first, let displayID = AgentCapture.displayID(screen) else {
            print("Pointer test needs existing input permission")
            return 2
        }
        let location = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/Fixtures",isDirectory:true)
        let fixture = location.appendingPathComponent("PointerTarget.app")
        guard Bundle(url:fixture)?.bundleIdentifier == "local.desktopassistant.fixture.pointer" else {print("Run tools/build-test-screen --pointer first");return 2}
        let uuid = UUID().uuidString
        let result = location.appendingPathComponent("Pointer-\(uuid).txt")
        defer {try? FileManager.default.removeItem(at:result)}
        let marker = AgentCursor()
        defer {marker.hide()}
        do {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            let menus=CommandLine.arguments.contains("--menus") && !web && chromium == nil
            config.arguments = web ? ["--web",uuid] : menus ? ["--menus",uuid] : [uuid]
            let target = chromium ?? fixture
            if chromium != nil {
                let script=location.deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("tools/PointerChromium.cjs")
                config.arguments = ["--user-data-dir="+location.appendingPathComponent("Chromium").path,script.path,uuid]
            }
            let receiver = try await NSWorkspace.shared.openApplication(at:target,configuration:config)
            guard receiver.bundleURL?.standardizedFileURL.path == target.standardizedFileURL.path else {return 2}
            defer {receiver.terminate()}
            for _ in 0..<80 {
                try await Task.sleep(for:.milliseconds(50))
                if receiver.isActive && NSWorkspace.shared.frontmostApplication == receiver &&
                    (try? String(contentsOf:result,encoding:.utf8))?.contains("ready") == true {break}
            }
            guard (try? String(contentsOf:result,encoding:.utf8))?.contains("ready")==true else {
                print("Fixture did not become ready")
                return 2
            }
            try await Task.sleep(for:.milliseconds(160))
            let assistance=WindowAccessibilitySession()
            let changed=assistance.select(receiver.processIdentifier)
            print("Local tree requested",changed)
            defer {assistance.finish()}
            if menus {
                return try await LiveMenuSelfTest.fixture(receiver:receiver,result:result)
            }
            // The test explicitly exercises accessibility. Production sends
            // the first screenshot immediately while Electron populates AX.
            if changed || chromium != nil {
                let t=ContinuousClock.now
                var ready = false
                for _ in 0..<35 {
                    if let sample=try? await WindowReader.snapshot(pid:receiver.processIdentifier),
                       sample.nodes.contains(where:{$0.role=="AXSlider"}) {ready = true;break}
                    try await Task.sleep(for:.milliseconds(80))
                }
                print("Fixture AX warmup",t.duration(to:.now),"slider available",ready)
            }
            let bounds = CGDisplayBounds(displayID)
            let space = PictureSpace(displayID:displayID,bounds:bounds,size:bounds.size)
            guard let before = CGEvent(source:nil)?.location else {return 2}
            var alwaysStationary = true
            let origin = CGPoint(x:screen.visibleFrame.minX+110,y:screen.visibleFrame.midY)
            func pixel(_ x:Double,_ y:Double) -> CGPoint {
                CursorFlight.picture(CGPoint(x:x+origin.x,y:y+origin.y),space:space,screen:screen.frame)
            }
            // Use the saved Instant mode equivalent in the AppKit test and
            // exercise ordinary interpolation in both web engines.
            let instant = !web
            let start = marker.origin(space:space,screen:screen,animated:true)
            let input = DesktopInput(space:space,pointer:instant ? start : pixel(50,40),motion:instant ? "Instant":"Balanced",keyDelay:0,
                pressMS:42,symbolic:false,guardTarget:{
                    guard receiver.isActive,NSWorkspace.shared.frontmostApplication?.processIdentifier == receiver.processIdentifier,
                          DesktopFocus.target()?.processIdentifier == receiver.processIdentifier else {throw AgentFailure.stale}
                },cursor:{point,angle,down in
                    marker.show(point,angle:angle,pressed:down,screen:screen,space:space,instant:instant)
                    if CGEvent(source:nil)?.location != before {alwaysStationary = false}
                })
            input.useIndependentPointer(refreshHz:screen.maximumFramesPerSecond)
            try input.start()
            defer {input.stop()}
            if web {
                var toPage = DesktopCommand(.move,line:1)
                toPage.points = [pixel(42,85)]
                try await input.execute(toPage)
                try await Task.sleep(for:.milliseconds(70))
            }
            for kind:DesktopCommand.Kind in [.move,.click,.scroll,.drag] {
                var command = DesktopCommand(kind,line:1)
                if kind == .move {command.points = [pixel(90,85)]}
                if kind == .drag {command.points = [pixel(199,43)]}
                if kind == .scroll {command.numbers = [24]}
                try await input.execute(command)
                if instant && kind == .move {
                    let point = AgentCursor.anchor(pixel(90,85),space:space,screen:screen.frame)
                    let home = AgentCursor.anchor(start,space:space,screen:screen.frame)
                    let fromBadge = marker.position == home && marker.destination == point
                    guard input.pointer == pixel(90,85),fromBadge || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    else {print("Pointer check failed at the launch anchor");return 1}
                    // A down/up at the destination must not cut the visual
                    // departure short, even for an instantaneous AX action.
                    marker.acknowledgePress()
                    try await Task.sleep(for:.milliseconds(100))
                    guard marker.position == point,marker.destination == nil else {
                        print("Pointer check failed at landing");return 1
                    }
                    print("Instant target available during departure",fromBadge,"settled on target",marker.position == point)
                }
                try await Task.sleep(for:.milliseconds(web && kind == .move ? 220 : 90))
            }
            var rangeResult:Double?
            if web {
                var move = DesktopCommand(.move,line:1)
                move.points=[pixel(90,128)]
                try await input.execute(move)
                var drag = DesktopCommand(.drag,line:2)
                drag.points=[pixel(199,128)]
                try await input.execute(drag)
                try await Task.sleep(for:.milliseconds(230))
                let app = AXUIElementCreateApplication(receiver.processIdentifier)
                var targetControl:AXUIElement?
                let pt=space.global(pixel(199,128))
                if AXUIElementCopyElementAtPosition(app,Float(pt.x),Float(pt.y),&targetControl) == .success,let targetControl {
                    var val:CFTypeRef?
                    if AXUIElementCopyAttributeValue(targetControl,"AXValue" as CFString,&val) == .success,let num=val as? NSNumber {
                        rangeResult = num.doubleValue
                    }
                }
            }

            let visible = marker.isVisible && marker.ignoresInput
            marker.rest(after:0)
            try await Task.sleep(for:.milliseconds(380))
            for key in web ? [] : ["t","equal","minus","u"] {
                var parser = CommandStream()
                try parser.append("hold command\npress \(key)\nrelease")
                for item in try parser.finish(size:space.size,pointer:input.pointer) {
                    try await input.execute(item)
                }
                try await Task.sleep(for:.milliseconds(80))
            }
            let stationary = alwaysStationary && CGEvent(source:nil)?.location == before
            let receipt = try String(contentsOf:result,encoding:.utf8)
            let keys = ["newTab","zoomIn","zoomOut","underline"]
            let events = receipt.split(separator:" ").map(String.init)
            let preHover = events.prefix(while:{$0 != "down"}).contains("hover")
            let scope = chromium != nil ? "Chromium" : web ? "WebKit" : "AppKit"
            let grip = events.filter{$0=="down"}.count == 2 && ["up","drag","drop"].allSatisfy(events.contains)
            let keysOK = web || events.suffix(4).elementsEqual(keys)
            let webAction = !web || (events.contains("clicked") && events.contains("slider") && (rangeResult ?? 0) > 90)
            let requested = stationary && visible && !marker.isVisible && grip && keysOK && webAction &&
                events.contains("scroll") && events.contains("hover") && !events.contains(where:{$0.hasPrefix("miss")})
            print(scope,"click, rest, wheel and drag",requested,"stationary",stationary,"marker visible",visible,"returned",!marker.isVisible)
            print(scope,"hover before button down",preHover,"post-click hover",events.contains("hover"))
            if web {print(scope,"slider from zero to",rangeResult ?? -1,"confirmed by page",events.contains("slider"))}
            else {print(scope,"new tab, zoom and underline chords",keysOK)}
            // A real click followed by hover is distinct from CSS hover alone.
            // Surface both outcomes. Never let one stand in for the other.
            return !requested ? 1 : !preHover ? 4 : 0
        } catch {
            print("Pointer check failed",error.localizedDescription)
            return 3
        }
    }
}
#endif
