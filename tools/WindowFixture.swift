import AppKit

/// Test-only destination. A parent supplies a fresh run directory and a side.
/// No event injection, activation, restoration, networking or user documents.
@MainActor final class WindowFixture: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private let label = NSTextField(labelWithString: "Count 0")
    private var count = 0

    @objc private func increment(_ sender: Any?) {
        count += 1
        label.stringValue = "Count \(count)"
    }

    private func installMenu() {
        let bar = NSMenu()
        for title in ["WindowFixture", "Fixture"] {
            let menu = NSMenu(title: title)
            bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            if title == "Fixture" {
                let item = menu.addItem(withTitle: "Increment Counter", action: #selector(increment(_:)),
                                        keyEquivalent: "i")
                item.target = self
                item.keyEquivalentModifierMask = [.shift, .command]
                var parent = menu
                for title in ["Draw", "Shapes", "Solid Tools"] {
                    let nested = NSMenu(title:title)
                    parent.addItem(withTitle:title, action:nil, keyEquivalent:"").submenu = nested
                    parent = nested
                }
                let tool = parent.addItem(withTitle:"Push/Pull", action:#selector(increment(_:)), keyEquivalent:"p")
                tool.target = self
                tool.keyEquivalentModifierMask = []
            }
        }
        NSApp.mainMenu = bar
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        guard let marker = args.firstIndex(of: "--workspace-fixture"), args.indices.contains(marker + 2),
              let run = UUID(uuidString: args[marker + 1]), ["Blue", "Gold","Mint","Rose"].contains(args[marker + 2]),
              let screen = NSScreen.screens.first else { exit(2) }
        let side = args[marker + 2]
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("ws-" + run.uuidString.prefix(16), isDirectory: true)
        guard folder.resolvingSymlinksInPath().path == folder.path,
              FileManager.default.fileExists(atPath: folder.path) else { exit(2) }

        installMenu()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 288, height: 122),
                         styleMask: [.titled], backing: .buffered, defer: false)
        window = w
        w.title = "Fixture " + side
        w.isRestorable = false
        w.tabbingMode = .disallowed
        w.ignoresMouseEvents = true
        w.animationBehavior = .none
        // A nonactivating fixture cannot move the user to another desktop.
        // Make these short-lived, click-through windows present on the
        // current Space even if the active app is full-screen.
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let area = screen.visibleFrame
        let leading=side=="Blue" || side=="Mint"
        let top=side=="Mint" || side=="Rose"
        w.setFrameOrigin(NSPoint(x: leading ? area.minX + 16 : area.maxX - w.frame.width - 16,
                                 y: top ? area.maxY - w.frame.height - 16 : area.minY + 16))

        let button = NSButton(title: "Increment", target: self, action: #selector(increment(_:)))
        button.frame = NSRect(x: 12, y: 65, width: 136, height: 36)
        label.frame = NSRect(x: 162, y: 71, width: 110, height: 22)
        let field = NSTextField(frame: NSRect(x: 18, y: 20, width: 252, height: 26))
        field.placeholderString = "Note"
        field.setAccessibilityLabel("Note")
        field.isEditable = true
        w.contentView?.addSubview(button)
        w.contentView?.addSubview(label)
        w.contentView?.addSubview(field)
        w.orderBack(nil)
        // Designate the document for AXMainWindow without making it key.
        w.makeMain()
        w.displayIfNeeded()
        guard w.isVisible, w.windowNumber > 0, !NSApp.isActive else { exit(3) }

        // A window number from this process avoids a global picker or a title search.
        let ready = folder.appendingPathComponent(side + ".ready")
        let record = "\(run.uuidString) \(getpid()) \(w.windowNumber)"
        do { try Data(record.utf8).write(to: ready, options: [.atomic]) }
        catch { exit(4) }
        Task {
            // An interrupted launch may end before the parent acknowledges us.
            // Leave when its private directory disappears, or after one minute.
            for _ in 0..<120 {
                try? await Task.sleep(for: .milliseconds(500))
                if !FileManager.default.fileExists(atPath: ready.path) { break }
            }
            NSApp.terminate(nil)
        }
    }
}

let app = NSApplication.shared
let fixture = WindowFixture()
app.delegate = fixture
app.run()
