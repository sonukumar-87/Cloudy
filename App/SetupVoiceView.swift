import AssistantCore
import SwiftUI

/// Picker identity is the saved preference. Only resolution decides which
/// decoder actually runs. The automatic case must remain selectable.
struct LocalVoiceSelection {
    let choice:LocalSpeechEngine
    let decoder:LocalSpeechEngine
    init(_ raw:String,locale:Locale,installed:Bool) {
        choice=LocalSpeechEngine(rawValue:raw) ?? .automatic
        decoder=LocalSpeechEngine.resolved(raw,locale:locale,installed:installed)
    }
    var showsLanguage:Bool {choice != .parakeet}

    static func setupCommand(bundle: URL) -> String {
        let script = bundle.appendingPathComponent("Contents/Resources/setup-local-speech")
        let path = script.path.replacingOccurrences(of: "'", with: "'\\''", options: .literal)
        return "python3 -IB '\(path)' --download"
    }
}

/// Describes only effective opt-ins. A saved key does not imply API access.
struct SpeechKeyUse:Equatable {
    let input:String?
    let replies:Bool
    let modelIDs:[String]
    init?(live:Bool,clip:Bool,replies:Bool,
          clipID:String = ModelDefaults.current.transcription,
          replyModel:RealtimeReplyModel = .mini) {
        guard live || clip || replies else {return nil}
        input=live ? "GPT Live" : clip ? "Recorded clip" : nil
        self.replies=replies
        modelIDs = [live ? LiveTranscription.modelID : clip ? clipID : nil,
                    replies ? replyModel.rawValue : nil].compactMap { $0 }
    }
    func status(_ state:KeyState?)->String {
        let issue:String
        switch state {
        case nil:return "Checking key status…"
        case .present:return "Saved in Keychain"
        case .empty:issue="No OpenAI API key saved."
        case .locked:issue="Keychain is locked."
        case .unavailable:issue="Key status unavailable."
        }
        var parts=[issue]
        if let input {
            parts.append(input+(state == .empty ? " needs a key to start." : " may be unavailable."))
        }
        if replies {
            parts.append(state == .empty ? "Replies use System voice." : "Replies may use System voice.")
        }
        return parts.joined(separator:" ")
    }
}

enum ReplyActivation: Equatable {
    case off, system, confirmPaid

    @MainActor static func choice(enabling: Bool, store: SettingsStore, session: ComposerSession) -> Self {
        if !enabling { return .off }
        return session.usesReplyAPI(store) ? .confirmPaid : .system
    }
}

@MainActor struct SetupVoiceView: View {
    let session:ComposerSession
    let store:SettingsStore

