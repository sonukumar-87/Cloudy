import AppKit

// A standalone, isolated window for cross-application shortcut tests.
// It never reads another window, inspects input, or registers shortcuts.
@MainActor final class SpaceCheck: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 470),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let message = NSTextField(labelWithString: "Windowed test")
    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "Shortcut test surface"
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        let actions = NSStackView(views: [
            message, NSButton(title: "Enter full screen", target: self, action: #selector(enter)),
            NSButton(title: "Finish check", target: self, action: #selector(finish))])
        message.font = .systemFont(ofSize: 24, weight: .semibold)
        actions.orientation = .vertical
        actions.spacing = 16
        actions.translatesAutoresizingMaskIntoConstraints = false
        let view = window.contentView!
        view.addSubview(actions)
        NSLayoutConstraint.activate([actions.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     actions.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
    @objc func enter() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
    }
    @objc func finish() { NSApp.terminate(nil) }
    func windowDidEnterFullScreen(_ notification: Notification) { message.stringValue = "Full screen test active" }
    func windowDidExitFullScreen(_ notification: Notification) { message.stringValue = "Windowed test" }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
let app = NSApplication.shared
let fixture = SpaceCheck()
app.setActivationPolicy(.regular)
app.delegate = fixture
app.run()
