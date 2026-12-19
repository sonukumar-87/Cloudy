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
        // set() reloads preferences. Decide consent against that same saved voice.
        store.reload()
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
    @State private var installation=SpeechInstallation.shared
    @State private var showPrerequisites=false
    private var colors:SurfaceColors {SurfaceColors(scheme)}
    private var hosted:Bool {session.permitsSpeechAPI(store)}
    private var idle:Bool {session.mayChangeVoiceInput}
    private var spoken:Bool {store.enabled("spokenStatus")}
    private var installed:Bool {installation.installed}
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
                     replies:spoken && session.usesReplyAPI(store),
                     clipID:store.value("transcribe"),replyModel:RealtimeReplyOptions(store).model)
    }
    @ViewBuilder private var recognitionDetail:some View {
        if session.usesLiveAPI(store) {
            hint("GPT Live Transcribe streams detected speech to OpenAI. Your API account pays for audio.")
        } else if session.usesHostedVoice(store) {
            hint("Stop recording to send a clip to OpenAI. API charges apply. Escape discards it.")
        } else {
            if store.value("speechInput") != "On this Mac" {
                hint("Your saved API input is inactive. Cloudy listens on this Mac.")
            }
            if local.decoder == .parakeet && installed {
                hint(local.choice == .automatic
                     ? "Automatic uses Parakeet v3 for English and Apple Speech for other languages."
                     : "Parakeet v3 detects the language and transcribes your speech on this Mac.")
            } else if local.choice == .automatic {
                hint(installed
                     ? "Automatic uses Apple Speech for this language. Choose Parakeet v3 in Listen with to use language detection."
                     : "Automatic uses Apple Speech now and switches to Parakeet v3 for English once installed.")
            } else if local.choice == .parakeet {
                hint("Parakeet v3 is missing. Install it below or choose Apple Speech in Listen with.")
            }
            if !installed { localInstallation }
            else if local.choice != .automatic, local.decoder != .parakeet {
                hint("Parakeet v3 is ready. Choose it in Listen with to switch.")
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
                Text(installed ? "Parakeet v3 · Recommended":"Parakeet v3 · Download below").tag("parakeet").disabled(!installed)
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
            if apiUse?.input == nil {
                Button(action: session.showVoiceCheck) {
                    Label("Check this microphone",systemImage:"waveform.badge.magnifyingglass")
                }
                .buttonStyle(.link).disabled(!idle || session.busy || installation.isBusy || (!installed && local.choice == .parakeet))
                .accessibilityIdentifier("setup.voiceCheck")
            }
            Divider()
            Toggle(isOn:Binding(get:{spoken},set:{ enabled in
                guard idle || !enabled else {return}
                switch ReplyActivation.choice(enabling:enabled, store:store, session:session) {
                case .off: save("spokenStatus","0")
                case .system: save("spokenStatus","1")
                case .confirmPaid: requested="Realtime API"
                }
            })) {
                label("Speak brief replies","speaker.wave.2")
            }.toggleStyle(.switch).disabled(!idle && !spoken).accessibilityIdentifier("setup.spokenStatus")
            if !spoken && !idle {
                hint("Stop listening before turning on spoken replies so Cloudy can prepare echo cancellation.")
            } else if !spoken {
                hint(session.usesReplyAPI(store)
                     ? "A paid voice is saved. For local replies, turn this on and choose “Use system voice” when asked."
                     : "For local text-to-speech, turn this on and choose System voice under Reply voice.")
            }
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
                    replyChoices
                    hint("OpenAI receives up to 100 characters to speak. API charges apply. If unavailable, your Mac reads the reply.")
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
                KeyPane(profile:store.profile,model:apiUse.modelIDs.first ?? "",compact:true,speech:apiUse)
                    .id(store.profile)
            } else if hosted && session.hub?.profiles.selected == .codex {
                hint("ChatGPT covers Codex tasks. Voice options marked API require a separate OpenAI API key.")
            } else if session.hub?.profiles.localOnly == true {
                DisclosureGroup("Use GPT Live or an OpenAI voice") {
                    VStack(alignment:.leading,spacing:8) {
                        hint("Turn off Local only for GPT Live input. For GPT Realtime output, also turn on Speak brief replies. Both need an OpenAI API key and cost extra. Your planner stays the same.")
                        Button("Turn off Local only") {
                            guard canUnlock,let hub=session.hub else {return}
                            failed = !hub.profiles.setLocalOnly(false)
                            if !failed { session.resetDestination() }
                        }.disabled(!canUnlock).accessibilityIdentifier("setup.enableAPIChoices")
                    }.padding(.top,6)
                }.font(.callout)
            }
            if failed {Text("Couldn’t save this choice. Try again.").font(.callout).foregroundStyle(.red)}
        }
        .multilineTextAlignment(.leading)
        .padding(14)
        .background(colors.panel.opacity(scheme == .dark ? 0.48 : 0.72),in:RoundedRectangle(cornerRadius:16))
        .overlay(RoundedRectangle(cornerRadius:16).strokeBorder(colors.rule))
        .frame(maxWidth:.infinity,alignment:.leading)
        .onAppear { installation.refresh() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            installation.refresh()
        }
        .confirmationDialog(requested=="Realtime API" ? "Send reply text to OpenAI?" :
            requested=="GPT Live" ? "Stream speech to OpenAI?" : "Send recordings to OpenAI?",
            isPresented:Binding(get:{requested != nil},set:{if !$0 {requested=nil}}),
            titleVisibility:.visible,presenting:requested) { option in
            Button("Use paid API") {
                guard hosted,idle || (option=="Realtime API" && spoken),
                      option != "OpenAI" || session.allowsHostedRequests else {return}
                if option == "Realtime API" {
                    save("speechReply",option)
                    if !failed {save("spokenStatus","1")}
                } else {
                    save("speechInput",option)
                }
            }
            if option == "Realtime API" && !spoken {
                Button("Use system voice") {
                    guard idle else {return}
                    save("speechReply","On this Mac")
                    if !failed {save("spokenStatus","1")}
                }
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
    private var canUnlock:Bool {
        idle && session.mayChangeDestination && session.hub?.owner == store.profile &&
            session.hub?.running == 0 && session.hub?.profiles.localOnly == true
    }

    @ViewBuilder private var replyChoices: some View {
        let options=RealtimeReplyOptions(store)
        Picker(selection:Binding(get:{options.model},set:{save("replyModel",$0.rawValue)})) {
            Text("GPT Realtime 2.1 mini").tag(RealtimeReplyModel.mini)
            Text("GPT Realtime 2.1").tag(RealtimeReplyModel.standard)
        } label:{ label("Reply model","waveform.circle") }.accessibilityIdentifier("setup.replyModel")
        Picker(selection:Binding(get:{options.voice},set:{save("replyVoice",$0.rawValue)})) {
            ForEach(RealtimeVoice.allCases,id:\.rawValue) { Text($0.rawValue.capitalized).tag($0) }
        } label:{ label("Voice","person.wave.2") }.accessibilityIdentifier("setup.replyVoice")
    }

    private var localInstallation: some View {
        VStack(alignment:.leading,spacing:8) {
            Label("NVIDIA Parakeet v3",systemImage:"waveform")
                .font(.system(.body,design:.rounded,weight:.semibold))
            if !installation.isBusy {
                hint("Recommended for local speech recognition. Expand “Python 3.12 and uv required” for setup links, then choose Download Parakeet (about 670 MB plus the runtime).")
            }
            if let message=installation.message {
                HStack {
                    if installation.isBusy {ProgressView().controlSize(.small)}
                    hint(message)
                }.accessibilityIdentifier("setup.installStatus")
            }
            HStack(spacing:12) {
                if installation.isBusy {
                    Button("Cancel download") {installation.cancel()}
                } else {
                    Button("Download Parakeet") {
                        guard idle else {return}
                        SpeechStandby.shared.discard()
                        installation.install()
                    }.buttonStyle(SoftButton(primary:true)).disabled(!idle || !installation.available)
                        .accessibilityIdentifier("setup.downloadSpeech")
                    Button("Check again") {installation.refresh()}.buttonStyle(.link)
                }
            }
            DisclosureGroup("Python 3.12 and uv required",isExpanded:$showPrerequisites) {
                VStack(alignment:.leading,spacing:6) {
                    hint("Parakeet downloads come from the Python package index and Hugging Face.")
                    HStack {
                        Link("Get Python 3.12",destination:URL(string:"https://www.python.org/downloads/macos/")!)
                        Link("Install uv",destination:URL(string:"https://docs.astral.sh/uv/getting-started/installation/")!)
                    }
                    if InstallLocations.packaged {
                        hint("Or use Terminal with the included installer")
                        Text(LocalVoiceSelection.setupCommand(bundle:Bundle.main.bundleURL))
                            .font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                    }
                }.padding(.top,4)
            }.font(.callout)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
            .background(colors.accent.opacity(0.08),in:RoundedRectangle(cornerRadius:12))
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
