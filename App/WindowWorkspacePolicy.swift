import ApplicationServices
import AssistantCore
import Foundation

/// Pure decisions shared by the picker, AX traversal and final dispatch.
enum WindowWorkspacePolicy {
    typealias Failure = WindowWorkspace.Failure

    struct Window: Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect

        func verify(among windows: [Window]) throws {
            guard id != kCGNullWindowID, pid > 0, valid(bounds),
                  windows.filter({ $0.id == id }) == [self],
                  windows.filter({ $0.pid == pid && matches($0.bounds, bounds) }).count == 1
            else { throw Failure.stale }
        }

        func pair(_ frames: [CGRect]) throws -> Int {
            let candidates = frames.indices.filter { matches(frames[$0], bounds) }
            guard frames.allSatisfy(valid), candidates.count == 1, let index = candidates.first else {
                throw Failure.stale
            }
            return index
        }

        func verifySource(id: CGWindowID, pid: pid_t, bundle: String, expectedBundle: String?,
                          layer: Int, onScreen: Bool, frame: CGRect) throws {
            guard self.id == id, self.pid == pid, !bundle.isEmpty, expectedBundle == bundle,
                  layer == 0, onScreen, matches(frame, bounds) else { throw Failure.stale }
        }
    }

    static func valid(_ box: CGRect) -> Bool {
        !box.isNull && !box.isInfinite && box.size.width > 0 && box.size.height > 0 &&
        [box.minX,box.minY,box.maxX,box.maxY].allSatisfy(\.isFinite)
    }

    // Both APIs report global top-left coordinates in points. Allow rounding
    // at each edge, never select the nearest window or use stacking order.
    static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        valid(a) && valid(b) && abs(a.minX-b.minX) <= 1 && abs(a.minY-b.minY) <= 1 &&
            abs(a.maxX-b.maxX) <= 1 && abs(a.maxY-b.maxY) <= 1
    }

    static func allowed(bundle: String, name: String) -> Bool {
        let id = bundle.lowercased()
        guard !id.isEmpty, bundle.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              InstantCommand.allowed(bundle),
              !["com.apple.terminal","com.googlecode.iterm2","com.apple.scripteditor2",
                "local.desktopassistant.app","com.apple.loginwindow","com.apple.securityagent",
                "com.apple.passwords","com.apple.keychainaccess","com.apple.systempreferences",
                "com.agilebits.onepassword7","com.1password.1password"].contains(id),
              !["1password","onepassword","bitwarden","keychain","keepass","dashlane","lastpass",
                "protonpass","authenticator","passwords"].contains(where: id.contains) else { return false }
        return !["terminal","iterm","iterm2","scripteditor","passwords","keychainaccess",
                 "securityagent","1password","bitwarden","keepass","dashlane","lastpass"].contains(key(name))
    }

    static func background(pid: pid_t, bundle: String, active: Bool, frontPID: pid_t?, frontBundle: String?) throws {
        guard !active, let frontPID, frontPID > 0, pid != frontPID,
              frontBundle?.lowercased() != bundle.lowercased() else { throw Failure.foreground }
    }

    private static func key(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                    locale: Locale(identifier: "en_US_POSIX")).filter { $0.isLetter || $0.isNumber }
    }

    private static let credentials = [
        "password","passcode","passphrase","passkey","credential","securetext","secureinput",
        "apikey","privatekey","secretkey","securitykey","accesskey","accesstoken","authtoken",
        "bearertoken","clientsecret","recoverycode","recoveryphrase","seedphrase","securitycode",
        "verificationcode","confirmationcode","onetimecode","onetimepin","enterpin","pinentry",
        "pinfield","pincode","otpfield","otpinput","secretfield","tokenfield","twofactor","multifactor",
        "authentication","authenticate","2fa","signin","login","signup","unlock","keychain","touchid",
        "creditcard","cardnumber","cvv","bankaccount","routingnumber","socialsecurity","securityquestion",
        "contrasena","motdepasse","passwort","senha","密码","密碼","パスワード","비밀번호"
    ]

    static func privateText(_ raw: String) -> Bool {
        if raw.isEmpty { return false }
        guard raw.utf8.count <= 4096 else { return true }
        let compact = key(raw)
        return credentials.contains(where: compact.contains) ||
            !Set(raw.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
                .isDisjoint(with: ["pin","otp","totp","mfa","cvc","ssn","token","secret","authorization"]) ||
            raw.contains("•••") || raw.contains("****") ||
            (raw.contains("-") || compact.contains("bearer")) && LogRedactor.clean(raw) != raw
    }

    static func privateField(_ text: String) -> Bool {
        if privateText(text) { return true }
        let digits = text.filter(\.isNumber)
        return digits.count >= 12 || (4...8).contains(digits.count) && digits.count == key(text).count
    }

    private static let restricted = AgentPolicy.sensitive.union([
        "trash","erase","remove","clear","discard","destroy","wipe","reset","revert","overwrite",
        "quit","close","shutdown","restart","logout","signout","publish","share","invite","post",
        "forward","reply","transfer","checkout","subscribe","authorize","approve","confirm","allow",
        "grant","install","download","upload","export","save","print","execute","script","shell",
        "terminal","record","enable","disable","runcommand","runcode","accept","agree"
    ])

    static func restrictedControl(_ text: String) -> Bool {
        // Check identifiers as well as visible titles, including camelCase and
        // split or decorated button names. Never truncate before this check.
        let compact = key(text)
        return privateText(text) || restricted.contains(where: compact.contains)
    }

    static func checkValue(_ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 2048,
              !text.contains(where: \.isNewline), text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
              !privateField(text), LogRedactor.clean(text) == text else { throw Failure.blocked }
    }

    static func checkNode(role: String, subrole: String, protected: Bool, modal: Bool,
                          labels: [String]) throws {
        if protected || role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole ||
            labels.contains(where: privateText) { throw Failure.blocked }
        if modal || [kAXSheetRole,kAXDialogSubrole,kAXSystemDialogSubrole].contains(role) ||
            [kAXDialogSubrole,kAXSystemDialogSubrole].contains(subrole) {
            throw Failure.stale
        }
    }

    enum Operation: Equatable, Sendable {
        case press, set(String), scroll(down: Bool)
    }

    struct Control: Equatable, Sendable {
        let role: String
        var subrole = ""
        var title = ""
        var detail = ""
        var placeholder = ""
        var identifier = ""
        var help = ""
        var bounds: CGRect
        var enabled = true
        var writable = false
        var vertical = false
        var actions: Set<String> = []
        var value: String?
        var restrictedAncestor = false

        var metadata: [String] { [title, detail, placeholder, identifier, help] }
        var label: String { [title,detail,placeholder].first { !$0.isEmpty } ?? "" }
        var editable: Bool {
            (role == kAXTextFieldRole || role == kAXTextAreaRole) &&
                (subrole.isEmpty || subrole == kAXSearchFieldSubrole)
        }
        var restricted: Bool { restrictedAncestor || metadata.contains(where: restrictedControl) }
        var state: String {
            if restricted { return "blocked" }
            if !enabled { return "disabled" }
            // AXValue replaces the entire field. Never offer a replacement
            // when the observation only shows a clipped or flattened excerpt.
            if editable, writable, let value, value.count <= 180,
               !value.contains(where: \.isNewline), !privateField(value) { return "set" }
            if role == kAXScrollBarRole && vertical {
                var names: [String] = []
                if actions.contains(kAXDecrementAction) { names.append("scrollUp") }
                if actions.contains(kAXIncrementAction) { names.append("scrollDown") }
                if !names.isEmpty { return names.joined(separator: ",") }
            }
            if [kAXButtonRole,kAXCheckBoxRole,kAXRadioButtonRole].contains(role),
               subrole.isEmpty, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               actions.contains(kAXPressAction) { return "press" }
            return "read"
        }

        func authorize(_ operation: Operation) throws {
            try checkNode(role: role, subrole: subrole, protected: false, modal: false, labels: metadata)
            if restricted || value.map(privateField) == true { throw Failure.blocked }
            let required: String
            switch operation {
            case .press: required = "press"
            case .set(let string):
                try checkValue(string)
                required = "set"
            case .scroll(let down): required = down ? "scrollDown" : "scrollUp"
            }
            guard state.split(separator: ",").contains(Substring(required)) else { throw Failure.unsupported }
        }

        func row(_ index: Int) -> String {
            func quote(_ raw: String) -> String {
                let flat = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    .replacingOccurrences(of: "[#", with: "［#")
                return String(reflecting: String(flat.prefix(180)))
            }
            let content = value.map { " value=" + quote($0) } ?? ""
            return "[#\(index)] \(role) \(quote(label))\(content) (\(state))"
        }
    }
}

