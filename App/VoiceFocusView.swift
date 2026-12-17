import SwiftUI

@MainActor
struct VoiceFocusView: View {
    let session: ComposerSession
    let profile: UUID

    @State private var enrollment = VoiceEnrollment()
    @State private var readyProfile: UUID?
    @State private var confirmForget = false
    @State private var confirmQuietRemoval = false
    @State private var retry = 0
    @Environment(\.skyScale) private var scale
    @Environment(\.colorScheme) private var scheme

    private var blocked: Bool { session.busy || session.autoAsk || session.preparingVoice }
    private var available: Bool { !blocked && readyProfile == profile }
    private var colors: SurfaceColors { SurfaceColors(scheme) }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RowSymbol(name: "waveform", hue: 0x887bda).padding(.top, 2)
            if blocked {
                if session.voiceSharing.live(for: profile) {
                    VStack(alignment: .leading, spacing: 9) {
                        row(session.voiceFocusTitle) { EmptyView() }
                        GuestVoiceControl(session: session, profile: profile, live: true)
                    }
                } else if session.hasTemporaryVoice {
                    row("Using a session voice. Relearn between tasks if Cloudy picked up the wrong person.") {
                        RelearnVoiceControl(session:session,profile:profile)
                    }
                } else if session.voiceSharing == .next(profile) {
                    row("Guest selected for the next listening session.") {
                        Button("Cancel guest") { session.setNextGuest(false, profile: profile) }
                            .buttonStyle(SoftButton())
                    }
                } else {
                    row("Available when Cloudy is idle.") { EmptyView() }
                }
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    if readyProfile == profile {
                        controls
                        if let error = enrollment.error, !error.isEmpty {
                            Label(error, systemImage: "exclamationmark.circle")
                                .font(.callout).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("voiceFocus.error")
                        }
                    } else {
                        loading
                    }
                }
                .task(id: profile) {
                    guard !blocked, !Task.isCancelled else { return }
                    if let readyProfile, readyProfile != profile { close() }
                    await enrollment.refresh(profile)
                    guard !blocked, !Task.isCancelled else { return }
                    if enrollment.state != .saved { session.setNextGuest(false, profile: profile) }
                    readyProfile = profile
                }
                .id(retry)
            }
        }
        .padding(.vertical, 7 * scale)
        .onChange(of: blocked) { _, busy in if busy { close() } }
        .onDisappear { close() }
        .confirmationDialog("Forget your voice for this profile?", isPresented: $confirmForget) {
            Button("Forget my voice", role: .destructive) {
                guard available, case .saved = enrollment.state else { return }
                session.setNextGuest(false, profile: profile)
                enrollment.forget()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(enrollment.whisperSaved ? "This removes both your normal voice and whisper from this Mac." :
                 "Cloudy will return to automatic voice focus on this Mac.")
        }
    }

    private func close() {
        confirmQuietRemoval = false
        confirmForget = false
        readyProfile = nil
        enrollment.cancel()
    }

    private func row<Actions: View>(_ detail: String, title: String = "Voice focus",
                                    @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15 * scale, weight: .medium, design: .rounded))
                Text(detail).font(.system(size: 12 * scale)).foregroundStyle(colors.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("voiceFocus.status")
            actions().fixedSize(horizontal: true, vertical: false)
        }
    }

    private var loading: some View {
        row("Checking voice settings…") { ProgressView().controlSize(.small).accessibilityHidden(true) }
    }

    @ViewBuilder private var controls: some View {
        switch enrollment.state {
        case .loading:
            loading
        case .automatic:
            row("Starts with the first clear request each session. Learn your voice once for a shared office.") {
                Button("Learn my voice") {
                    guard available, case .automatic = enrollment.state else { return }
                    enrollment.begin(profile)
                }
                .buttonStyle(SoftButton())
                .accessibilityHint("Shows the first phrase with the microphone off.")
                .accessibilityIdentifier("voiceFocus.learn")
            }
        case .saved:
            row("Your voice reference stays in this Mac’s Keychain.") {
                Button("Forget my voice") {
                    guard available, case .saved = enrollment.state else { return }
                    confirmForget = true
                }
                .buttonStyle(SoftButton())
                .accessibilityIdentifier("voiceFocus.forget")
            }
            if enrollment.whisperSaved {
                row("Your whisper reference is saved alongside your usual voice.",title:"Quiet speech") {
                    Button("Forget whisper") {
                        guard available else {return}
                        confirmQuietRemoval=true
                    }
                    .buttonStyle(SoftButton())
                    .accessibilityIdentifier("voiceFocus.forgetWhisper")
                    .confirmationDialog("Forget your whisper?",isPresented:$confirmQuietRemoval) {
                        Button("Forget whisper",role:.destructive) {
                            guard available else {return}
                            enrollment.forgetWhisper()
                        }
                        Button("Cancel",role:.cancel) {}
                    } message: {Text("Your usual voice will stay saved.")}
                }
            } else {
                row("Whisper three short phrases to add a quiet voice alongside your usual one.",title:"Quiet speech") {
                    Button("Learn my whisper") {
                        guard available else {return}
                        enrollment.begin(profile,whisper:true)
                    }
                    .buttonStyle(SoftButton())
                    .accessibilityHint("Shows the first phrase with the microphone off.")
                    .accessibilityIdentifier("voiceFocus.learnWhisper")
                }
            }
            GuestVoiceControl(session: session, profile: profile, live: false)
        case .review where enrollment.index == 3:
            row(enrollment.learningWhisper ?
                "Save a whisper reference alongside your usual voice in this Mac’s Keychain? Recordings are discarded." :
                "Save a voice reference in this Mac’s Keychain? Recordings are discarded.") {
                HStack(spacing: 8) {
                    cancelButton
                    Button(enrollment.learningWhisper ? "Save my whisper" : "Save my voice") {
                        guard available, case .review = enrollment.state, enrollment.index == 3 else { return }
                        enrollment.save()
                    }
                    .buttonStyle(SoftButton(primary: true))
                    .accessibilityIdentifier("voiceFocus.save")
                }
            }
        case .review, .preparing, .reading:
            row(enrollment.learningWhisper ?
                "When you see “Whisper now”, whisper the full phrase at your usual distance. Setup stays on this Mac." :
                "When you see “Speak now”, read the phrase in your usual voice. Setup stays on this Mac.",
                title: "Reading \(enrollment.index + 1) of 3 · 5 seconds") { cancelButton }
            Text(verbatim: enrollment.phrase)
                .font(.system(size: 16 * scale, weight: .medium, design: .rounded))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 13).padding(.vertical, 10)
                .background(colors.rule, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityIdentifier("voiceFocus.phrase")
            readingStatus
        case .saving:
            row("Saving voice settings…") { ProgressView().controlSize(.small).accessibilityHidden(true) }
        case .unavailable:
            row("Voice setup is unavailable.") {
                Button("Try again") {
                    guard available, case .unavailable = enrollment.state else { return }
                    readyProfile = nil
                    retry += 1
                }
                .buttonStyle(SoftButton())
                .accessibilityIdentifier("voiceFocus.retry")
            }
        }
    }

    private var cancelButton: some View {
        Button("Cancel") { if available { enrollment.cancel() } }
            .buttonStyle(SoftButton())
            .accessibilityHint("Stops setup and discards these readings.")
            .accessibilityIdentifier("voiceFocus.cancel")
    }

    private var readingStatus: some View {
        HStack(spacing: 10) {
            switch enrollment.state {
            case .review:
                Button("Start reading") {
                    guard available, case .review = enrollment.state, enrollment.index < 3 else { return }
                    enrollment.read()
                }
                .buttonStyle(SoftButton(primary: true))
                .accessibilityHint("Turns on the microphone for one five-second reading.")
                .accessibilityIdentifier("voiceFocus.read")
                Label("Microphone off", systemImage: "mic.slash").foregroundStyle(colors.footnote)
            case .preparing:
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Getting the microphone ready…")
            case .reading:
                Label(enrollment.learningWhisper ? "Whisper now" : "Speak now", systemImage: "mic.fill").fixedSize()
                ProgressView(value: enrollment.progress)
                    .progressViewStyle(.linear).accessibilityLabel("Reading progress")
                HStack(alignment: .center, spacing: 3) {
                    ForEach(0..<5, id: \.self) { bar in
                        Capsule().fill(enrollment.level > Double(bar) / 5 ? colors.accent : colors.rule)
                            .frame(width: 3, height: CGFloat(6 + bar * 3))
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Microphone level")
                .accessibilityValue(Text(enrollment.level, format: .percent.precision(.fractionLength(0))))
            default:
                EmptyView()
            }
        }
        .font(.system(size: 12 * scale, weight: .medium))
        .frame(minHeight: 30)
    }
}

/// The settings switch arms only the next live mic. The popover switch
/// changes only the current listener and never writes an enrollment.
struct GuestVoiceControl: View {
    let session: ComposerSession
    let profile: UUID
    let live: Bool

    private var enabled: Bool {
        session.voiceSharing == (live ? .guest(profile) : .next(profile))
    }
    private var available: Bool {
        live ? session.canSwitchGuest(profile: profile) : enabled || session.canArmGuest
    }
    private var detail: String {
        if !available {
            return session.switchingInput ? "Wait for the microphone to switch." :
                "Finish or cancel requests before switching voices."
        }
        if !live {
            return enabled ? "Cloudy will follow the first clear request next time you listen. Your saved voice returns when listening stops." :
                "Let someone else use Cloudy without changing your saved voice."
        }
        return "Switch off to use your saved voice again. Guest mode ends when listening stops."
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(live ? "Guest for this session" : "Guest for one session", isOn: Binding(
                get: { enabled },
                set: { value in
                    guard available else { return }
                    if live { session.setLiveGuest(value, profile: profile) }
                    else { session.setNextGuest(value, profile: profile) }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!available)
            .accessibilityIdentifier(live ? "voiceFocus.guest.live" : "voiceFocus.guest.next")
            .accessibilityHint(live && !enabled && available ? "Use the first clear guest request until listening stops." : detail)
            if !live || enabled || !available {
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

@MainActor
struct RelearnVoiceControl: View {
    let session: ComposerSession
    let profile: UUID
    var body: some View {
        Button("Relearn voice") {
            session.relearnVoice(profile:profile)
        }
        .buttonStyle(.borderless)
        .disabled(!session.canRelearnVoice(profile:profile))
        .font(.callout.weight(.medium))
        .help("Between tasks, clear the temporary voice and recent conversation. Your next clear request sets the voice for this session.")
        .accessibilityIdentifier("voiceFocus.relearn")
    }
}
