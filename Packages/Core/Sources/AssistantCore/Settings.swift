import Foundation
import Observation

public enum SettingsPage: String, CaseIterable, Sendable, Identifiable {
    case general = "General", mac = "Local Mac", record = "Record", developer = "Developer", appearance = "Appearance"
    public var id: String { rawValue }
    public var icon: String {
        switch self {
        case .general: "gearshape"
        case .mac: "desktopcomputer"
        case .record: "record.circle"
        case .developer: "hammer"
        case .appearance: "circle.lefthalf.filled"
        }
    }
}

public struct ModelDefaults: Decodable, Sendable {
    public let agent, voice, transcription: String
    public let fastModels, ultraModels: [String]
    public let efforts: [String]
    public let fast: Bool
    public static let current: Self = {
        let bundled = Bundle.main.url(forResource: "ModelDefaults", withExtension: "json")
        #if CLOUDY_STANDALONE
        let resource = bundled
        #else
        let resource = bundled ?? Bundle.module.url(forResource: "ModelDefaults", withExtension: "json")
        #endif
        guard let url = resource,
              let data = try? Data(contentsOf: url),
              let model = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self(agent: "", voice: "", transcription: "", fastModels: [], ultraModels: [], efforts: [], fast: false) }
        return model
    }()
}

public enum RowKind: Sendable {
    case toggle, choice([String]), slider(ClosedRange<Double>, Double, String), text, action, info
}

public struct RowDescriptor: Sendable, Identifiable {
    public let id: String
    public let title: String
    public let hint: String
    public let kind: RowKind
    public let initial: String
    public let requires: String?

    init(_ id: String, _ title: String, _ kind: RowKind, _ initial: String = "", _ hint: String = "", requires: String? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.initial = initial
        self.hint = hint
        self.requires = requires
    }

    public func accepts(_ value: String) -> Bool {
        switch kind {
        case .toggle: return value == "1" || value == "0"
        case .choice(let options): return options.contains(value)
        case let .slider(range, step, _):
            guard let number = Double(value), number.isFinite, range.contains(number) else { return false }
            let increments = (number - range.lowerBound) / step
            return abs(increments - increments.rounded()) < 0.000001
        case .text:
            return !value.lowercased().hasPrefix("sk-") && value.range(
                of: #"^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}$"#, options: .regularExpression
            ) != nil && !value.contains(where: { $0.isWhitespace })
        case .info, .action: return false
        }
    }

    func restored(_ input: String) -> String {
        if accepts(input) { return input }
        guard case let .slider(range, step, _) = kind,
              let value = Double(input), value.isFinite else { return initial }
        if id == "context" && value <= 0 { return initial }
        let bounded = min(range.upperBound, max(range.lowerBound, value))
        let n = range.lowerBound + ((bounded - range.lowerBound) / step).rounded() * step
        return String((n * 1_000_000).rounded() / 1_000_000)
    }
}

public struct PreferenceSection: Identifiable, Sendable {
    public let page: SettingsPage
    public let title: String
    public let rows: [RowDescriptor]
    public var id: String { page.id + "." + title }
    init(_ page: SettingsPage, _ title: String, _ rows: [RowDescriptor]) {
        self.page = page
        self.title = title
        self.rows = rows
    }
}