/// Retain the actual element identities. A new scan can reorder or insert
/// siblings without ever redirecting an old number to a different control.
struct WindowWorkspaceRows<Identity: Hashable> {
    typealias Policy = WindowWorkspacePolicy
    typealias Failure = WindowWorkspace.Failure

    struct Entry: Equatable {
        let identity: Identity
        var control: Policy.Control
    }

    private var rows: [Int: Entry] = [:]
    private var next = 1
    private var remaining = 0

    mutating func publish(_ entries: [Entry]) throws -> String {
        var result = "", refs: [Int: Entry] = [:]
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.value.identity, $0.key) })
        var seen = Set<Identity>()
        var available = next
        for entry in entries {
            guard seen.insert(entry.identity).inserted else { throw Failure.stale }
            let index: Int
            if let old = previous[entry.identity], rows[old] == entry {
                index = old
            } else {
                // Retire old numbers rather than letting an expired reference
                // target a replacement object. Menu commands own 4001...4096.
                guard available <= 4000 else { throw Failure.limit }
                index = available
            }
            let line = entry.control.row(index)
            guard result.utf8.count + line.utf8.count + 1 <= 16_384 else { break }
            if index == available { available += 1 }
            refs[index] = entry
            if !result.isEmpty { result.append("\n") }
            result.append(line)
        }
        // Clear retired controls even for a read-only canvas.
        next = available
        rows = refs
        remaining = 8
        return result
    }

    func lookup(_ index: Int, _ operation: Policy.Operation) throws -> Entry {
        guard let entry = rows[index] else { throw Failure.stale }
        guard remaining > 0 else { throw Failure.limit }
        try entry.control.authorize(operation)
        return entry
    }

    func verify(_ index: Int, _ operation: Policy.Operation, fresh: [Entry]) throws -> Entry {
        let expected = try lookup(index, operation)
        let matches = fresh.filter { $0.identity == expected.identity }
        guard matches.count == 1, let current = matches.first else { throw Failure.stale }
        if current.control.restricted { throw Failure.blocked }
        guard current == expected else { throw Failure.stale }
        try current.control.authorize(operation)
        return current
    }

    mutating func completed(_ index: Int, _ operation: Policy.Operation) {
        remaining -= 1
        if case .set(let value) = operation { rows[index]?.control.value = value }
    }
}
