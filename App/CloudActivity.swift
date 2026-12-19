import SwiftUI
import AssistantCore

/// Compact labels come from the action type. Never put the goal, a window
/// title, or the contents of a queued turn in the persistent status badge.
enum ActivityStage:String {
    case opening = "Opening"
    case writing = "Writing"
    case drawing = "Drawing"
    case scrolling = "Scrolling"
    case moving = "Moving"
    case working = "Working"
    init?(command:String) {
        switch command {
        case "launch":self = .opening
        case "type","text":self = .writing
        case "polyline","line","circle","rect","arc","ink","platter","label","fill","canvas","box":self = .drawing
        case "scroll":self = .scrolling
        case "drag":self = .moving
        case "click","press","hotkey":self = .working
        default:return nil
        }
    }
}

/// The only times the pill needs more than status, input and stop.
enum ActivityPrompt {
    case confirmation(String, cancel: () -> Void)
    case paused(String, resume: () -> Void, cancel: () -> Void)

    var label: String {
        switch self {
        case .confirmation(let text, _), .paused(let text, _, _): text
        }
    }
}

struct CloudActivity: View {
    let title: String
    let recording: Bool
    let complete: Bool
    let level: Double
    let motion: Bool
    let expand: () -> Void
    let stop: () -> Void
    var handsFree = false
    var issue = false
    var sharing = false
    var caption: String?
    var prompt: ActivityPrompt?
    var enteringFromBar = false
    var stage: ActivityStage?
    var finishTurn: (() -> Void)?
    var inputStatus: String?
    @State private var arrived = false

    @Environment(\.accessibilityReduceMotion) private var reduced
    private var microphone: Bool { recording || handsFree }
    private var animate: Bool { motion && !reduced }
    private var arriving: Bool { enteringFromBar && animate && !arrived }

    // Measure the painted cloud, excluding the transparent margins in CloudMark.
    static let markHeight: CGFloat = 42
    static let overlap: CGFloat = 4
    static let pillHeight: CGFloat = 24
    private static let finishWidth: CGFloat = 52

    static func liveCaption(_ words: String, speaking: Bool) -> String? {
        guard speaking, !words.isEmpty else { return nil }
        let clean = LogRedactor.clean(words).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return clean.isEmpty ? nil : String(clean.suffix(64))
    }

    // A decoder can still have words from the previous buffer when input
    // stalls. Only show known readiness labels until the mic is live again.
    private var inputNotice: String? {
        guard let inputStatus else { return nil }
        if inputStatus == "Switching microphone" { return "Switching input" }
        if inputStatus == "Starting mic" { return "Starting mic" }
        if inputStatus.hasPrefix("No mic signal") { return "No mic signal" }
        return nil
    }

    var displayCaption: String? {
        guard prompt == nil else { return nil }
        if let inputNotice { return recording && !issue && !complete ? nil : inputNotice }
        return caption
    }

    var status: String {
        if let prompt { return prompt.label }
        if complete || issue { return title }
        return recording ? inputNotice ?? "Listening" : stage?.rawValue ?? "Working"
    }

    private var stopLabel: String {
        if complete { return "Dismiss" }
        if sharing { return handsFree ? "Stop sharing and listening" : "Stop sharing" }
        if handsFree { return "Stop listening" }
        return recording ? "Discard recording" : "Stop"
    }

    private var detailsLabel: String {
        if issue { return title + ". Review draft" }
        if complete { return "Open reply" }
        if microphone { return "Microphone and activity controls" }
        return "Activity controls"
    }

