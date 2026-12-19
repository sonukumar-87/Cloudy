import AssistantCore
import AssistantPermissions
import AssistantShortcutKit
import AssistantSystem
import ServiceManagement
import SwiftUI

extension Notification.Name {
    static let restartCloudyWelcome = Notification.Name("Cloudy.RestartWelcome")
}

enum WelcomeProgress {
    static func key(for profile:UUID)->String { "tour.cloud.page.v3." + profile.uuidString }
    static func start(profile:UUID,restart:Bool,defaults:UserDefaults = .standard)->Int {
        let key=key(for:profile)
        if restart {defaults.set(0,forKey:key)}
        return defaults.integer(forKey:key)
    }
}

// The raw values are saved destinations, independent of the order of the tour.
// Keep v2 entry points 0...5 intact, including the original practice page.
private enum TourPage: Int, CaseIterable, Identifiable {
    case intro = 0, model = 3, mode = 6, access = 1, shortcuts = 2, voice = 4, practice = 5
    var id: Int { rawValue }
    var index: Int { Self.allCases.firstIndex(of:self) ?? 0 }
    var label: String {
        switch self {
        case .intro: "Welcome"
        case .model: "Model"
        case .mode: "Work mode"
        case .access: "Permissions"
        case .shortcuts: "Shortcuts"
        case .voice: "Voice"
        case .practice: "Practice"
        }
    }
    var symbol: String {
        switch self {
        case .intro: "cloud.fill"
        case .model: "cpu"
        case .mode: "macwindow.on.rectangle"
        case .access: "hand.raised"
        case .shortcuts: "keyboard"
        case .voice: "waveform"
        case .practice: "play.circle"
        }
    }
    var title: String {
        switch self {
        case .intro: "Hi, I’m Cloudy."
        case .model: "Choose a model"
        case .mode: "Choose how to work"
        case .access: "Choose what to share"
        case .shortcuts: "Talk from any app"
        case .voice: "Set up voice"
        case .practice: "Give it a try"
        }
    }
    var subtitle: String {
        switch self {
        case .intro: "Ask a question, get a little guidance or let me work in another window while you keep typing."
        case .model: "This model plans your tasks. You’ll choose how Cloudy hears you and speaks later."
        case .mode: "These modes apply when you send a request. Dry run in Quick Controls only previews how Cloudy would handle it."
        case .access: "Choose a permission to review it in macOS. You can come back to any of these later."
        case .shortcuts: "Keep Cloudy open to use shortcuts from other apps. Change a shortcut here if another app uses it."
        case .voice: "You can always type. For voice input, allow microphone access and pick a device. Spoken replies are separate."
        case .practice: "These previews work without a microphone or model. In the offline example, click the cloud when it says “Reply ready”."
        }
    }
}

// Only the illustration uses a painted sky. Form controls keep the system palette.
private struct WelcomeSky: View {
    let large: Bool
    let moving: Bool
    let change: Int
    @Environment(\.colorScheme) private var scheme
    @State private var reaction = 0
    @State private var gaze = CGSize.zero

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let scale: CGFloat = min(large ? 2.15 : 1.4, size.height / 124, size.width / 140)
            ZStack {
                PaintedSky(night:scheme == .dark)
                ForEach(0..<2,id:\.self) { ring in
                    Circle().stroke(.white.opacity(ring == 0 ? 0.32 : 0.18),lineWidth:1)
                        .frame(width:CGFloat(113 + 38 * ring) * scale)
                        .offset(x:-gaze.width,y:-gaze.height)
                }
                Button { reaction += 1 } label: {
                    CloudCompanion(reaction:reaction,animated:moving)
                        .environment(\.colorScheme,.light)
                        .scaleEffect(scale)
                        .frame(width:122 * scale,height:96 * scale)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cloudy")
                .accessibilityHint("Show a new expression")
                .offset(moving ? gaze : .zero)
                .rotationEffect(.degrees(moving ? Double(gaze.width) * 0.32 : 0))
            }
            .frame(width:size.width,height:size.height)
            .clipped()
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if moving,case .active(let point) = phase {
                    gaze = CGSize(width:(point.x / max(1,size.width) - 0.5) * 20,
                                  height:(point.y / max(1,size.height) - 0.5) * 12)
                } else { gaze = .zero }
            }
            .animation(moving ? .smooth(duration:0.23) : nil,value:gaze)
            .onChange(of:change) { _,_ in if moving { reaction += 1 } }
        }
    }
}

