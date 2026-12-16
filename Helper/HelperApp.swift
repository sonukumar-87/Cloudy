import AppKit
import AssistantShortcutKit

@main @MainActor
enum HelperApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AgentListener()
        do {
            let listener = try HelperChannel.makeListener(delegate: delegate)
            ShortcutAgent.shared.start()
            listener.resume()
            withExtendedLifetime((delegate, listener)) { app.run() }
        } catch {
            FileHandle.standardError.write(Data("Helper signing check failed.\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