    var body: some View {
        VStack(spacing: -Self.overlap) {
            Button(action: expand) {
                CloudyActivityMark(level: microphone ? level : 0, motion: animate)
                    .frame(width: 60, height: Self.markHeight)
                    .contentShape(Rectangle())
                    .scaleEffect(arriving ? 0.64 : 1)
                    .opacity(arriving ? 0.12 : 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(detailsLabel)
            .accessibilityValue(status)
            .accessibilityIdentifier("activity.logo")
            .accessibilityAction(named: Text(stopLabel)) { stop() }

            HStack(spacing: 0) {
                details
                if let prompt { controls(prompt) }
                if let finishTurn {
                    action("Finish", perform: finishTurn)
                        .frame(width: Self.finishWidth)
                        .foregroundStyle(.mint)
                        .accessibilityLabel("Finish request")
                        .accessibilityHint("Process this request and keep listening")
                        .accessibilityIdentifier("activity.finishRequest")
                        .help("Finish this request and keep listening")
                }
                Button(action: stop) {
                    Circle().fill(.white).frame(width: 16, height: 16)
                        .overlay {
                            if complete {
                                Image(systemName:"xmark")
                                    .font(.system(size:8.5,weight:.bold)).foregroundStyle(.black)
                            } else {
                                RoundedRectangle(cornerRadius: 1.2)
                                    .fill(.black).frame(width: 6, height: 6)
                            }
                        }
                        .frame(width: 26, height: Self.pillHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(stopLabel)
                .accessibilityIdentifier(sharing ? "composer.stopSharing" : "activity.stop")
                .help(stopLabel)
                .layoutPriority(2)
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .frame(height: Self.pillHeight)
            .background(Color(rgb: 0x151518), in: Capsule())
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.6)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.23), radius: 3, y: 1)
            .animation(animate ? .easeInOut(duration: 0.217) : nil, value: displayCaption != nil)
            .animation(animate ? .easeInOut(duration: 0.217) : nil, value: prompt != nil)
            .offset(y: arriving ? -14 : 0)
            .scaleEffect(arriving ? 0.77 : 1,anchor:.top)
            .opacity(arriving ? 0 : 1)
        }
        .background(alignment:.top) {
            if enteringFromBar && animate {
                // Only the empty shell contracts. No draft or caption is
                // retained in the launch animation or the hosting window.
                Capsule().fill(Color(rgb:0x1b2027))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.16),lineWidth:1))
                    .frame(width:arriving ? 244 : 38,height:38)
                    .opacity(arriving ? 0.95 : 0)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
        .task {
            guard enteringFromBar,animate,!arrived else {return}
            do {try await Task.sleep(for:.milliseconds(12))} catch {return}
            withAnimation(.spring(response:0.21,dampingFraction:0.92)) {arrived = true}
        }
        .environment(\.colorScheme, .dark)
        .transaction { if !animate { $0.animation = nil; $0.disablesAnimations = true } }
    }

    private var details: some View {
        Button(action: expand) {
            HStack(spacing: 5) {
                if sharing {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(rgb: 0xc4bbff))
                }
                Text(status)
                    .contentTransition(.opacity)
                    .animation(animate ? .easeOut(duration:0.11) : nil,value:status)
                    .monospacedDigit()
                    .fixedSize(horizontal: !complete && !issue && prompt == nil,vertical:true)
                    .frame(minWidth: complete || issue || prompt != nil ? nil : 54)
                    .layoutPriority(1)
                if microphone {
                    InlineMicMeter(level: level, motion: animate)
                }
                if let caption = displayCaption {
                    // Reserve one width per utterance so every word doesn't move Stop.
                    Text(verbatim: caption)
                        .truncationMode(.head)
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: finishTurn == nil ? 124 : 124 - Self.finishWidth, alignment: .leading)
                        .privacySensitive()
                        .accessibilityIdentifier("composer.liveText")
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 1)
            .frame(height: Self.pillHeight)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(sharing ? status + ". Using screen context" : status)
        .accessibilityValue(displayCaption ?? "")
        .accessibilityHint(detailsLabel)
        .accessibilityIdentifier(microphone ? "activity.meter" : "activity.status")
    }

    @ViewBuilder private func controls(_ prompt: ActivityPrompt) -> some View {
        switch prompt {
        case .confirmation(_, let cancel):
            action("Cancel", perform: cancel)
                .accessibilityIdentifier("composer.confirmation")
        case .paused(_, let resume, let cancel):
            action("Resume", perform: resume)
                .accessibilityIdentifier("composer.resume")
            action("Cancel", perform: cancel)
                .accessibilityIdentifier("composer.cancel")
        }
    }

    private func action(_ label: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(label).fontWeight(.semibold)
                .padding(.horizontal, 6)
                .frame(height: Self.pillHeight)
                .contentShape(Rectangle())
        }
        .fixedSize()
    }
}

/// Scale the artwork around its optical centre. Neither the button nor the
/// panel follows the signal, even when the microphone reaches its peak.
struct CloudyActivityMark: View {
    @State private var lifted = false
    let level: Double
    let motion: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let animate = motion && !reduced
        let strength = animate ? MicrophoneLevel.strength(level) : 0
        ZStack {
            Circle().fill(.cyan.opacity(0.13 + 0.28 * strength))
                .frame(width: 35, height: 35).blur(radius: 7)
                .scaleEffect(1 + strength * 0.32)
            AssistantMark(artwork: MarkArt.badge)
                .frame(width: 56, height: 56)
                .scaleEffect(1 + strength * 0.045)
                .offset(y:animate && lifted ? -1.2 : 0)
                .rotationEffect(.degrees(animate && lifted ? 1.05 : 0),anchor:.bottom)
        }
        .animation(animate ? .smooth(duration: 0.13) : nil, value: strength)
        .frame(width: 52, height: CloudActivity.markHeight)
        .task(id:animate) {
            guard animate else { lifted = false;return }
            withAnimation(.easeInOut(duration:1.45).repeatForever(autoreverses:true)) {lifted = true}
        }
        .accessibilityHidden(true)
    }
}

#if DEBUG && !SWIFT_PACKAGE
#Preview("Compact activity") {
    VStack(spacing: 26) {
        CloudActivity(title: "", recording: true, complete: false, level: 0.06, motion: true,
                      expand: {}, stop: {}, handsFree: true)
        CloudActivity(title: "", recording: true, complete: false, level: 0.45, motion: true,
                      expand: {}, stop: {}, handsFree: true, caption: "Add that to my shopping list")
        CloudActivity(title: "", recording: false, complete: false, level: 0, motion: false,
                      expand: {}, stop: {}, sharing: true)
    }
    .padding(28)
}
#endif