struct Welcome: View {
    @Bindable var preferences: SettingsStore
    let helper: HelperSettings
    let shortcuts: ShortcutController
    let session: ComposerSession
    let finish: () -> Void
    @State private var page: TourPage
    @State private var sample = false
    @State private var voiceDemo = false
    @State private var forward = true
    @Namespace private var highlight
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var system

    init(preferences: SettingsStore, helper: HelperSettings, shortcuts: ShortcutController,
         session: ComposerSession, startAt: Int, finish: @escaping () -> Void) {
        self.preferences = preferences
        self.helper = helper
        self.shortcuts = shortcuts
        self.session = session
        self.finish = finish
        _page = State(initialValue:TourPage(rawValue:startAt) ?? .intro)
    }

    private var moving: Bool { !reduced && preferences.enabled("motionFX") }
    private var subtitle: String {
        if page == .model, session.hub?.profiles.entries.contains(.onDevice) == true {
            return "For local planning, we recommend Fully local → \(AgentProfile.onDevice.name). No account or API key needed."
        }
        return page.subtitle
    }
    private var scheme: ColorScheme { preferences.scheme ?? system }
    private var accent: Color { scheme == .dark ? Color(rgb:0xb6caff) : Color(rgb:0x4259b3) }
    private var opener: Chord? { shortcuts.active ? shortcuts.plan.open : nil }
    private var openerName: String {
        guard let opener else { return "Voice in the Assistant menu" }
        if opener.matches(.controlSpace) { return "Control Space" }
        if opener.matches(.alternateSpace) { return "Control Shift Space" }
        return opener.display
    }
    private var stopHint: String {
        let stop = shortcuts.active ? shortcuts.plan.stop.map { " or press \($0.display)" } ?? "" : ""
        return "Choose Cloudy → Stop\(stop) to stop all tasks. With Input Monitoring, you can also press Escape twice quickly from another app."
    }

    private func go(_ next: TourPage) {
        guard next != page else { return }
        forward = next.index > page.index
        voiceDemo = false
        withAnimation(moving ? .smooth(duration:0.26) : nil) { page = next }
    }
    private func advance() {
        let next = page.index + 1
        if next < TourPage.allCases.count { go(TourPage.allCases[next]) }
        else { finish() }
    }
    private func previewCursor() {
        session.currentMotion = preferences.value("motion")
        session.previewCursor()
    }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 840
            HStack(spacing:0) {
                if page != .intro && !compact {
                    navigation.frame(width:min(244,proxy.size.width * 0.235))
                    Divider()
                }
                VStack(spacing:0) {
                    if page == .intro {
                        introduction
                    } else {
                        header(compact:compact)
                        ScrollView {
                            VStack(alignment:.leading,spacing:16) {
                                Text(subtitle).font(.system(size:14))
                                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                                detail
                            }
                            .frame(maxWidth:684,alignment:.leading)
                            .padding(.horizontal,30).padding(.top,5).padding(.bottom,24)
                            .frame(maxWidth:.infinity)
                        }
                        .id(page)
                        .transition(moving ? .asymmetric(
                            insertion:.opacity.combined(with:.offset(x:forward ? 20 : -20,y:0)),
                            removal:.opacity) : .identity)
                        .clipped()
                    }
                    footer
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            .background(Color(nsColor:.windowBackgroundColor).ignoresSafeArea())
        }
        .frame(minWidth:720,idealWidth:900,minHeight:550,idealHeight:620)
        .environment(shortcuts)
        .environment(\.colorScheme,scheme)
        .preferredColorScheme(preferences.scheme)
        .sheet(isPresented:$sample) {
            WelcomeSample(moving:moving) { sample = false }
                .padding(32).foregroundStyle(.white)
                .background(CloudBackdrop().ignoresSafeArea())
                .environment(\.colorScheme,.dark)
        }
        .onReceive(NotificationCenter.default.publisher(for:.restartCloudyWelcome)) { notice in
            guard notice.object as? UUID == preferences.profile else {return}
            sample=false
            voiceDemo=false
            go(.intro)
        }
        .onChange(of:page) { _,next in
            UserDefaults.standard.set(next.rawValue,forKey:WelcomeProgress.key(for:preferences.profile))
        }
    }

