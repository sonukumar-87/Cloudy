import Foundation
import CoreGraphics

/// Tokens are space-delimited. Literal tails (including the spaces after the
/// separator) bypass tokenization, quoting, normalization and case folding.
struct CommandArguments {
    let line: Int
    let size: CGSize
    var rest: Substring

    func error(_ message: String) -> CommandError { CommandError(line, message) }

    var peek: Substring {
        rest.drop(while: { $0 == " " }).prefix(while: { $0 != " " })
    }

    mutating func take(_ expected: String) throws -> String {
        let word = peek
        guard !word.isEmpty else { throw error("Expected \(expected).") }
        rest = rest[word.endIndex...].dropFirst()
        return String(word)
    }

    mutating func consume(_ word: String) -> Bool {
        let next = peek
        guard next == word else { return false }
        rest = rest[next.endIndex...].dropFirst()
        return true
    }

    mutating func literal(_ expected: String, spaces: Bool = false) throws -> String {
        guard !rest.isEmpty, spaces || rest.contains(where: { !$0.isWhitespace }) else {
            throw error("Expected \(expected).")
        }
        defer { rest = "" }
        return String(rest)
    }

    func end() throws {
        guard peek.isEmpty else { throw error("Unexpected extra argument.") }
    }

    func identifier(_ value: String) throws -> String {
        guard let first = value.first, first.isLetter || first.isNumber, value.utf8.count <= 128,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else {
            throw error("Expected a name of 1–128 letters, digits, dots, hyphens or underscores.")
        }
        return value
    }

    func number<S: StringProtocol>(_ value: S, _ field: String, _ range: ClosedRange<Double>) throws -> Double {
        let digits = value.utf8.dropFirst(value.first == "-" || value.first == "+" ? 1 : 0)
        guard digits.count <= 32, digits.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
              let n = Double(value), n.isFinite, range.contains(n) else {
            throw error("Expected \(field) in \(range.lowerBound)…\(range.upperBound).")
        }
        return n
    }

    func integer<S: StringProtocol>(_ value: S, _ field: String, _ range: ClosedRange<Int>) throws -> Int {
        guard let n = Int(value), range.contains(n) else {
            throw error("Expected whole \(field) in \(range.lowerBound)…\(range.upperBound).")
        }
        return n
    }

    func components(_ token: String, count: Int) throws -> [Substring] {
        let fields = token.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == count, !fields.contains(where: \.isEmpty) else {
            throw error("Expected \(count) comma-separated numbers.")
        }
        return fields
    }

    func point(_ x: Substring, _ y: Substring, from origin: CGPoint? = nil) throws -> CGPoint {
        func axis(_ field: Substring, _ name: String, _ base: CGFloat?, _ limit: CGFloat) throws -> CGFloat {
            var value = try number(field, name, -limit...limit)
            if field.first == "+" || field.first == "-" {
                guard let base, (0..<limit).contains(base) else {
                    throw error("Expected an absolute \(name) coordinate.")
                }
                value += base
            }
            guard value >= 0, value < limit else {
                throw error("Expected \(name) at least 0 and below \(limit) pixels.")
            }
            return value
        }
        return try CGPoint(x: axis(x, "x", origin?.x, size.width), y: axis(y, "y", origin?.y, size.height))
    }

    mutating func takePoint(from origin: CGPoint? = nil) throws -> CGPoint {
        let pair = try components(take("a point"), count: 2)
        return try point(pair[0], pair[1], from: origin)
    }
}

struct CommandBatch {
    private let size: CGSize
    private var pointer: CGPoint
    private var held: Set<String> = []
    private var drawing = CommandDrawing()

    init(size: CGSize, pointer: CGPoint) throws {
        guard size.width > 0, size.height > 0, size.width <= Double(Int32.max), size.height <= Double(Int32.max),
              pointer.x.isFinite, pointer.y.isFinite else {
            throw CommandError(1, "Expected finite pointer coordinates and positive picture dimensions.")
        }
        self.size = size
        self.pointer = pointer
    }