    @Environment(\.colorScheme) private var scheme
    @AppStorage(LocalSpeechEngine.key) private var localEngine=LocalSpeechEngine.automatic.rawValue
    @AppStorage(LiveSpeechLocale.key) private var locale=""
    @State private var requested:String?
    @State private var failed=false
    private var colors:SurfaceColors {SurfaceColors(scheme)}
    private var hosted:Bool {session.permitsSpeechAPI(store)}
    private var idle:Bool {!session.busy && !session.preparingVoice && !session.autoAsk}
    private var spoken:Bool {store.enabled("spokenStatus")}
    private var installed:Bool {LocalSpeechEngine.installed}
    private var recognition:String {
        if session.usesLiveAPI(store) {return "GPT Live"}
        if session.usesHostedVoice(store) {return "OpenAI"}
        return LocalSpeechEngine.resolved(localEngine,locale:LiveSpeechLocale.preferred(locale),installed:installed).rawValue
    }
    private var detail:String {
        switch recognition {
        case "GPT Live":return "GPT Live Transcribe streams speech to OpenAI. Your API key is billed separately from ChatGPT."
        case "OpenAI":return "Stop recording to send a clip to OpenAI. Uses your API key. Escape discards it."
        case "parakeet":return installed ? "On this Mac · Fast English commands and 24 other European languages. No speech API charges." : "Parakeet is missing. Select Apple Speech or reinstall the local model."
        default:return "On this Mac · Uses the speech language installed in macOS."
        }
    }

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Picker(selection:Binding(get:{recognition},set:{ option in
                guard idle else {return}
                if option=="GPT Live" || option=="OpenAI" {
                    if hosted {requested=option}
                } else if store.set("speechInput","On this Mac") {
                    localEngine=option
                    failed=false
                } else {failed=true}
            })) {
                Text(installed ? "Parakeet v3":"Parakeet v3 · Missing").tag("parakeet").disabled(!installed)
                Text("Apple Speech").tag("apple")
                if hosted {
                    Divider()
                    Text("GPT Live · API").tag("GPT Live")
                    if session.allowsHostedRequests {Text("Recorded clip · API").tag("OpenAI")}
                }
            } label: {label("Listen with","waveform")}
            .disabled(!idle).accessibilityIdentifier("setup.speechInput")
            hint(detail)
            Divider()
            Toggle(isOn:Binding(get:{spoken},set:{save("spokenStatus",$0 ? "1":"0")})) {
                label("Speak brief replies","speaker.wave.2")
            }.toggleStyle(.switch).accessibilityIdentifier("setup.spokenStatus")
            if spoken {
                Picker(selection:Binding(get:{session.usesReplyAPI(store) ? "Realtime API":"On this Mac"},set:{ option in
                    if option=="Realtime API" {if hosted {requested=option}}
                    else {save("speechReply","On this Mac")}
                })) {
                    Text("System voice").tag("On this Mac")
                    if hosted {Text("GPT Realtime · API").tag("Realtime API")}
                } label:{label("Reply voice","text.bubble")}
                .accessibilityIdentifier("setup.speechReply")
                hint(session.usesReplyAPI(store)
                     ? "OpenAI generates speech from brief reply text. API charges apply. If unavailable, your Mac reads it."
                     : "Your Mac reads brief replies with its built-in voice.")
            }
            if session.hub?.profiles.selected == .codex {
                hint("Your ChatGPT plan covers Codex tasks. Voice options marked API are billed separately.")
            } else if !hosted {hint("Local only is on. Audio stays on this Mac.")}
            if failed {Text("Couldn’t save this choice. Try again.").font(.callout).foregroundStyle(.red)}
        }
        .multilineTextAlignment(.leading)
        .padding(14)
        .background(colors.panel.opacity(scheme == .dark ? 0.48 : 0.72),in:RoundedRectangle(cornerRadius:16))
        .overlay(RoundedRectangle(cornerRadius:16).strokeBorder(colors.rule))
        .frame(maxWidth:520,alignment:.leading)
        .confirmationDialog(requested=="Realtime API" ? "Send reply text to OpenAI?" :
            requested=="GPT Live" ? "Stream speech to OpenAI?" : "Send recordings to OpenAI?",
            isPresented:Binding(get:{requested != nil},set:{if !$0 {requested=nil}}),
            titleVisibility:.visible,presenting:requested) { option in
            Button("Use paid API") {
                guard hosted,option=="Realtime API" || idle else {return}
                save(option=="Realtime API" ? "speechReply":"speechInput",option)
            }
            Button("Cancel",role:.cancel) {}
        } message:{option in
            Text(option=="GPT Live"
                 ? "While listening, Cloudy sends detected speech, including nearby voices, to OpenAI before speaker filtering. This also applies in Guide and Private. It uses your saved API key and costs extra. This choice stays on until you change it."
                 : option=="OpenAI" ? "Stopping a recording sends it to OpenAI for transcription, including in Guide and Private. This uses your saved API key and may cost money."
                 : "OpenAI receives up to 100 characters of each brief reply, including in Guide and Private. The voice is AI-generated. API charges may apply.")
        }
        .onChange(of:store.profile) {_,_ in requested=nil}
        .onChange(of:hosted) {_,enabled in if !enabled {requested=nil;session.stopVoiceReply()} }
    }
    private func save(_ key:String,_ value:String) {
        failed = !store.set(key,value)
        if !failed,key != "speechInput" {session.stopVoiceReply()}
    }
    private func label(_ title:String,_ symbol:String)->some View {
        HStack(spacing:8) {
            Image(systemName:symbol).foregroundStyle(colors.accent).frame(width:19).accessibilityHidden(true)
            Text(title).font(.body.weight(.medium))
        }
    }
    private func hint(_ text:String)->some View {
        Text(text).font(.callout).foregroundStyle(colors.footnote).fixedSize(horizontal:false,vertical:true)
    }
}