    private var introduction: some View {
        VStack(spacing:0) {
            WelcomeSky(large:true,moving:moving,change:page.index)
                .frame(minHeight:160,maxHeight:340)
            VStack(spacing:14) {
                Text(page.title).font(.system(size:39,weight:.bold,design:.rounded))
                    .tracking(-1).accessibilityAddTraits(.isHeader)
                Text(page.subtitle).font(.system(size:16)).foregroundStyle(.secondary)
                    .frame(maxWidth:460).multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                HStack(spacing:12) {
                    exampleButton
                    Button(action:previewCursor) { Label("Try cursor",systemImage:"cursorarrow") }
                        .buttonStyle(SoftButton())
                }.padding(.top,5)
            }.padding(.horizontal,26).padding(.vertical,24)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }

    private var navigation: some View {
        VStack(spacing:0) {
            WelcomeSky(large:false,moving:moving,change:page.index)
                .frame(minHeight:142,maxHeight:244)
            VStack(spacing:5) {
                ForEach(TourPage.allCases) { item in
                    Button { go(item) } label: {
                        HStack(spacing:11) {
                            Image(systemName:item.symbol).frame(width:21)
                            Text(item.label)
                            Spacer(minLength:0)
                        }
                        .font(.system(size:14,weight:item == page ? .semibold : .medium,design:.rounded))
                        .foregroundStyle(item == page ? accent : Color.primary)
                        .padding(.horizontal,13).frame(height:36)
                        .background {
                            if item == page {
                                RoundedRectangle(cornerRadius:11,style:.continuous)
                                    .fill(accent.opacity(0.13)).matchedGeometryEffect(id:"page",in:highlight)
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(item == page ? .isSelected : [])
                        .accessibilityIdentifier("welcome.page.\(item.rawValue)")
                }
            }.padding(.horizontal,14).padding(.vertical,18)
            Spacer(minLength:0)
        }.background(Color.primary.opacity(0.025))
    }

    private func header(compact:Bool) -> some View {
        VStack(alignment:.leading,spacing:9) {
            let position="Step \(page.index+1) of \(TourPage.allCases.count)"
            if compact {
                Menu {
                    ForEach(TourPage.allCases) { item in
                        Button { go(item) } label: { Label(item.label,systemImage:item.symbol) }
                    }
                } label: { Text(position) }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Jump to a step")
            } else {
                Text(position).font(.callout.weight(.semibold)).foregroundStyle(accent)
            }
            Text(page.title).font(.system(size:27,weight:.bold,design:.rounded))
                .tracking(-0.5).accessibilityAddTraits(.isHeader)
        }.frame(maxWidth:684,alignment:.leading)
            .padding(.horizontal,30).padding(.top,compact ? 32 : 22).padding(.bottom,6)
            .frame(maxWidth:.infinity)
    }

    private var footer: some View {
        VStack(spacing:0) {
            Divider()
            HStack(spacing:14) {
                if page != .intro {
                    Button { if page.index > 0 { go(TourPage.allCases[page.index-1]) } } label: {
                        Label("Back",systemImage:"chevron.left")
                    }.buttonStyle(SoftButton()).keyboardShortcut("[",modifiers:.command).help("Back (⌘[)")
                }
                if page != .practice {
                    Button("Skip setup",action:finish).buttonStyle(.link)
                        .accessibilityHint("Open the composer now")
                }
                Spacer()
                Button(action:advance) {
                    HStack(spacing:9) {
                        Text(page == .intro ? "Get started" : page == .practice ? "Open composer" : "Continue")
                        Image(systemName:page == .practice ? "arrow.up.right" : "arrow.right")
                    }.padding(.horizontal,9).frame(height:39)
                }.buttonStyle(SoftButton(primary:true)).keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("welcome.continue")
            }.padding(.horizontal,30).padding(.vertical,15)
        }
    }

    private func card<Content:View>(@ViewBuilder content:()->Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:19,style:.continuous)
        return VStack(alignment:.leading,spacing:14,content:content)
            .frame(maxWidth:.infinity,alignment:.leading)
            .padding(19)
            .background(Color(nsColor:.controlBackgroundColor),in:shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.09)).allowsHitTesting(false))
            .foregroundStyle(.primary)
    }

    @ViewBuilder private var detail: some View {
        switch page {
        case .intro: EmptyView()
        case .model:
            // SetupProviderView owns the project installer, its status and all key fields.
            card { SetupProviderView(session:session,store:preferences) }
            if session.hub?.profiles.selected?.runtime?.installing == true {
                Text("You can continue setup during the download.").font(.callout).foregroundStyle(.secondary)
            }
        case .mode:
            card { SetupModeView(session:session,store:preferences) }
        case .access:
            card {
                ForEach([Capability.screen,.accessibility,.posting,.monitoring],id:\.self) { capability in
                    if capability != .screen { Divider() }
                    permission(capability)
                }
            }
            .onAppear {
                for item in Capability.allCases where item != .microphone {
                    _ = session.access.inspect(item)
                }
            }
            Button("Review all permissions",action:session.permissions).buttonStyle(SoftButton())
        case .shortcuts:
            card {
                shortcutGuide
                Divider()
                QuickShortcut(store:preferences)
                ShortcutRow(id:"stopKey")
            }
            card {
                HelperSetup(model:helper,shortcuts:shortcuts)
                if helper.status == .enabled { ShortcutRow(id:"retainShortcut") }
            }
        case .voice:
            card {
                permission(.microphone)
                Divider()
                HStack {
                    Text("Input device").font(.body.weight(.medium))
                    Spacer()
                    MicChooser().frame(maxWidth:245)
                }
            }.onAppear { _ = session.access.inspect(.microphone) }
            SetupVoiceView(session:session,store:preferences)
                .frame(maxWidth:.infinity,alignment:.leading)
            Button { go(.shortcuts) } label: {
                Label(opener == nil ? "Set up a voice shortcut" : "Hold \(openerName) to talk · Change shortcut",
                      systemImage:"keyboard")
            }.buttonStyle(.link)
        case .practice:
            card {
                HStack {
                    Label("Offline example",systemImage:"text.bubble").font(.headline)
                    Spacer()
                    exampleButton
                }
                Divider()
                HStack {
                    Label("Listening sound and meter",systemImage:"waveform").font(.headline)
                    Spacer()
                    previewMeter
                    Button(voiceDemo ? "Stop preview" : "Play preview") {
                        voiceDemo.toggle()
                        LocalMedia.shared.cue(starting:voiceDemo)
                    }.buttonStyle(SoftButton())
                }
                Divider()
                HStack {
                    Label("Pointer speed",systemImage:"cursorarrow").font(.headline)
                    Spacer()
                    Button("Preview cursor",action:previewCursor).buttonStyle(SoftButton())
                }
                PearlSegment(items:["Deliberate","Balanced","Instant"],value:Binding(
                    get:{preferences.value("motion")},set:{_ = preferences.set("motion",$0)}),
                    available:{ _ in true }).frame(maxWidth:360).accessibilityLabel("Pointer speed")
            }
            card {
                firstRequest
                Text("Stop tasks with Cloudy → Stop. Reopen this tour from Cloudy → Welcome and practice…")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private var firstRequest: some View {
        let mode = SetupModeView.Mode(rawValue:preferences.value("workMode")) ?? .foreground
        let example = mode.practice(pinned:session.hub?.pinned != nil)
        return VStack(alignment:.leading,spacing:6) {
            Text("Try “\(example.request)”")
                .font(.headline).fixedSize(horizontal:false,vertical:true)
            Text(example.context)
            Text("Click the menu bar cloud for **Quick Controls**. Type the request and choose **Dry run** to preview it locally without sending or acting.")
            Text("Press **Return** in Quick Controls or the composer only when you’re ready to send.")
        }
        .fixedSize(horizontal:false,vertical:true)
    }

    private func permission(_ capability:Capability) -> some View {
        let state=session.access.states[capability] ?? .unknown
        return HStack(spacing:12) {
            Image(systemName:capability.symbol)
                .font(.system(size:16,weight:.medium)).foregroundStyle(accent)
                .frame(width:34,height:34).background(accent.opacity(0.1),in:Circle())
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                Text(capability.title).font(.body.weight(.semibold))
                Text(capability.purpose).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:6)
            Button {
                if session.access.awaitingRestart { session.permissions() }
                else if capability == .microphone { session.microphoneAccess() }
                else { session.fixPermission(capability) }
            } label: {
                if state == .authorized { Label("Allowed",systemImage:"checkmark") }
                else { Text("Review") }
            }
            .buttonStyle(SoftButton()).disabled(session.access.busy != nil)
            .accessibilityLabel("Review \(capability.title)").accessibilityValue(state.title)
        }
    }

    private var shortcutGuide: some View {
        VStack(alignment:.leading,spacing:13) {
            if let opener {
                keyTip(opener.display,"Tap \(openerName) to type. Hold it to talk, wait for the mic indicator, then speak and release to send.")
                if opener.matches(.alternateSpace) {
                    Text("Control Shift Space is active instead of Control Space.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                keyTip("Voice","Choose Assistant → Voice. If Control Space is busy, try Control Shift Space or record another shortcut.")
            }
            keyTip("Esc  Esc",stopHint)
        }
    }

    private func keyTip(_ key:String,_ note:String) -> some View {
        HStack(spacing:14) {
            Text(key).font(.system(size:13,weight:.semibold,design:.rounded))
                .padding(.horizontal,10).frame(minWidth:84,minHeight:32)
                .background(Color.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:8))
                .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(Color.primary.opacity(0.14)))
                .accessibilityHidden(true)
            Text(note).font(.body).fixedSize(horizontal:false,vertical:true)
        }
    }

    private var exampleButton: some View {
        Button { sample = true } label: { Label("Try an example",systemImage:"play.fill") }
            .buttonStyle(SoftButton())
    }

    private var previewMeter: some View {
        TimelineView(.animation(minimumInterval:1/24,paused:!moving || !voiceDemo)) { clock in
            let t = clock.date.timeIntervalSinceReferenceDate
            HStack(spacing:3) {
                ForEach(0..<9,id:\.self) { i in
                    let level = voiceDemo && moving ? 0.5 + 0.5 * sin(t * 9 + Double(i) * 1.4) : 0.35
                    let barHeight = CGFloat(4 + level * Double(20 - abs(i-4)*4))
                    Capsule().fill(voiceDemo ? accent : Color.secondary.opacity(0.5))
                        .frame(width:3,height:barHeight)
                }
            }
        }.frame(width:58,height:28).accessibilityHidden(true)
    }
}

/// A fixed, clearly labelled offline exercise with no connection to the
/// user's draft, vault, input devices or remote services.
private struct WelcomeSample: View {
    let moving:Bool
    let done:()->Void
    @State private var stage = 0
    @State private var run = 0
    @State private var issue = false
    private let question = "What’s 18% of 250?"
    private var subject:String {
        switch stage {
        case 0: "Start with a question"
        case 1: "The bar folds away"
        case 2 where issue: "Your question stays on your Mac"
        case 2: "The cloud has a reply"
        default: "18% of 250 is 45."
        }
    }
    private var instruction:String {
        switch stage {
        case 0: "Type in the bar, then press Return. This example runs by itself."
        case 1: "Hover over the cloud for progress. Stop ends the request."
        case 2 where issue: "Choose the warning to review your draft. Nothing retries automatically."
        case 2: "Click the cloud to read the answer."
        default: "In the app, press Escape to dismiss the reply."
        }
    }
    var body:some View {
        VStack(spacing:17) {
            Text("Offline example").font(.system(size:13,weight:.semibold,design:.rounded))
                .padding(.horizontal,14).padding(.vertical,6).background(.white.opacity(0.13),in:Capsule())
            ZStack {
                if stage == 0 {
                    HStack {
                        Text(question).font(.system(size:14,weight:.medium,design:.rounded))
                        Spacer()
                        Image(systemName:"arrow.up.circle.fill").font(.system(size:21))
                    }.padding(.horizontal,14).frame(width:238,height:38).modifier(Plate(radius:19,focused:true))
                        .transition(.opacity.combined(with:.scale(scale:0.55)))
                } else if stage < 3 {
                    CloudActivity(title:stage == 1 ? "Preparing a reply" : issue ? "You’re offline" : "Reply ready",
                        recording:false,complete:stage == 2,level:0,motion:moving,
                        expand:{ if stage == 2 && !issue { stage = 3 } else { run += 1 } },
                        stop:done,issue:issue && stage == 2)
                        .transition(.opacity.combined(with:.scale(scale:0.89)))
                } else {
                    AssistantMark().frame(width:88,height:88)
                }
            }.frame(width:320,height:115)
            Text(subject).font(.system(size:28,weight:.semibold,design:.rounded))
            Text(instruction).font(.system(size:15)).foregroundStyle(.white.opacity(0.87))
                .multilineTextAlignment(.center).frame(width:420,height:45)
            HStack {
                Button("Back",action:done).keyboardShortcut(.cancelAction)
                Button("Replay") { issue = false; run += 1 }
                Button("Simulate offline") { issue = true; run += 1 }
            }.buttonStyle(SoftButton())
        }
        .animation(moving ? .smooth(duration:0.24) : nil,value:stage)
        .task(id:run) {
            stage = 0
            do {
                try await Task.sleep(for:.milliseconds(1800))
                stage = 1
                try await Task.sleep(for:.milliseconds(3400))
                stage = 2
            } catch { return }
        }
    }
}