    private static let joined: Set<DesktopCommand.Kind> = [
        .move, .drag, .click, .scroll, .press, .hold, .angle, .sleep, .wait, .confirm, .box, .fill, .rect,
        .line, .platter, .circle, .arc, .polyline, .label, .activate, .dismiss
    ]
    private static let buttons: Set<String> = ["left", "right", "middle"]
    private static let keys = Set([
        "command", "cmd", "right_cmd", "right_command", "shift", "right_shift", "option", "right_option",
        "ctrl", "control", "right_ctrl", "right_control", "enter", "return", "escape", "tab", "backspace",
        "delete", "forward_delete", "space", "home", "end", "keypad_enter",
        "pageup", "pagedown", "left", "right", "up", "down", "equal", "minus",
        "left_bracket", "right_bracket", "apostrophe", "semicolon", "backslash", "comma", "slash", "period", "grave"
    ]).union((1...20).map { "f\($0)" })
    private static let aliases = [
        "cmd": "command", "right_cmd": "right_command", "ctrl": "control", "right_ctrl": "right_control",
        "enter": "return", "backspace": "delete", "=": "equal", "-": "minus", "[": "left_bracket",
        "]": "right_bracket", "'": "apostrophe", ";": "semicolon", "\\": "backslash", ",": "comma",
        "/": "slash", ".": "period", "\u{60}": "grave"
    ]
    private static let hotkeys: Set<String> = [
        "focus_menu_bar", "focus_dock", "focus_next_window", "focus_toolbar", "focus_floating_window",
        "toggle_full_keyboard_access", "focus_next_control", "toggle_zoom", "zoom_in", "zoom_out",
        "invert_screen", "toggle_zoom_smoothing", "increase_contrast", "decrease_contrast",
        "focus_application_window", "screenshot", "screenshot_to_clipboard", "screenshot_region",
        "screenshot_region_to_clipboard", "mission_control", "application_windows", "show_desktop",
        "character_viewer", "toggle_dock_autohide", "focus_status_items", "toggle_voice_over",
        "previous_input_source", "next_input_source", "spotlight", "spotlight_window", "look_up_word",
        "space_left", "space_right", "help"
    ]

