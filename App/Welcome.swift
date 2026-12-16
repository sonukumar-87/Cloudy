import AssistantCore
import AssistantSystem
import ServiceManagement
import SwiftUI

/// Optional offline walkthrough. Nothing in this view reads the desktop or submits input.
private struct Sky: View {
    var body: some View {
        ZStack {
            LinearGradient(stops: [
                .init(color:Color(red:0.035,green:0.051,blue:0.17),location:0),
                .init(color:Color(red:0.12,green:0.18,blue:0.39),location:0.32),
                .init(color:Color(red:0.32,green:0.29,blue:0.57),location:0.59),
                .init(color:Color(red:0.72,green:0.52,blue:0.65),location:0.87),
                .init(color:Color(red:1,green:0.79,blue:0.61),location:1)
            ], startPoint:.top, endPoint:.bottom)
            RadialGradient(colors:[Color(red:1,green:0.87,blue:0.48).opacity(0.9), .clear],
                           center:UnitPoint(x:0.76,y:1.14), startRadius:0,endRadius:345)
            RadialGradient(colors:[Color(red:0.38,green:0.53,blue:0.95).opacity(0.62), .clear],
                           center:UnitPoint(x:0.1,y:0.78),startRadius:0,endRadius:430)
        }
        .ignoresSafeArea()
    }
}

struct Welcome: View {
    @Bindable var preferences: SettingsStore
    let helper: HelperSettings
    let shortcuts: ShortcutController
    let session: ComposerSession
    let finish: () -> Void
    @State private var appeared = false
    @State private var step: Int
    @State private var voiceDemo = false
    @State private var sample = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    init(preferences: SettingsStore, helper: HelperSettings, shortcuts: ShortcutController,
         session: ComposerSession, startAt: Int, finish: @escaping () -> Void) {
        self.preferences = preferences
        self.helper = helper
        self.shortcuts = shortcuts
        self.session = session
        self.finish = finish
        _step = State(initialValue: min(5,max(0,startAt)))
    }
    private var pageTitle: String {
        ["Cloudy","Choose what to share","Open from anywhere","Connect your model","Speak or type","Try it offline"][step]
    }
    private func advance() {
        if step == 5 { finish() } else { step += 1 }
    }
    var body: some View {
        ZStack {
            Sky()
            VStack(spacing: 0) {
                HStack {
                    if step > 0 {
                        Button { step -= 1 } label: { Image(systemName: "chevron.left").frame(width:22,height:24) }
                            .buttonStyle(SoftButton()).accessibilityLabel("Back")
                    }
                    Spacer()
                    if step < 5 { Button("Open composer",action: finish).buttonStyle(SoftButton())
                        .font(.system(size:13,weight:.medium)).foregroundStyle(.white.opacity(0.9)) }
                }.frame(height:38).padding(.horizontal,32).padding(.top,22)
                Spacer(minLength:8)
                if sample {
                    WelcomeSample(moving:!reduced && preferences.enabled("motionFX")) { sample = false }
                        .transition(.opacity)
                } else if step == 0 {
                    intro.transition(.opacity)
                } else {
                    VStack(spacing:18) {
                        Text(pageTitle).font(.system(size:28,weight:.semibold))
                        detail
                    }.frame(maxWidth:650).id(step).transition(.opacity)
                }
                Spacer(minLength:12)
                HStack(spacing:7) {
                    ForEach(0..<6,id:\.self) { i in
                        Capsule().fill(.white.opacity(i == step ? 1 : 0.41))
                            .frame(width:i == step ? 17 : 5,height:5)
                    }
                }.accessibilityHidden(true)
                .padding(.bottom,18)
                Button { sample = false; advance() } label: {
                    Text(step == 0 ? "Get started" : step == 5 ? "Open composer" : "Continue")
                        .font(.system(size:15,weight:.semibold))
                        .foregroundStyle(Color(red:0.07,green:0.1,blue:0.22))
                        .frame(width:134,height:42)
                }.buttonStyle(SoftButton(primary:true))
                .opacity(0.92).keyboardShortcut(.defaultAction)
                .padding(.bottom,42)
            }
            .foregroundStyle(.white)
            .opacity(appeared ? 1 : 0)
            .animation(reduced ? nil : .easeInOut(duration:0.2),value:step)
        }
        .buttonBorderShape(.capsule)
        .preferredColorScheme(.dark).environment(\.colorScheme,.dark)
        .frame(minWidth:720,minHeight:550)
        .environment(shortcuts)
        .onAppear { withAnimation(reduced ? nil : .easeOut(duration:0.24)) { appeared = true } }
        .onChange(of: step) { _, page in
            voiceDemo = false
            UserDefaults.standard.set(page, forKey:"tour.cloud.page.v2." + preferences.profile.uuidString)
        }
    }