public enum SettingsRegistry {
    public static let effortLabels = ["Automatic", "None", "Extra Low", "Low", "Medium", "High",
                                      "Extra High", "2× High", "3× High", "Max", "Custom"]
    static let model = ModelDefaults.current
    public static let sections: [PreferenceSection] = [
        .init(.general, "Assistant", [
            .init("instructions", "Personal instructions", .info, "No instructions", "Available with encrypted task storage."),
            .init("autoModel", "Choose a model automatically", .toggle, "0", "Limit automatic choices to approved models."),
            .init("agent", "Agent model", .text, model.agent, "Used for text and screen tasks."),
            .init("voice", "Voice model", .text, model.voice, "Used when starting a new voice session."),
            .init("transcribe", "Clip transcription model", .text, model.transcription, "Used for Ask and Edit when hands-free voice is off."),
            .init("speed", "Response speed", .choice(["Standard", "Fast", "Ultrafast"]), "Standard",
                  "Ultrafast needs a compatible model preset."),
            .init("effort", "Reasoning", .choice(effortLabels), "Automatic", "Automatic uses Low for the default assistant model. Other models use their own default."),
            .init("customEffort", "Custom effort", .choice(model.efforts), model.efforts.first ?? ""),
            .init("effortControl", "Show reasoning in the composer", .toggle, "1"),
            .init("localFast", "More local actions", .toggle, "0", "Keyboard shortcuts are already preferred. Also handle exact menu commands without a shortcut and simple drawings locally."),
            .init("steps", "Maximum steps per task", .slider(1...100, 1, "steps"), "100", "Pauses after this many steps or ten minutes. Say Continue to resume the same task.")
        ]),
        .init(.general, "Focus and shortcuts", [
            .init("workMode","How Cloudy helps",.choice(["Foreground","Background","Guide","Private"]),"Foreground"),
            .init("speechInput","Speech recognition",.choice(["On this Mac","OpenAI","GPT Live"]),"On this Mac"),
            .init("speechReply","Spoken reply voice",.choice(["On this Mac","OpenAI","Realtime API"]),"On this Mac"),
            .init("replyModel","Realtime reply model",.choice(RealtimeReplyModel.allCases.map(\.rawValue)),RealtimeReplyModel.mini.rawValue),
            .init("replyVoice","Realtime voice",.choice(RealtimeVoice.allCases.map(\.rawValue)),RealtimeVoice.marin.rawValue),
            .init("focus", "Focus on open", .choice(["Automatic", "Keep active app", "Focus assistant"]), "Automatic"),
            .init("hidden", "Keep working when hidden", .toggle, "0"),
            .init("voiceStart", "Start in voice mode", .toggle, "0"),
            .init("autoAsk", "Hands-free voice", .toggle, "1", "Use the mic or shortcut to start or end live voice."),
            .init("addressVoice", "Require “Cloudy” before requests", .toggle, "0", "For conversations nearby. You can still say stop or cancel without the name."),
            .init("spokenStatus", "Speak brief replies", .toggle, "0", "Cloudy stops speaking when you start talking."),
            .init("openKey", "Open assistant", .info, "Unassigned", "Use Control Space or record a keyboard shortcut. The helper is optional."),
            .init("stopKey", "Stop task", .info, "⌘⇧.", "Reserved for the stop shortcut when available."),
            .init("retainShortcut", "Keep open shortcut after quitting", .toggle, "0", "Requires a registered shortcut."),
            .init("developer", "Show developer controls", .toggle, "0")
        ]),
        .init(.general, "Memory and usage", [
            .init("saveHistory", "Save task history", .toggle, "1", "When off, new foreground tasks keep their notes and history in memory only. Saved tasks stay on this Mac."),
            .init("notes", "Notes per task", .slider(1...100, 1, ""), "8"),
            .init("words", "Words per note", .slider(1...10000, 1, ""), "1000"),
            .init("memory", "Permanent memory", .slider(1...10000, 1, "words"), "100"),
            .init("retention", "Inactive history", .slider(1...3650, 1, "days"), "30"),
            .init("cost", "Show tokens and estimated cost", .toggle, "1", "API usage is separate from a chat subscription.")
        ]),
        .init(.mac, "Pointer", [
            .init("motion", "Pointer speed", .choice(["Deliberate", "Balanced", "Instant"]), "Balanced", "Deliberate moves at 2,600 pt/s. Balanced moves at 5,200 pt/s."),
            .init("cursor", "Cursor style", .choice(["Independent", "System"]), "Independent"),
            .init("clickFX", "Show click effects", .toggle, "1"),
            .init("avoidDock", "Avoid the Dock", .toggle, "1"),
            .init("avoidMenu", "Stay below the menu bar", .toggle, "1")
        ]),
        .init(.mac, "Keyboard", [
            .init("keyboard", "Keyboard focus", .choice(["Automatic", "On", "Off"]), "Automatic"),
            .init("symbolic", "Use validated system shortcuts", .toggle, "1"),
            .init("instant", "Instant typing", .toggle, "0", "Keeps your normal typing delay for later."),
            .init("delay", "Delay per key event", .slider(0...50, 0.05, "ms"), "0.25"),
            .init("press", "Key press length", .slider(0...1000, 1, "ms"), "30")
        ]),
        .init(.mac, "Drawing", [
            .init("draw", "Allow freehand drawing", .toggle, "1"),
            .init("smoothing", "Smoothing", .slider(0...1, 0.05, ""), "1", requires: "draw"),
            .init("drawSpeed", "Drawing speed", .slider(0.25...4, 0.25, "×"), "4", requires: "draw")
        ]),
        .init(.record, "Task recordings", [
            .init("video", "Save a movie and task log", .toggle, "0", "A recording may contain private screen content. This choice never starts recording by itself."),
            .init("mic", "Include microphone", .toggle, "0", "Requires microphone permission at recording time.", requires: "video"),
            .init("systemAudio", "Include system audio", .toggle, "0", "Requires separate capture permission.", requires: "video"),
            .init("gain", "System audio gain", .slider(0...2, 0.05, "×"), "1", requires: "systemAudio"),
            .init("directory", "Recording folder", .action, "Choose…"),
            .init("openFolder", "Show recording folder", .action, "Open")
        ]),
        .init(.record, "File handling", [
            .init("split", "Split long recordings", .toggle, "0", requires: "video"),
            .init("interval", "Start a new file every", .slider(1...1440, 1, "min"), "5", requires: "split"),
            .init("tail", "Continue after task ends", .slider(0...60, 0.5, "s"), "0.5", requires: "video"),
            .init("oneCopy", "Keep one copy", .toggle, "0", requires: "video"),
            .init("keepAudio", "Keep separate audio files", .toggle, "0", requires: "video")
        ]),
        .init(.developer, "Connections", [
            .init("endpoint", "API host", .info, "api.openai.com"),
            .init("timings", "Local connection timings", .toggle, "0", "Diagnostics stay on this Mac."),
            .init("commands", "Show commands", .toggle, "1"),
            .init("raw", "Show redacted events", .toggle, "0"),
            .init("logNotes", "Show note metadata", .toggle, "0"),
            .init("logReasoning", "Show public reasoning summaries", .toggle, "0")
        ]),
        .init(.developer, "Remote", [
            .init("target", "Current destination", .info, "This Mac"),
            .init("remoteQuality", "Video quality", .slider(0.1...4, 0.1, "×"), "1"),
            .init("remotePin", "Keep remote window above others", .toggle, "0")
        ]),
        .init(.developer, "Advanced", [
            .init("temperature", "Temperature", .slider(0...2, 0.1, ""), "1", "Only used by models with temperature control."),
            .init("cancel", "Cancel follow-ups on stop", .toggle, "1"),
            .init("compactSleep", "Combine consecutive waits", .toggle, "0")
        ]),
        .init(.developer, "Session", [
            .init("context", "Context limit", .slider(1...2097152, 1, "tokens"), "524288", "The model’s own limit also applies."),
            .init("resetPercent", "Refresh context at", .slider(1...100, 1, "%"), "90"),
            .init("slow", "Slow reply indicator", .slider(1...60, 1, "s"), "5"),
            .init("speechBuffer", "Speech buffer", .slider(0.5...30, 0.5, "s"), "5"),
            .init("micVolume", "Microphone gain", .slider(0...2, 0.05, "×"), "1")
        ]),
        .init(.developer, "Input", [
            .init("hud", "Show input status", .toggle, "0"),
            .init("pointerQuiet", "Pause after movement", .slider(0...3000, 1, "ms"), "0"),
            .init("keyQuiet", "Pause after a key", .slider(0...3000, 1, "ms"), "0"),
            .init("clickQuiet", "Pause after a click", .slider(0...3000, 1, "ms"), "0")
        ]),
        .init(.developer, "Drawing", [
            .init("trace", "Request a drawing trace", .toggle, "0", "Saving a trace requires separate approval.")
        ]),
        .init(.developer, "Capture", [
            .init("fpsMode", "Frame rate", .choice(["Fixed", "Match display"]), "Fixed", "Display rate is capped at 60 fps."),
            .init("fps", "Fixed rate", .slider(1...60, 1, "fps"), "10"),
            .init("length", "Longest image side", .slider(320...4096, 1, "px"), "1440"),
            .init("quality", "JPEG quality", .slider(0...1, 0.05, ""), "0.8"),
            .init("oneDisplay", "Limit to a single display", .toggle, "0"),
            .init("pointer", "Include the pointer", .toggle, "0"),
            .init("assistantUI", "Include assistant windows", .toggle, "0", "Protected windows remain excluded.")
        ]),
        .init(.developer, "Recording Options", [
            .init("codec", "Movie codec", .choice(["H.264", "HEVC"]), "H.264"),
            .init("sampleRate", "Input sample rate", .choice(["Automatic", "44.1 kHz", "48 kHz"]), "Automatic"),
            .init("packet", "Preferred audio packet", .choice(["10 ms", "20 ms", "40 ms", "60 ms"]), "20 ms")
        ]),
        .init(.appearance, "Feedback", [
            .init("compactTask", "Compact activity", .toggle, "1", "Show a small mascot while working. Replies open automatically."),
            .init("effectSound", "Sound effects", .toggle, "1", "Quiet cues for selections and completed replies."),
            .init("motionFX", "Interface motion", .toggle, "1", "Follows Reduce Motion on this Mac.")
        ]),
        .init(.appearance, "Window appearance", [
            .init("theme", "Appearance", .choice(["System", "Light", "Dark"]), "System"),
            .init("offset", "Top spacing", .slider(0...120, 1, "pt"), "12", "Limited to the visible area of the display.")
        ])
    ]

    public static let rows = Dictionary(uniqueKeysWithValues: sections.flatMap(\.rows).map { ($0.id, $0) })
}

/// A voice preference never enables audio or changes a microphone route.
/// These identifiers are the only model names used to construct a socket URL.
public enum RealtimeReplyModel: String, CaseIterable, Sendable {
    case mini = "gpt-realtime-2.1-mini"
    case standard = "gpt-realtime-2.1"
}

public enum RealtimeVoice: String, CaseIterable, Sendable {
    case marin, cedar, alloy, ash, ballad, coral, echo, sage, shimmer, verse
}
