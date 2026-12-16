import AppKit
import WebKit

/// Isolated native destination for Cloudy's debug integration test.
/// It reads only its own window's events. No event taps, file contents or
/// private credentials are needed. It exits by itself even if the test fails.
@MainActor final class FixtureSurface: NSView {
    var outcomes:Set<String> = []
    var paths = [String]()
    private let output:URL
    init(output:URL) {
        self.output = output
        super.init(frame:NSRect(x:0,y:0,width:290,height:152))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Cloudy input check")
    }
    required init?(coder:NSCoder) {nil}
    override var acceptsFirstResponder:Bool {true}
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool {true}
    func report(_ name:String) {
        outcomes.insert(name)
        paths.append(name)
        try? Data(paths.joined(separator:" ").utf8).write(to:output,options:.atomic)
        needsDisplay = true
    }
    override func draw(_ dirtyRect:NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        for p in [CGPoint(x:90,y:85),CGPoint(x:199,y:43)] {
            NSColor.controlAccentColor.withAlphaComponent(0.7).setFill()
            NSBezierPath(ovalIn:NSRect(x:p.x-8,y:p.y-8,width:16,height:16)).fill()
        }
    }
    private func near(_ e:NSEvent,_ x:CGFloat,_ y:CGFloat) -> Bool {
        let p = convert(e.locationInWindow,from:nil)
        return abs(p.x-x)<2 && abs(p.y-y)<2
    }
    override func mouseDown(with e:NSEvent) {report(near(e,90,85) ? "down" : "missDown")}
    override func mouseUp(with e:NSEvent) {report(near(e,90,85) ? "up" : near(e,199,43) ? "drop" : "missUp")}
    override func mouseMoved(with e:NSEvent) {if near(e,90,85) {report("hover")}}
    override func mouseDragged(with e:NSEvent) {if !outcomes.contains("drag") {report("drag")}}
    override func scrollWheel(with e:NSEvent) {
        let magnitude = e.scrollingDeltaY
        report(near(e,90,85) && abs(magnitude-24)<1 ? "scroll" : "missScroll")
    }
    override func performKeyEquivalent(with e:NSEvent) -> Bool {
        guard e.type == .keyDown,e.modifierFlags.contains(.command) else {return false}
        switch e.charactersIgnoringModifiers {
        case "t":report("newTab")
        case "=","+":report("zoomIn")
        case "-":report("zoomOut")
        case "u":report("underline")
        default:return false
        }
        return true
    }
}

/// Separate WebKit process, static in-memory page, no network resources.
@MainActor final class WebReceipt:NSObject,WKScriptMessageHandler {
    private let sink:FixtureSurface
    init(_ sink:FixtureSurface) {self.sink=sink}
    func userContentController(_ controller: WKUserContentController,didReceive message: WKScriptMessage) {
        guard let name=message.body as? String,
              ["ready","down","up","hover","scroll","drag","drop","missDown","missUp","clicked","missScroll",
               "slider"].contains(name) else {return}
        sink.report(name)
    }
}

@MainActor final class Receiver: NSObject,NSApplicationDelegate {
    var window:NSWindow?
    private var bridge:WebReceipt?
    private var menuView:FixtureSurface?
    @objc private func offsetFrame(_ item:NSMenuItem) {
        menuView?.report("keyReceipt")
        item.title="Frame Already Offset"
        item.isEnabled=false
    }
    @objc private func groupLayers(_ item:NSMenuItem) {
        menuView?.report("menuReceipt")
        item.state = .on
    }
    @objc private func snapGuides(_ item:NSMenuItem) {
        // A menu AX press must not be mistaken for the keyboard path.
        if let event=NSApp.currentEvent,event.type == .keyDown,
           event.modifierFlags.intersection([.control,.option,.command,.shift])==[.control,.option] {
            menuView?.report("bindingReceipt")
        } else {menuView?.report("unexpectedInput")}
        item.state = .on
    }
    private func createMenus(_ view:FixtureSurface) {
        menuView=view
        let bar=NSMenu()
        func branch(_ title:String,in parent:NSMenu)->NSMenu {
            let entry=parent.addItem(withTitle:title,action:nil,keyEquivalent:"")
            let menu=NSMenu(title:title)
            menu.autoenablesItems=false
            entry.submenu=menu
            return menu
        }
        _=branch("PointerTarget",in:bar)
        let edit=branch("Timeline",in:bar)
        let key=edit.addItem(withTitle:"Offset Frame",action:#selector(offsetFrame(_:)),keyEquivalent:"k")
        key.target=self
        key.keyEquivalentModifierMask=[.command,.shift,.option]
        let tools=branch("Layer",in:branch("Canvas",in:bar))
        let binding=tools.addItem(withTitle:"Snap to Guides",action:#selector(snapGuides(_:)),keyEquivalent:"g")
        binding.target=self
        binding.keyEquivalentModifierMask=[.control,.option]
        let menu=tools.addItem(withTitle:"Group Layers",action:#selector(groupLayers(_:)),keyEquivalent:"")
        menu.target=self
        let disabled=tools.addItem(withTitle:"Disabled Action",action:#selector(groupLayers(_:)),keyEquivalent:"")
        disabled.target=self
        disabled.isEnabled=false
        NSApp.mainMenu=bar
    }
    func applicationDidFinishLaunching(_ notification:Notification) {
        guard let screen=NSScreen.screens.first,let arg=CommandLine.arguments.last,let id=UUID(uuidString:arg) else {exit(2)}
        let output=Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Pointer-\(id.uuidString).txt")
        let view=FixtureSurface(output:output)
        let w=NSWindow(contentRect:view.bounds,styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window=w
        w.title="Cloudy input check"
        w.isReleasedWhenClosed=false
        w.acceptsMouseMovedEvents=true
        w.collectionBehavior = [.moveToActiveSpace,.fullScreenAuxiliary]
        w.setFrameOrigin(CGPoint(x:screen.visibleFrame.minX+110,y:screen.visibleFrame.midY))
        if CommandLine.arguments.contains("--web") {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let channel = WebReceipt(view)
            bridge = channel
            config.userContentController.add(channel,name:"local")
            let page = WKWebView(frame:view.bounds,configuration:config)
            w.contentView = page
            guard let resource=Bundle.main.url(forResource:"PointerPage",withExtension:"html"),
                  let html=try? String(contentsOf:resource,encoding:.utf8) else {exit(2)}
            page.loadHTMLString(html,baseURL:nil)
        } else {
            w.contentView = view
            if CommandLine.arguments.contains("--menus") {createMenus(view)}
            view.report("ready")
        }
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.contentView)
        NSApp.activate()
        Task {try? await Task.sleep(for:.seconds(menuView == nil ? 8 : 18));NSApp.terminate(nil)}
    }
}
let app=NSApplication.shared
let receiver=Receiver()
app.setActivationPolicy(.regular)
app.delegate=receiver
app.run()
