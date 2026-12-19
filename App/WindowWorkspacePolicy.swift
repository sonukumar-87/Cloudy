import ApplicationServices
import AssistantCore
import Foundation

/// Pure decisions shared by the picker, AX traversal and final dispatch.
enum WindowWorkspacePolicy {
    typealias Failure = WindowWorkspace.Failure

    // Swift's debug strings can contain escapes (such as backslash-apostrophe)
    // that are illegal in JSON. The local planner decodes exactly one string.
    static func quoted(_ text:String)->String {
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.withoutEscapingSlashes]
        guard let data=try? encoder.encode(text) else {return "\"\""}
        return String(decoding:data,as:UTF8.self)
    }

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
        // During a handoff between other apps, the workspace can briefly
        // report no owner. Retry the read, never dispatch in that interval.
        if !active && frontPID == nil && frontBundle == nil { throw Failure.stale }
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
        return privateText(raw, compact: key(raw))
    }

    private static func privateText(_ raw: String, compact: String) -> Bool {
        return credentials.contains(where: compact.contains) ||
            !Set(raw.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
                .isDisjoint(with: ["pin","otp","totp","mfa","cvc","ssn","token","secret","authorization"]) ||
            raw.contains("•••") || raw.contains("****") ||
            (raw.contains("-") || compact.contains("bearer")) && LogRedactor.clean(raw) != raw
    }

    static func privateField(_ text: String, spreadsheetCell:Bool = false) -> Bool {
        if privateText(text) { return true }
        // key() strips punctuation. In a sheet that made even the literal
        // price 24.00 indistinguishable from a four-digit verification code.
        if spreadsheetCell {
            let amount = text.first.map({ "$€£¥₹".contains($0) }) == true ? text.dropFirst() : text[...]
            let parts=amount.split(separator:".",omittingEmptySubsequences:false)
            if parts.count==2,(1...6).contains(parts[0].count),parts[1].count==2,
               parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) {return false}
        }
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
        // Most controls have a title and four empty metadata fields. Fold
        // each nonempty field once for both checks, within this read only.
        if text.isEmpty { return false }
        guard text.utf8.count <= 4096 else { return true }
        let compact = key(text)
        return privateText(text, compact: compact) || restricted.contains(where: compact.contains)
    }

    static func checkValue(_ text: String,spreadsheetCell:Bool=false) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 2048,
              !text.contains(where: \.isNewline), text.rangeOfCharacter(from: .controlCharacters) == nil,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
              !privateField(text,spreadsheetCell:spreadsheetCell), LogRedactor.clean(text) == text else { throw Failure.blocked }
    }

    /// AXValue writes the document directly. A newline here does not
    /// synthesize Return. Only a fresh, empty multiline editor can take
    /// paragraphs. Inspect the whole value as well as its individual lines.
    static func checkDraft(_ text:String) throws {
        guard text.utf8.count<=2048,LogRedactor.clean(text)==text else {throw Failure.blocked}
        try checkValue(text.replacingOccurrences(of:"\n",with:" "))
        for line in text.split(separator:"\n") where !line.allSatisfy(\.isWhitespace) {
            try checkValue(String(line))
        }
    }

    // Chess can report a minimized document as a nonmodal AXDialog with
    // exactly the same geometry as the next game. Do not count it twice.
    static func inDock(role:String,subrole:String,modal:Bool?,minimized:Bool?)->Bool {
        role==kAXWindowRole && (subrole==kAXStandardWindowSubrole || subrole==kAXDialogSubrole)
            && modal==false && minimized==true
    }

    static func nonmodalSibling(role:String,subrole:String,modal:Bool?,frame:CGRect,selected:CGRect)->Bool {
        role == kAXWindowRole && subrole == kAXDialogSubrole && modal == false &&
        valid(frame) && valid(selected) && !matches(frame,selected)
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
        var square: String? {
            guard role == kAXButtonRole, subrole.isEmpty, title.count <= 48,
                  let last = title.split(separator: ",", omittingEmptySubsequences: false).last else { return nil }
            let name = last.trimmingCharacters(in: .whitespaces).lowercased()
            guard name.utf8.count == 2, let file = name.utf8.first, (97...104).contains(file),
                  let rank = name.utf8.last, (49...56).contains(rank) else { return nil }
            return name
        }
        var editable: Bool {
            (role == kAXTextFieldRole || role == kAXTextAreaRole) &&
                (subrole.isEmpty || subrole == kAXSearchFieldSubrole)
        }
        private var spreadsheetCell:Bool {
            guard role==kAXTextFieldRole,subrole.isEmpty else {return false}
            let bytes=label.utf8, letters=bytes.prefix { (65...90).contains($0) }
            let digits=bytes.dropFirst(letters.count)
            return (1...3).contains(letters.count) && (1...7).contains(digits.count) &&
                digits.first != 48 && digits.allSatisfy { (48...57).contains($0) }
        }
        var restricted: Bool { restrictedAncestor || metadata.contains(where: restrictedControl) }
        var state: String {
            if restricted { return "blocked" }
            if !enabled { return "disabled" }
            // AXValue replaces the entire field. Never offer a replacement
            // when the observation only shows a clipped or flattened excerpt.
            if editable, writable, let value, value.count <= 180,
               !value.contains(where: \.isNewline), !privateField(value,spreadsheetCell:spreadsheetCell) { return "set" }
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
            if restricted || value.map({privateField($0,spreadsheetCell:spreadsheetCell)}) == true { throw Failure.blocked }
            let required: String
            switch operation {
            case .press: required = "press"
            case .set(let string):
                if role==kAXTextAreaRole,subrole.isEmpty,value=="",string.contains("\n") {
                    try checkDraft(string)
                } else {
                    try checkValue(string,spreadsheetCell:spreadsheetCell)
                }
                required = "set"
            case .scroll(let down): required = down ? "scrollDown" : "scrollUp"
            }
            guard state.split(separator: ",").contains(Substring(required)) else { throw Failure.unsupported }
        }

        private static func displayed(_ raw: String) -> String {
            let flat = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .replacingOccurrences(of: "[#", with: "［#")
            return String(flat.prefix(180))
        }

        // Match the planner's press vocabulary and Target.name, including
        // labels which become indistinguishable in the rendered row.
        var pressName: String? {
            guard enabled, value == nil, actions.contains(kAXPressAction), state == "press" else { return nil }
            let name = Self.displayed(label).lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”‘’…"))
            return name.isEmpty ? nil : name
        }

        func row(_ index: Int) -> String {
            func quote(_ raw: String) -> String { WindowWorkspacePolicy.quoted(Self.displayed(raw)) }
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
        var parent: Identity? = nil
    }

    // Some boards recreate the 64 virtual buttons every time AXChildren is
    // read. Only a complete, unambiguous board under one retained parent
    // can use square names. Ordinary controls always require object identity.
    private static func board(_ entries: [Entry]) -> [String: Entry]? {
        guard entries.count >= 64 else { return nil }
        var result = [String: Entry]()
        var parent: Identity?
        var handles = Set<Identity>()
        for entry in entries {
            guard let square = entry.control.square else { continue }
            guard let owner = entry.parent, parent == nil || parent == owner,
                  result[square] == nil, handles.insert(entry.identity).inserted,
                  Policy.valid(entry.control.bounds), entry.control.state == "press" else { return nil }
            parent = owner
            result[square] = entry
        }
        return result.count == 64 ? result : nil
    }

    static func consistent(_ before: [Entry], _ after: [Entry]) -> Bool {
        if before == after { return true }
        guard let old = board(before), let new = board(after),
              before.filter({ $0.control.square == nil }) == after.filter({ $0.control.square == nil })
        else { return false }
        return old.allSatisfy { key, entry in
            new[key]?.parent == entry.parent && new[key]?.control == entry.control
        }
    }

    private(set) var squares: [Int: String] = [:]
    private var rows: [Int: Entry] = [:]
    private(set) var readback = WindowReadback()
    private var ambiguousPressNames = Set<String>()
    // AX position and size are already global Quartz points. Derive these
    // from the retained rows, after numbering, retirement and text clipping.
    var centers: [Int: CGPoint] {
        rows.compactMapValues { entry in
            let frame = entry.control.bounds
            guard Policy.valid(frame) else { return nil }
            return CGPoint(x: frame.midX, y: frame.midY)
        }
    }
    private var next = 1
    private var remaining = 0

    mutating func publish(_ entries: [Entry]) throws -> String {
        var result = "", refs: [Int: Entry] = [:]
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.value.identity, $0.key) })
        var seen = Set<Identity>()
        var available = next
        let board = Self.board(entries)
        let ordered = board.map { map in
            map.keys.sorted().compactMap { map[$0] } + entries.filter { $0.control.square == nil }
        } ?? entries
        var offered = [Int: String]()
        for entry in ordered {
            guard seen.insert(entry.identity).inserted else { throw Failure.stale }
            let index: Int
            if let old = previous[entry.identity], rows[old] == entry {
                index = old
            } else if board != nil, let old = squares.first(where: { $0.value == entry.control.title })?.key,
                      rows[old]?.parent == entry.parent, rows[old]?.control == entry.control {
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
            if board != nil, entry.control.square != nil { offered[index] = entry.control.title }
            if !result.isEmpty { result.append("\n") }
            result.append(line)
        }
        // Count the complete scan, including entries beyond the byte limit.
        // Retain only collisions, never extra AX handles or actionable indices.
        var names = Set<String>(), duplicates = Set<String>()
        for entry in entries {
            if board != nil, entry.control.square != nil { continue }
            if let name = entry.control.pressName, !names.insert(name).inserted {
                duplicates.insert(name)
            }
        }
        ambiguousPressNames = duplicates
        // Clear retired controls even for a read-only canvas.
        next = available
        // Track identity separately from action authorization. A label or
        // value change retires an action index but can still verify its effect.
        var nextReadback=WindowReadback(complete: refs.count==entries.count)
        var groups=[Identity:Int]()
        for (index,entry) in refs where !entry.control.restricted && board==nil {
            let c=entry.control
            let old=previous[entry.identity].flatMap { key in
                rows[key]?.parent==entry.parent && rows[key]?.control.role==c.role ? readback.controls[key] : nil
            }
            let group=entry.parent.map { parent in
                if let known=groups[parent] {return known}
                groups[parent]=index
                return index
            }
            nextReadback.controls[index] = .init(id:old?.id ?? index,role:c.role,label:c.label,
                                                  enabled:c.enabled,value:c.value,group:group,bounds:c.bounds,
                                                  buttonHash:c.role==kAXButtonRole ? entry.identity.hashValue:nil)
        }
        readback=nextReadback
        rows = refs
        squares = offered.count == 64 ? offered : [:]
        remaining = 8
        return result
    }

    // Numeric state is read only for visible, permitted controls, after
    // both privacy scans. It never changes what an action index authorizes.
    func withLevels(_ read:(Identity) throws -> Double?) rethrows -> WindowReadback {
        var result=readback
        for (index,item) in readback.controls {
            guard [kAXCheckBoxRole,kAXRadioButtonRole,kAXScrollBarRole].contains(item.role),
                  let entry=rows[index],let level=try read(entry.identity),level.isFinite else {continue}
            result.controls[index]?.number=level
        }
        return result
    }

    private func plannedPressName(_ index: Int, _ operation: Policy.Operation, _ entry: Entry) -> String? {
        // AgentBridge scopes a receipt to each explicit MCP act. Those clients
        // address rows by ID. Complete boards have their own identity check.
        guard case .press = operation, squares[index] == nil, WindowActionReceipt.current == nil else { return nil }
        return entry.control.pressName
    }

    func lookup(_ index: Int, _ operation: Policy.Operation) throws -> Entry {
        guard let entry = rows[index] else { throw Failure.stale }
        guard remaining > 0 else { throw Failure.limit }
        try entry.control.authorize(operation)
        if let name = plannedPressName(index, operation, entry), ambiguousPressNames.contains(name) {
            throw Failure.stale
        }
        return entry
    }

    func verify(_ index: Int, _ operation: Policy.Operation, fresh: [Entry]) throws -> Entry {
        let expected = try lookup(index, operation)
        if squares[index] != nil {
            guard let board = Self.board(fresh), let square = expected.control.square,
                  let target = board[square] else { throw Failure.stale }
            // A move planned against a previous position is no longer valid,
            // even if its own destination still happens to be empty.
            for number in squares.keys {
                guard let prior = rows[number], let name = prior.control.square,
                      let current = board[name], current.parent == prior.parent,
                      current.control == prior.control else { throw Failure.stale }
            }
            try target.control.authorize(operation)
            return target
        }
        let matches = fresh.filter { $0.identity == expected.identity }
        guard matches.count == 1, let current = matches.first else { throw Failure.stale }
        if current.control.restricted { throw Failure.blocked }
        guard current == expected else { throw Failure.stale }
        try current.control.authorize(operation)
        if let name = plannedPressName(index, operation, current),
           fresh.contains(where: { $0.identity != current.identity && $0.control.pressName == name }) {
            throw Failure.stale
        }
        return current
    }

    mutating func completed(_ index: Int, _ operation: Policy.Operation) {
        remaining -= 1
        if case .set(let value) = operation { rows[index]?.control.value = value }
    }
}
