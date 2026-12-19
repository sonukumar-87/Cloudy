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
        var vendorFolders:[URL]=[]
        if name.lowercased() == "finder" { matches = [URL(fileURLWithPath:"/System/Library/CoreServices/Finder.app")] }
        for path in folders {
            guard let items = try? fm.contentsOfDirectory(atPath:path) else { continue }
            let folder=URL(fileURLWithPath:path,isDirectory:true)
            for item in items {
                guard item.caseInsensitiveCompare(name + ".app") == .orderedSame else {
                    if !item.hasPrefix("."),!item.lowercased().hasSuffix(".app"),item != "Utilities" {
                        vendorFolders.append(folder.appendingPathComponent(item,isDirectory:true))
                    }
                    continue
                }
                let url=folder.appendingPathComponent(item,isDirectory:true)
                if (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == false {
                    matches.append(url)
                } else if url.path=="/Applications/Safari.app" {
                    // macOS distributes Safari through a system cryptex. Keep
                    // arbitrary aliases out of exact application resolution.
                    let system=URL(fileURLWithPath:"/System/Cryptexes/App/System/Applications/Safari.app")
                    let target=url.resolvingSymlinksInPath()
                    if target.path==system.resolvingSymlinksInPath().path,
                       Bundle(url:target)?.bundleIdentifier=="com.apple.Safari" {
                        matches.append(target)
                    }
                }
            }
        }
        if matches.isEmpty {matches=nestedApplications(named:name,in:vendorFolders)}
        guard matches.count == 1, let url = matches.first, let bundle = Bundle(url:url),
              bundle.bundleIdentifier != Bundle.main.bundleIdentifier, bundle.executableURL != nil else { return nil }
        return url
    }

    /// Some suites install their apps inside a vendor or version folder.
    /// Look only one level deeper on a miss. Don't descend into a package,
    /// traverse links or silently choose between two installed versions.
    static func nestedApplications(named name:String,in folders:[URL])->[URL] {
        let target=name+".app"
        var results=[URL]()
        let fm=FileManager.default
        for folder in folders {
            guard let info=try? folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey,.isPackageKey]),
                  info.isDirectory==true,info.isSymbolicLink==false,info.isPackage==false,
                  let children=try? fm.contentsOfDirectory(atPath:folder.path) else {continue}
            for child in children where child.caseInsensitiveCompare(target) == .orderedSame {
                let candidate=folder.appendingPathComponent(child,isDirectory:true)
                guard let values=try? candidate.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]),
                      values.isDirectory==true,values.isSymbolicLink==false else {continue}
                results.append(candidate)
                if results.count>1 {return results}
            }
        }
        return results
    }
}
