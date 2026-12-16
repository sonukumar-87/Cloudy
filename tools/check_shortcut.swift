import AppKit
import Carbon.HIToolbox
import CryptoKit

// Probe an opener combination and the app's default Stop.
// No keystrokes or preference writes. Never try to acquire a system binding.
let args = CommandLine.arguments
guard args.count == 4, ["g", "9", "space", "alt"].contains(args[1]), ["held", "free", "reserved"].contains(args[2]), ["held", "free"].contains(args[3]) else {
    print("Usage: swift tools/check_shortcut.swift g|9|space|alt held|free|reserved held|free")
    exit(2)
}
_ = NSApplication.shared
var ref: Unmanaged<CFArray>?
guard CopySymbolicHotKeys(&ref) == noErr, let all = ref?.takeRetainedValue() as? [[String: Any]] else {
    print("Cannot inspect symbolic shortcuts")
    exit(2)
}
let enabled = all.filter { $0["kHISymbolicHotKeyEnabled"] as? Bool == true }.compactMap { item -> String? in
    guard let key = item["kHISymbolicHotKeyCode"] as? NSNumber,
          let mods = item["kHISymbolicHotKeyModifiers"] as? NSNumber else { return nil }
    return "\(key.uint32Value)/\(mods.uint32Value & UInt32(cmdKey|shiftKey|controlKey|optionKey))"
}.sorted()
guard !enabled.isEmpty else { print("Could not read active shortcuts"); exit(2) }
print("System shortcut digest", SHA256.hash(data: Data(enabled.joined(separator: ",").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
func check(_ code: Int, _ flags: Int, _ name: String, _ expected: String) -> Bool {
    guard !enabled.contains("\(code)/\(flags)") else { print(name, "reserved by system"); return expected == "reserved" }
    var hotKey: EventHotKeyRef?
    let status = RegisterEventHotKey(UInt32(code), UInt32(flags), EventHotKeyID(signature: 0x4348454b, id: 1),
                                     GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &hotKey)
    if status == noErr, let hotKey {
        guard UnregisterEventHotKey(hotKey) == noErr else { print(name, "probe cleanup failed"); return false }
        print(name, "free")
        return expected == "free"
    }
    guard status == eventHotKeyExistsErr else { print(name, "unexpected status", status); return false }
    print(name, "held")
    return expected == "held"
}
let opener = switch args[1] {
case "g": (kVK_ANSI_G, controlKey | optionKey | shiftKey)
case "space": (kVK_Space, controlKey)
case "alt": (kVK_Space, controlKey | shiftKey)
default: (kVK_ANSI_9, controlKey | shiftKey)
}
let first = check(opener.0, opener.1, "Open", args[2])
let second = check(kVK_ANSI_Period, cmdKey | shiftKey, "Stop", args[3])
exit(first && second ? 0 : 1)