    private var intro: some View {
        VStack(spacing:0) {
            TimelineView(.everyMinute) { moment in
                let night = SkyLayout.night(at:moment.date)
                let moves = !reduced && preferences.enabled("motionFX")
                AssistantMark(night:night)
                    .frame(width:158,height:158)
                    .id(night).transition(.opacity)
                    .accessibilityLabel(night ? "Sleeping moon" : "Smiling cloud")
                    .offset(y:moves && appeared ? -5 : 2)
                    .rotationEffect(.degrees(moves && appeared ? -2.5 : 0))
                    .animation(moves ? .easeInOut(duration:2.25).repeatForever(autoreverses:true) : nil,value:appeared)
                    .animation(moves ? .easeInOut(duration:0.55) : nil,value:night)
            }.frame(width:180,height:160)
            Text(pageTitle).font(.system(size:40,weight:.semibold,design:.rounded)).tracking(-0.9)
                .padding(.top,15)
            Text("Ask a question, draft a message or summarize text without leaving your app.")
                .font(.system(size:17)).foregroundStyle(.white.opacity(0.9)).padding(.top,10)
                .multilineTextAlignment(.center).frame(maxWidth:465)
            Text("Set up your shortcut and mic. Use OpenAI here, choose another model in Agents, or try an offline example.")
                .font(.system(size:13)).foregroundStyle(.white.opacity(0.82)).padding(.top,9)
            HStack(spacing:14) {
                Button { withAnimation(reduced ? nil : .easeOut(duration:0.2)) { sample = true } } label: {
                    Label("Try an example",systemImage:"cloud.fill").padding(.horizontal,8).frame(height:28)
                }.buttonStyle(SoftButton())
                Button { session.currentMotion = preferences.value("motion"); session.previewCursor() } label: {
                    Label("Try cursor",systemImage:"cursorarrow").padding(.horizontal,10).frame(height:28)
                }.buttonStyle(SoftButton())
            }.padding(.top,30)
        }
    }
    @ViewBuilder private var detail: some View {
        switch step {
        case 1:
            Text("Your desktop model receives a fresh screen and focused window text at each step. Click or type to pause foreground control. The Stop shortcut ends all tasks.")
                .multilineTextAlignment(.center).frame(maxWidth:425)
            Button("Review permissions",action:session.permissions).buttonStyle(SoftButton())
        case 2:
            Image(systemName:"keyboard").font(.system(size:54,weight:.light)).accessibilityHidden(true)
            VStack {
                HelperSetup(model:helper,shortcuts:shortcuts)
                if helper.status == .enabled {
                    ShortcutRow(id:"openKey")
                } else {
                    QuickShortcut(store:preferences)
                }
                if let notice = shortcuts.notice, shortcuts.noticeTarget == .stop {
                    Text(notice).font(.caption)
                }
            }.padding(18).modifier(Plate(radius:22))
            VStack(spacing:5) {
                Text("Your shortcut works in any app. The helper can also reopen it after you quit.")
                Text("Change it in Settings → General → Open assistant.")
                    .foregroundStyle(.white.opacity(0.8))
            }.multilineTextAlignment(.center)
        case 3:
            Text("Your key stays in this Mac’s Keychain. You can continue offline.")
            KeyPane(profile:preferences.profile,model:preferences.value("agent"))
                .padding(24).modifier(Plate(radius:22))
        case 4:
            Image(systemName:"mic").font(.system(size:42,weight:.light))
            VStack(spacing:12) {
                Text("Try “Open Photo Booth” or “Draw a star”. Cloudy checks the display as it works. Keep private windows out of sight.")
                Text("Tap the mic. When the meter appears, speak naturally. Mac dictation turns speech into text. Your chosen model receives requests and screen context for desktop tasks. Say “stop” to cancel or “stop listening” to end voice.")
                Text("Escape stops recording. Press it twice quickly to stop a task. When idle, press Escape to hide the composer. If a result is open, Escape clears it first.")
            }.multilineTextAlignment(.center).frame(maxWidth:440)
            Button("Review microphone access",action:session.microphoneAccess).buttonStyle(SoftButton())
        default:
            Text("Preview the movement and sounds without using the microphone or sending anything.")
                .multilineTextAlignment(.center).frame(maxWidth:440)
            TimelineView(.animation(minimumInterval:1/30,paused:reduced || !voiceDemo)) { clock in
                let t = clock.date.timeIntervalSinceReferenceDate
                VStack(spacing:-6) {
                    AssistantMark(night:SkyLayout.night(at:clock.date))
                        .frame(width:78,height:78).zIndex(1)
                        .scaleEffect(voiceDemo && !reduced ? 1 + 0.035*sin(t*6) : 1)
                    HStack(spacing:8) {
                        Text(voiceDemo ? "Voice preview" : "Ready")
                        Button {
                            voiceDemo.toggle()
                            LocalMedia.shared.cue(starting:voiceDemo)
                        } label: {
                            Image(systemName:voiceDemo ? "stop.circle.fill" : "play.circle.fill").font(.system(size:22))
                        }.buttonStyle(.plain).accessibilityLabel(voiceDemo ? "Stop preview" : "Start preview")
                    }.padding(.horizontal,14).frame(height:36).modifier(Plate(radius:18))
                }
            }.frame(height:125)
            PearlSegment(items:["Deliberate","Balanced","Instant"],value:Binding(
                get:{preferences.value("motion")},set:{preferences.set("motion",$0)}),
                available:{ _ in true }).frame(width:320).accessibilityLabel("Pointer speed")
            Button("Preview cursor") { session.currentMotion = preferences.value("motion"); session.previewCursor() }
                .buttonStyle(SoftButton())
        }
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
                Button("Back",action:done)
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
