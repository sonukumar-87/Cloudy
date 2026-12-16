import Carbon.HIToolbox
import CoreGraphics
import Foundation

extension MacInputDevice {
    private static let fixed: [String: Int] = [
        "command": kVK_Command, "cmd": kVK_Command, "right_command": kVK_RightCommand, "right_cmd": kVK_RightCommand,
        "shift": kVK_Shift, "right_shift": kVK_RightShift, "option": kVK_Option, "right_option": kVK_RightOption,
        "ctrl": kVK_Control, "control": kVK_Control, "right_ctrl": kVK_RightControl, "right_control": kVK_RightControl,
        "enter": kVK_Return, "return": kVK_Return, "escape": kVK_Escape, "tab": kVK_Tab,
        "backspace": kVK_Delete, "delete": kVK_Delete, "forward_delete": kVK_ForwardDelete,
        "space": kVK_Space, "home": kVK_Home, "end": kVK_End, "keypad_enter": kVK_ANSI_KeypadEnter,
        "pageup": kVK_PageUp, "pagedown": kVK_PageDown, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "up": kVK_UpArrow, "down": kVK_DownArrow
    ]
    private static let functions = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]
    private static let punctuation = [
        "equal": "=", "minus": "-", "left_bracket": "[", "right_bracket": "]", "apostrophe": "'",
        "semicolon": ";", "backslash": "\\", "comma": ",", "slash": "/", "period": ".", "grave": "\u{60}"
    ]

    static func modifier(_ code: Int) -> CGEventFlags {
        switch code {
        case kVK_Command, kVK_RightCommand: .maskCommand
        case kVK_Option, kVK_RightOption: .maskAlternate
        case kVK_Control, kVK_RightControl: .maskControl
        case kVK_Shift, kVK_RightShift: .maskShift
        default: []
        }
    }

    func key(_ name: String) throws -> DesktopKey {
        try key(name,commandLayer:false)
    }

    func key(_ name:String,commandLayer:Bool) throws -> DesktopKey {
        let lower = name.lowercased()
        if let code = Self.fixed[lower] {
            return DesktopKey(code: CGKeyCode(code), flags: Self.modifier(code))
        }
        if let index = Self.functions.indices.first(where: { lower == "f\($0 + 1)" }) {
            return DesktopKey(code: CGKeyCode(Self.functions[index]))
        }
        let character = Self.punctuation[lower] ?? name
        guard character.count == 1, let input = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else {
            throw DesktopInputFailure.key
        }
        return try withExtendedLifetime(input) {
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            guard CFDataGetLength(data) >= MemoryLayout<UCKeyboardLayout>.size,
                  let bytes = CFDataGetBytePtr(data) else { throw DesktopInputFailure.key }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            let keyboard = UInt32(LMGetKbdType())
            return try Self.findKey(character,commandLayer:commandLayer) { code, modifiers in
                var dead: UInt32 = 0
                var length = 0
                var output = [UniChar](repeating: 0, count: 16)
                let result = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, keyboard,
                                            0, &dead, output.count, &length, &output)
                guard result == noErr, dead == 0, length > 0 else { return nil }
                return String(decoding: output.prefix(length), as: UTF16.self)
            }
        }
    }

    /// Prefer an unmodified key. Dead-key sequences and unmappable characters
    /// belong in literal text, never in a guessed physical chord.
    static func findKey(_ character: String, commandLayer:Bool=false,
                        translate: (CGKeyCode, UInt32) -> String?) throws -> DesktopKey {
        let layers: [(Int, CGEventFlags)] = [
            (0, []), (shiftKey, .maskShift), (optionKey, .maskAlternate),
            (shiftKey | optionKey, [.maskShift, .maskAlternate])
        ]
        for (mask, flags) in layers {
            // Some layouts switch alphabets or key positions under Command.
            // Command is already held; return only the layer's extra flags.
            let state=UInt32((mask | (commandLayer ? cmdKey:0)) >> 8)
            for code in CGKeyCode(0)...127 where translate(code, state) == character {
                return DesktopKey(code: code, flags: flags)
            }
        }
        throw DesktopInputFailure.key
    }

    // System preference IDs identify actions, never physical key positions.
    static let symbolicIDs: [String: Int] = [
        "focus_menu_bar": 7, "focus_dock": 8, "focus_next_window": 9, "focus_toolbar": 10,
        "focus_floating_window": 11, "toggle_full_keyboard_access": 12, "focus_next_control": 13,
        "toggle_zoom": 15, "zoom_in": 17, "zoom_out": 19, "invert_screen": 21, "toggle_zoom_smoothing": 23,
        "increase_contrast": 25, "decrease_contrast": 26, "focus_application_window": 27,
        "screenshot": 28, "screenshot_to_clipboard": 29, "screenshot_region": 30,
        "screenshot_region_to_clipboard": 31, "mission_control": 32, "application_windows": 33,
        "show_desktop": 36, "character_viewer": 50, "toggle_dock_autohide": 51, "focus_status_items": 52,
        "toggle_voice_over": 59, "previous_input_source": 60, "next_input_source": 61,
        "spotlight": 64, "spotlight_window": 65, "look_up_word": 70, "space_left": 79,
        "space_right": 81, "help": 98
    ]

    func shortcut(_ name: String) throws -> DesktopKey {
        var list: Unmanaged<CFArray>?
        let prefs = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString,
                                              "com.apple.symbolichotkeys" as CFString) as? [String: Any] ?? [:]
        guard CopySymbolicHotKeys(&list) == noErr,
              let active = list?.takeRetainedValue() as? [[String: Any]] else { throw DesktopInputFailure.shortcut }
        return try Self.verifiedShortcut(name, prefs: prefs, active: active)
    }

    static func verifiedShortcut(_ name: String, prefs: [String: Any], active: [[String: Any]]) throws -> DesktopKey {
        // The preferences domain stores overrides. A stock Mac may omit
        // Spotlight entirely. Never replace an explicit disabled or invalid entry.
        if name == "spotlight", prefs["64"] == nil {
            let matches = active.filter { row in
                row[kHISymbolicHotKeyCode as String] as? Int == kVK_Space &&
                row[kHISymbolicHotKeyModifiers as String] as? Int == cmdKey
            }
            guard matches.count == 1, matches[0][kHISymbolicHotKeyEnabled as String] as? Bool == true
            else { throw DesktopInputFailure.shortcut }
            return DesktopKey(code:CGKeyCode(kVK_Space),flags:.maskCommand)
        }
        guard let id = symbolicIDs[name], let entry = prefs[String(id)] as? [String: Any],
              entry["enabled"] as? Bool == true, let value = entry["value"] as? [String: Any],
              value["type"] as? String == "standard", let parts = value["parameters"] as? [Int],
              parts.count == 3, (0...127).contains(parts[1]), parts[2] >= 0 else {
            throw DesktopInputFailure.shortcut
        }
        let flags = CGEventFlags(rawValue: UInt64(parts[2]))
        let conversions: [(CGEventFlags, Int)] = [
            (.maskCommand, cmdKey), (.maskShift, shiftKey), (.maskAlternate, optionKey),
            (.maskControl, controlKey), (.maskSecondaryFn, kEventKeyModifierFnMask)
        ]
        var carbon = 0
        var remaining = flags
        for (flag, bit) in conversions where flags.contains(flag) {
            carbon |= bit
            remaining.remove(flag)
        }
        guard remaining.subtracting(.maskNumericPad).isEmpty,
              active.contains(where: { row in
                  row[kHISymbolicHotKeyEnabled as String] as? Bool == true &&
                  row[kHISymbolicHotKeyCode as String] as? Int == parts[1] &&
                  row[kHISymbolicHotKeyModifiers as String] as? Int == carbon
              }) else { throw DesktopInputFailure.shortcut }
        return DesktopKey(code: CGKeyCode(parts[1]), flags: flags)
    }
}
