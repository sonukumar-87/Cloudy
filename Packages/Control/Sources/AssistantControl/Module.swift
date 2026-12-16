import AppKit

/// Lookup by exact installed name only. Never pass the query to a shell or
/// treat it as a file path. Stop on ambiguity instead of picking a copy.
public enum InstalledApp {
    private static let aliases = ["chrome":"Google Chrome","vscode":"Visual Studio Code",
        "vs code":"Visual Studio Code","settings":"System Settings","preferences":"System Settings",
        "text edit":"TextEdit","appstore":"App Store","photos app":"Photos","calendar app":"Calendar",
        "terminal app":"Terminal","edge":"Microsoft Edge","brave":"Brave Browser"]
    public static func resolve(_ request:String) -> URL? {
        let name = aliases[request.lowercased()] ?? request
        guard (1...70).contains(name.count), !name.contains("/"), !name.contains("..") else { return nil }
        // Camera requests must only launch Apple's installed camera app.
        if name.caseInsensitiveCompare("Photo Booth") == .orderedSame {
            let app = URL(fileURLWithPath:"/System/Applications/Photo Booth.app")
            guard let bundle = Bundle(url:app), bundle.bundleIdentifier == "com.apple.PhotoBooth",
                  bundle.executableURL != nil else { return nil }
            return app
        }
        let fm = FileManager.default
        let folders = ["/System/Applications","/System/Applications/Utilities","/Applications","/Applications/Utilities",
                       fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        var matches:[URL] = []
        if name.lowercased() == "finder" { matches = [URL(fileURLWithPath:"/System/Library/CoreServices/Finder.app")] }
        for path in folders {
            guard let items = try? fm.contentsOfDirectory(atPath:path) else { continue }
            for item in items where item.caseInsensitiveCompare(name + ".app") == .orderedSame {
                let url = URL(fileURLWithPath:path).appendingPathComponent(item)
                if (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false {
                    matches.append(url)
                }
            }
        }
        guard matches.count == 1, let url = matches.first, let bundle = Bundle(url:url),
              bundle.bundleIdentifier != Bundle.main.bundleIdentifier, bundle.executableURL != nil else { return nil }
        return url
    }
}