    mutating func parse(_ source: String, line: Int, patch: ArraySlice<String>) throws -> DesktopCommand {
        let head = source.unicodeScalars.prefix(while: { $0 != " " })
        var verb = String(head)
        var args = CommandArguments(line: line, size: size, rest: Substring(source.unicodeScalars[head.endIndex...].dropFirst()))
        // Search changes the ranking for one fresh observation only.
        if verb == "menus" {
            let query = try args.literal("menu search terms")
            guard held.isEmpty,query.utf8.count<=100,query.contains(where:{$0.isLetter || $0.isNumber}),
                  query.allSatisfy({$0.isLetter || $0.isNumber || " /-'".contains($0)}) else {
                throw args.error("Use brief menu search terms with all input released.")
            }
            var c = DesktopCommand(.inspect,line:line)
            c.options["menuSearch"] = query
            return c
        }
        // Menu numbers refer only to choices shown on this observation.
        // A model cannot supply menu titles, a raw path or a key recipe.
        if verb == "menu" {
            guard held.isEmpty else { throw args.error("Release input before choosing a menu item.") }
            let token = try args.take("menu number")
            guard token.first == "#", let id = Int(token.dropFirst()), (1...16).contains(id),
                  token == "#\(id)" else {throw args.error("Expected a current menu number.")}
            try args.end()
            var c = DesktopCommand(.hotkey,line:line)
            c.name = "menu"
            c.options["menu"] = String(id)
            return c
        }
        if verb == "window" {
            let placement=try args.take("window placement")
            guard held.isEmpty,["left","right","top","bottom","top-left","top-right","bottom-left","bottom-right",
                                "fill","center","shrink","other-display","main-display",
                                "left-display","right-display","above-display","below-display"]
                .contains(placement) else {throw args.error("Use a single valid window placement.")}
            try args.end()
            var c=DesktopCommand(.hotkey,line:line)
            c.name="window"
            c.options["window"]=placement
            return c
        }
        if verb == "openApp" {
            let raw = try args.literal("installed application name")
            let name = raw.trimmingCharacters(in:CharacterSet(charactersIn:"\""))
            guard held.isEmpty, (1...70).contains(name.count),name.allSatisfy({$0.isLetter || $0.isNumber || " +-".contains($0)}) else {throw args.error("Expected a single installed app name.")}
            var c = DesktopCommand(.hotkey,line:line)
            c.options["openApp"] = name
            c.name = "openApp"
            return c
        }
        if ["focus","type"].contains(verb) || (verb == "press" && args.peek.hasPrefix("#") && args.peek.count > 1) {
            guard held.isEmpty else { throw args.error("Release input before addressing an element.") }
            let key = try args.take("element number")
            guard key.first == "#", key.dropFirst().allSatisfy({$0.isASCII && $0.isNumber}),
                  let index = Int(key.dropFirst()), (1...400).contains(index) else { throw args.error("Invalid element number.") }
            var c = DesktopCommand(verb == "type" ? .text : .press,line:line)
            c.options["element"] = String(index)
            c.options["operation"] = verb
            if verb == "type" {
                let data = Data(try args.literal("quoted text").utf8)
                guard let text = try? JSONDecoder().decode(String.self, from: data), TypingLiteral.isValid(text)
                else { throw args.error("Expected quoted, single-line text.") }
                c.text = text
            }
            try args.end()
            return c
        }
        if verb == "clear" { verb = "clearAnnotations" }
        if CommandDrawing.tools.contains(verb) {
            args.rest = source[...]
            verb = "ink"
        } else if let split = verb.firstIndex(where: { $0.isNumber || "+-.".contains($0) }),
                  let kind = DesktopCommand.Kind(rawValue: String(verb[..<split])), Self.joined.contains(kind),
                  verb[split].isNumber || (kind != .press && kind != .hold) {
            verb = kind.rawValue
            args.rest = source.dropFirst(verb.count)
        }
        guard let kind = DesktopCommand.Kind(rawValue: verb) else {
            throw args.error("Unknown command. Use amended command syntax.")
        }
        var command = DesktopCommand(kind, line: line)
        if kind == .confirm && args.consume("cancel") {
            try args.end()
            return DesktopCommand(.cancelConfirmation, line: line)
        }
        if !held.isEmpty && (kind == .confirm || kind == .text || kind == .hotkey) {
            throw args.error("Release held keys and buttons first.")
        }

        switch kind {
        case .move, .drag:
            if kind == .drag && held.contains("mouse.left") { throw args.error("Release the left button before drag.") }
            pointer = try args.takePoint(from: pointer)
            command.points = [pointer]
            if !args.peek.isEmpty {
                command.numbers = [try args.number(args.take("speed"), "speed", 1...Double(Int32.max))]
            }
        case .click:
            command.name = "left"
            if !args.peek.isEmpty && args.peek != "1" && args.peek != "2" {
                command.name = try args.take("a button")
            }
            guard Self.buttons.contains(command.name) else { throw args.error("Expected left, right or middle.") }
            guard !held.contains("mouse." + command.name) else { throw args.error("That button is already down.") }
            if !args.peek.isEmpty {
                let count = try args.take("click count")
                guard count == "1" || count == "2" else { throw args.error("Expected 1 or 2 clicks.") }
                command.options["count"] = count
            }
        case .scroll:
            let fields = try args.take("scroll pixels").split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count <= 2 else { throw args.error("Expected vertical and optional horizontal pixels.") }
            command.numbers = try fields.map { Double(try args.integer($0, "pixels", Int(Int32.min)...Int(Int32.max))) }
            if fields.count == 1 { command.numbers.append(0) }
        case .angle:
            command.numbers = [try args.number(args.take("degrees"), "degrees", -360...360)]
        case .confirm:
            let delay = try args.number(args.take("a delay"), "milliseconds", 0...Double(Int32.max))
            guard delay > 0 else { throw args.error("Review time must be positive.") }
            command.numbers = [delay]
            pointer = try args.takePoint()
            command.points = [pointer]
        case .sleep:
            command.numbers = args.peek.isEmpty ? [100] :
                [try args.number(args.take("a delay"), "milliseconds", 0...Double(Int32.max))]
        case .wait:
            command.numbers = [try args.number(args.take("a timestamp"), "seconds", 0...9_223_372_036)]
        case .press, .hold:
            let explicitKey = kind == .hold && args.consume("key")
            let key = try args.take("a key")
            let lower = key.lowercased()
            let mouse = kind == .hold && !explicitKey && Self.buttons.contains(lower)
            guard mouse || Self.keys.contains(lower) || (key.count == 1 && key.first?.isWhitespace == false) else {
                throw args.error("Expected a known key name, F1–F20 or a single character.")
            }
            command.name = key.count == 1 ? key : lower
            if explicitKey { command.options["key"] = "true" }
            let id = mouse ? "mouse." + lower : "key." + (Self.aliases[lower] ?? lower)
            guard !held.contains(id) else { throw args.error("That key or button is already held.") }
            if kind == .hold { held.insert(id) }
        case .release:
            held.removeAll()
        case .text:
            command.text = try args.literal("literal text", spaces: true)
            guard TypingLiteral.isValid(command.text) else {
                throw args.error("Expected single-line text without controls, up to \(TypingLiteral.maxUnitsPerEvent) UTF-16 units per character.")
            }
        case .hotkey:
            command.name = try args.take("a shortcut")
            guard Self.hotkeys.contains(command.name) else { throw args.error("Unknown symbolic shortcut.") }
        case .box, .fill, .rect, .line, .platter, .circle, .arc, .polyline, .label, .canvas, .ink,
             .canvasList, .clearAnnotations:
            try drawing.parse(&command, &args)
        case .activate, .dismiss, .task, .files, .history:
            command = try args.repositoryCommand(kind, patch: patch)
        case .finish:
            if !args.rest.isEmpty { command.text = try args.literal("a final answer") }
        case .inspect, .hangup, .stop, .cancelConfirmation:
            break
        }
        try args.end()
        return command
    }
}

/// Validate the entire literal before either insertion path can write a prefix.
/// Joiners participate in spelling and emoji. Preserve their original scalars
/// and all combining marks without normalizing the payload.
enum TypingLiteral {
    static let maxUnitsPerEvent = 20
    static let maxUnitsForSelection = 80

    static func isValid(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        for character in text {
            guard character.utf16.count <= maxUnitsPerEvent else { return false }
            for scalar in character.unicodeScalars {
                switch scalar.properties.generalCategory {
                case .control, .lineSeparator, .paragraphSeparator:
                    return false
                case .format:
                    guard scalar.value == 0x200C || scalar.value == 0x200D else { return false }
                default:
                    break
                }
            }
        }
        return true
    }
}
