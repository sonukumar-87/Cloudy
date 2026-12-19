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
    init?(live:Bool,clip:Bool,replies:Bool) {
        guard live || clip || replies else {return nil}
        input=live ? "GPT Live" : clip ? "Recorded clip" : nil
        self.replies=replies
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
    private var idle:Bool {session.mayChangeVoiceInput}
    private var spoken:Bool {store.enabled("spokenStatus")}
    private var installed:Bool {LocalSpeechEngine.installed}
    private var local:LocalVoiceSelection {
        LocalVoiceSelection(localEngine,locale:LiveSpeechLocale.preferred(locale),installed:installed)
    }
    private var recognition:String {
        if session.usesLiveAPI(store) {return "GPT Live"}
        if session.usesHostedVoice(store) {return "OpenAI"}
        return local.choice.rawValue
    }
    private var apiUse:SpeechKeyUse? {
        SpeechKeyUse(live:session.usesLiveAPI(store),clip:session.usesHostedVoice(store),
                     replies:spoken && session.usesReplyAPI(store))
    }
    @ViewBuilder private var recognitionDetail:some View {
        if session.usesLiveAPI(store) {
            hint("GPT Live streams speech to OpenAI. API charges apply.")
        } else if session.usesHostedVoice(store) {
            hint("Stop recording to send a clip to OpenAI. API charges apply. Escape discards it.")
        } else {
            if store.value("speechInput") != "On this Mac" {
                hint("Your saved API input is inactive. Cloudy listens on this Mac.")
            }
            if local.decoder == .parakeet {
                hint(installed ? "NVIDIA Parakeet v3 listens on this Mac. It detects 25 languages automatically, including English." :
                     "Parakeet is missing. Select Apple Speech or reinstall the local model.")
            }
            if InstallLocations.packaged && !installed {
                hint("Optional Parakeet requires Python 3.12 and uv. Run this command in Terminal\n\(LocalVoiceSelection.setupCommand(bundle: Bundle.main.bundleURL))")
                    .textSelection(.enabled)
            }
            if local.showsLanguage {
                LiveRecognitionPreference(session:session,usesApple:local.decoder == .apple)
            }
        }
    }

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Picker(selection:Binding(get:{recognition},set:{ option in
                guard idle else {return}
                SpeechStandby.shared.discard()
                if option=="GPT Live" || option=="OpenAI" {
                    if hosted {requested=option}
                } else if store.set("speechInput","On this Mac") {
                    localEngine=option
                    failed=false
                } else {failed=true}
            })) {
                Text("Automatic").tag(LocalSpeechEngine.automatic.rawValue)
                Text(installed ? "NVIDIA Parakeet v3":"NVIDIA Parakeet v3 · Missing").tag("parakeet").disabled(!installed)
                Text("Apple Speech").tag("apple")
                if hosted {
                    Divider()
                    Text("GPT Live · API").tag("GPT Live")
                    if session.allowsHostedRequests {Text("Recorded clip · API").tag("OpenAI")}
                }
            } label: {label("Listen with","waveform")}
            .disabled(!idle).accessibilityIdentifier("setup.speechInput")
            ListeningNotice()
            recognitionDetail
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
                if session.usesReplyAPI(store) {
                    hint("OpenAI receives brief reply text. API charges apply. System voice reads the reply if Realtime is unavailable.")
                    if let note=session.lastVoiceFallback?.message(for:store.profile) {
                        hint(note).accessibilityIdentifier("setup.voiceFallback")
                    }
                } else if store.value("speechReply") != "On this Mac" {
                    hint("Your saved API voice is inactive. System voice reads replies on this Mac.")
                } else {
                    hint("Your Mac reads brief replies with its built-in voice.")
                }
            }
            if hosted,let apiUse {
                Divider()
                hint("Hosted speech needs an OpenAI API key and is billed separately from ChatGPT.")
                KeyPane(profile:store.profile,model:store.value("agent"),compact:true,speech:apiUse)
                    .id(store.profile)
            } else if hosted && session.hub?.profiles.selected == .codex {
                hint("ChatGPT covers Codex tasks. Voice options marked API require a separate OpenAI API key.")
            } else if session.hub?.profiles.localOnly == true {
                hint("Local only is on. Audio stays on this Mac.")
            }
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
                guard hosted,option=="Realtime API" || idle,
                      option != "OpenAI" || session.allowsHostedRequests else {return}
                save(option=="Realtime API" ? "speechReply":"speechInput",option)
            }
            Button("Cancel",role:.cancel) {}
        } message:{option in
            Text(option=="GPT Live"
                 ? "While listening, Cloudy streams detected speech, including nearby voices, to OpenAI. This also applies in Guide and Private. GPT Live requires an OpenAI API key and is billed separately from ChatGPT. This choice stays on until you change it."
                 : option=="OpenAI" ? "When you stop recording, Cloudy sends the clip to OpenAI for transcription, even in Guide and Private. The clip may include nearby voices. Transcription requires an OpenAI API key and is billed separately from ChatGPT."
                 : "OpenAI receives up to 100 characters of each brief reply, including in Guide and Private. The voice is AI-generated. This requires an OpenAI API key and is billed separately from ChatGPT.")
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
