import AppKit
import SwiftUI
import AssistantControl
import AssistantCore
import AssistantShortcutKit

/// Explicit drafts stay in this process. A recall restores text for review.
/// It never replays input, inherits a window, or starts a model on its own.
struct QuickDrafts {
    struct Item:Identifiable,Equatable {
        let id=UUID()
        let text:String
    }
    enum Result:Equatable {case saved,alreadySaved,full,invalid,unavailable}
    static let limit=6
    private var scope:UUID?
    private var items=[Item]()

    func entries(for scope:UUID)->[Item] {self.scope==scope ? items:[]}
    mutating func add(_ raw:String,for scope:UUID)->Result {
        guard !raw.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              raw.count<=4096,raw.utf8.count<=16384,!raw.utf8.contains(0),
              LogRedactor.clean(raw)==raw else {return .invalid}
        if self.scope != scope {items.removeAll();self.scope=scope}
        guard !items.contains(where:{$0.text==raw}) else {return .alreadySaved}
        guard items.count<Self.limit else {return .full}
        items.insert(.init(text:raw),at:0)
        return .saved
    }
    mutating func remove(_ id:UUID,for scope:UUID) {
        guard self.scope==scope else {return}
        items.removeAll{$0.id==id}
    }
}

/// The menu and the setup screen use the same persisted modes and session-only pin.
@MainActor struct QuickDestination {
    let store: SettingsStore
    let session: ComposerSession
    var hub:AgentHub? {
        guard let hub=session.hub,hub.owner==store.profile else {return nil}
        return hub
    }
    var available:Bool {
        session.mayChangeDestination && (session.hub == nil || hub?.running == 0)
    }
    var canPick:Bool { available && hub?.running==0 }

    struct PaceTarget:Hashable {
        let hub:ObjectIdentifier
        let job:UUID
        let revision:Int
    }

    // Count every live row, including paused jobs and MCP clients, before
    // checking eligibility. Voice can steer the newest of several jobs.
    static func paceJob(in tasks:[WindowAgent])->WindowAgent? {
        let active=tasks.filter(\.active)
        guard active.count==1,let job=active.first,!job.external,!job.paused else {return nil}
        return job
    }

    var paceTarget:PaceTarget? {
        guard let hub,hub.store.profile==hub.owner,let job=Self.paceJob(in:hub.tasks),
              hub.permits(job.target),hub.pinned==nil || hub.pinned==job.target,
              !session.agentActive,session.pausedRequest==nil,session.reviewPill==nil,
              !session.checkingMicrophone,!session.preparingVoice,!session.switchingInput,
              session.followUpMic==nil,session.heldSpeechID==nil,
              session.mayChangeDestination || (hub.pinnedTask===job && session.mayChangeVoiceInput) ||
                  (session.mode == .recording && session.autoAsk)
        else {return nil}
        return PaceTarget(hub:ObjectIdentifier(hub),job:job.id,revision:job.revision)
    }

    func setPace(_ value:TaskPace,for target:PaceTarget)->Bool {
        guard paceTarget==target,let job=hub?.tasks.first(where:{$0.id==target.job}) else {return false}
        job.setPace(value)
        return job.pace==value
    }

    @discardableResult func choose(_ name:String)->Bool {
        guard available,name != "Private" || canPick,
              ["Foreground","Background","Guide","Private"].contains(name) else {return false}
        guard store.value("workMode") != name else {return true}
        guard store.set("workMode",name) else {return false}
        hub?.pinned=nil
        session.resetDestination()
        return true
    }
    var canType:Bool {
        session.mayChangeVoiceInput && !session.agentActive && session.pausedRequest==nil &&
        session.reviewPill==nil && (session.hub==nil || hub != nil)
    }
    private var draftScope:UUID {hub?.route.context ?? store.profile}
    var saved:[QuickDrafts.Item] {
        guard canType else {return []}
        return session.quickDrafts.entries(for:draftScope)
    }
    @discardableResult func pinDraft()->QuickDrafts.Result {
        guard canType else {return .unavailable}
        return session.quickDrafts.add(session.draft,for:draftScope)
    }
    @discardableResult func recall(_ id:UUID)->Bool {
        guard canType,session.draft.isEmpty,let value=saved.first(where:{$0.id==id}) else {return false}
        session.draft=value.text
        return true
    }
    func unpin(_ id:UUID) {
        guard canType else {return}
        session.quickDrafts.remove(id,for:draftScope)
    }
    var dictating:Bool {session.mode == .recording && !session.autoAsk && !session.recordingHostedRequest}
    var voiceOn:Bool {
        session.autoAsk || session.preparingVoice || session.mode == .recording || session.followUpMic != nil
    }
    var canToggle:Bool {
        guard session.followUpMic==nil,!dictating else {return false}
        return voiceOn || (canType && session.canAsk && readyTarget)
    }
    func setSpokenReplies(_ enabled:Bool) {
        // The menu can stay open while settings change. Only Voice setup can confirm a paid voice.
        if enabled {
            guard session.mayChangeVoiceInput,
                  ReplyActivation.choice(enabling:true,store:store,session:session) == .system else {return}
        }
        if store.set("spokenStatus",enabled ? "1":"0"),!enabled {session.stopVoiceReply()}
    }
    var readyTarget:Bool {store.value("workMode") != "Private" || hub?.pinned != nil}
    var speechName:String {
        if session.followUpMic != nil {return "Hold to speak · Release to finish"}
        if dictating {return "Dictation · Transcribe with OpenAI"}
        if session.autoAsk {return session.recognitionTitle}
        if session.usesLiveAPI(store) {return "GPT Live · OpenAI API"}
        if session.usesHostedVoice(store) {return "OpenAI · audio clip"}
        let installed=SpeechInstallation.shared.installed
        let chosen=UserDefaults.standard.string(forKey:LocalSpeechEngine.key) ?? ""
        return Self.localSpeechName(chosen,locale:LiveSpeechLocale.preferred(),installed:installed)
    }
    static func localSpeechName(_ chosen:String,locale:Locale,installed:Bool)->String {
        guard LocalSpeechEngine.resolved(chosen,locale:locale,installed:installed) == .parakeet else {
            return "Apple Speech · On this Mac"
        }
        return installed ? "Parakeet · On this Mac" : "Parakeet missing · Open Voice"
    }
    var status:String {
        if session.checkingMicrophone {return "Voice check"}
        if session.preparingVoice {return "Starting mic"}
        if session.autoAsk,session.listeningStatus.hasPrefix("No mic signal") {return "No mic signal"}
        if session.followUpMic != nil {return "Follow-up"}
        if dictating {return "Dictating"}
        if session.pausedRequest != nil {return "Paused"}
        if session.agentActive {return "Working"}
        if session.autoAsk {return session.listeningStatus}
        if session.recordingHostedRequest {return "Recording"}
        if session.busy {return "Busy"}
        let n=hub?.running ?? 0
        return n>0 ? "\(n) active":"Ready"
    }
    var disclosure:String {
        guard let hub else {return "Planner unavailable"}
        let profile=hub.profiles.selected
        if hub.profiles.localOnly {
            return profile?.runsLocally == true ? "Local only · \(hub.selectedName)" : "Local only · Choose a local planner"
        }
        let sendsAudio=dictating || session.usesHostedVoice(store) || session.usesLiveAPI(store)
        let replies=store.enabled("spokenStatus") && session.usesReplyAPI(store)
        let audio=(sendsAudio ? " · Audio to OpenAI":"")+(replies ? " · Reply text to OpenAI":"")
        if profile?.runsLocally == true {return hub.selectedName+audio}
        let target:String
        if profile == .codex {target="ChatGPT via Codex"}
        else if let profile,(try? CompatibleEndpoint(baseURL:profile.baseURL).isOpenRouter) == true {
            target="OpenRouter and its provider"
        } else {target=hub.selectedName}
        return (profile?.vision == false ? "App text may go to ":"Screen and app text may go to ")+target+audio
    }
    static func preview(_ raw:String,mode:String,pinned:Bool=false)->String {
        let request=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !request.isEmpty else {return "Type a request to preview it."}
        if pinned {return "Route this to the pinned window only. The window planner may receive the request."}
        if mode=="Guide" {return "Guide would explain the next step. You control the app."}
        if mode=="Private" {return "Only the window you select would be available to the planner."}
        if mode=="Background" {return "Look for a supported window and work there while you keep control."}
        if let command=InstantCommand.parse(request) {return RecentAction.instant(command).rawValue+" · Try a local action first."}
        if let action=RecentAction.goal(request) {return action.rawValue+" · Check the current app first."}
        if NativeShortcut.words(request).map(LocalDesktopPrompt.groundedExplanation)==true {
            return "Read the current screen and explain the item without changing it."
        }
        return "The planner would inspect the current app to work out the steps."
    }
}

@MainActor struct QuickControls:View {
    enum Action {case text,voice,show,settings,agents,history,check,permissions,welcome,quit}
    let session:ComposerSession
    let store:SettingsStore
    let shortcut:String?
    let height:CGFloat
    let send:(Action)->Void
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.colorScheme) private var scheme
    @Namespace private var selection
    @State private var hover:String?
    @State private var expanded=false
    @State private var picking=false
    @State private var problem=false
    @State private var preview=false
    @State private var savedOpen=false
    @State private var shelfHint:String?
    @State private var stalePace:QuickDestination.PaceTarget?
    @FocusState private var typing:Bool
    private var controls:QuickDestination {.init(store:store,session:session)}
    private var mode:String {store.value("workMode")}
    private var tint:Color {scheme == .dark ? Color(red:0.72,green:0.75,blue:1):Color(red:0.31,green:0.31,blue:0.73)}
    private var motion:Animation? {reduce || !store.enabled("motionFX") ? nil:.easeInOut(duration:0.17)}
    private var canSend:Bool {
        controls.canType && controls.readyTarget && !session.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }
    private var status:String {controls.status}
    var body:some View {
        VStack(spacing:0) {
            header.padding(.horizontal,16).padding(.vertical,12)
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    VStack(alignment:.leading,spacing:8) {ask}
                    modes
                    Label(controls.disclosure,systemImage:"shield.lefthalf.filled").font(.caption)
                        .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    jobs
                    Divider()
                    history
                }.padding(.horizontal,16).padding(.bottom,14)
            }
            Divider()
            footer.padding(.horizontal,16).padding(.vertical,11)
        }
        .frame(width:374,height:height)
        .background(alignment:.top) {
            LinearGradient(colors:[tint.opacity(0.22),Color.cyan.opacity(0.07),.clear],
                           startPoint:.top,endPoint:.bottom).frame(height:202)
        }
        .tint(tint)
        .onChange(of:session.draft.isEmpty) { _,empty in if empty {preview=false} }
        .onChange(of:session.busy) { _,busy in if busy {preview=false;savedOpen=false} }
        .onChange(of:session.draft) { _,_ in shelfHint=nil }
        .onChange(of:controls.canType) { _,ok in if !ok {savedOpen=false;shelfHint=nil} }
        .onChange(of:controls.canPick) { _,ok in if !ok {picking=false} }
        .onChange(of:mode) { _,_ in picking=false;problem=false }
        .onAppear {typing=controls.canType;SpeechInstallation.shared.refresh()}
    }
    private var header:some View {
        HStack(spacing:8) {
            let hour=Calendar.current.component(.hour,from:Date())
            AssistantMark(night:hour<6 || hour>=19).frame(width:46,height:46)
            VStack(alignment:.leading,spacing:3) {
                HStack(spacing:6) {
                    Text("Cloudy").font(.system(size:18,weight:.semibold,design:.rounded))
                    Circle().fill(controls.voiceOn ? Color.orange:tint).frame(width:5,height:5)
                    Text(status).font(.caption.weight(.medium)).lineLimit(1).contentTransition(.opacity)
                }
                Text(controls.speechName).foregroundStyle(.secondary).font(.caption).lineLimit(1).minimumScaleFactor(0.85)
            }
            Spacer(minLength:0)
            microphone
            Button {send(.settings)} label:{Image(systemName:"gearshape").frame(width:24,height:24)}
                .buttonStyle(.plain).help("Settings").accessibilityLabel("Settings")
        }
    }
    @ViewBuilder private var ask:some View {
        @Bindable var input=session
        HStack(spacing:8) {
            if controls.canType {
                Button {
                    withAnimation(motion) {savedOpen.toggle();shelfHint=nil}
                } label:{
                    Image(systemName:controls.saved.isEmpty ? "bookmark":"bookmark.fill")
                        .frame(width:21,height:26).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(savedOpen || !controls.saved.isEmpty ? tint:Color.secondary)
                .accessibilityIdentifier("quick.saved")
                .accessibilityLabel(savedOpen ? "Hide saved requests":"Save or reuse a request")
                .help("Save or reuse a request until you quit Cloudy")
                TextField("Ask Cloudy to do something",text:$input.draft)
                    .textFieldStyle(.plain).focused($typing)
                    .onSubmit {if canSend {send(.text)}}
                    .accessibilityIdentifier("quick.request")
                Button {send(.text)} label:{Image(systemName:"arrow.up.circle.fill").font(.title2)}
                    .buttonStyle(.plain).foregroundStyle(canSend ? tint:Color.secondary)
                    .disabled(!canSend).accessibilityLabel("Send request")
            } else {
                Text(session.liveText.isEmpty ? status:session.liveText)
                    .lineLimit(1).truncationMode(.head).frame(maxWidth:.infinity,alignment:.leading)
                if session.agentActive || session.pausedRequest != nil {
                    Button(session.agentActive ? "Pause":"Resume") {
                        if session.agentActive {session.pauseControl()} else {session.resumeControl(store)}
                    }.controlSize(.small)
                }
                if controls.dictating || session.recordingHostedRequest {
                    Button(controls.dictating ? "Transcribe":"Send audio") {
                        if controls.dictating {session.finishVoice(store)}
                        else if session.recordingHostedRequest {session.stopVoiceRecording(store)}
                    }.controlSize(.small)
                    Button("Discard"){session.stop()}.controlSize(.small)
                } else if session.busy || controls.voiceOn || session.pausedRequest != nil {
                    Button("Stop"){session.stop()}.controlSize(.small)
                }
            }
        }
        .padding(.horizontal,11).frame(height:40)
        .background(.background.opacity(0.7),in:RoundedRectangle(cornerRadius:13))
        .overlay(RoundedRectangle(cornerRadius:13).stroke(typing ? tint.opacity(0.72):Color.secondary.opacity(0.18),lineWidth:1))
        HStack {
            Text(!session.draft.isEmpty && controls.canType ? "Clear the draft to use voice" :
                    shortcut.map{"Hold \($0) to talk"} ?? "Use the microphone to talk")
                .lineLimit(1).minimumScaleFactor(0.85)
            Spacer()
            Button(preview ? "Hide preview":"Dry run") {withAnimation(motion){preview.toggle()}}
                .buttonStyle(.link).disabled(!controls.canType || session.draft.isEmpty)
                .help("Preview the route locally without sending or acting")
        }.font(.caption).foregroundStyle(.secondary)
        if savedOpen,controls.canType {savedRequests}
        if preview,controls.canType,!session.draft.isEmpty {
            Text(QuickDestination.preview(session.draft,mode:mode,pinned:controls.hub?.pinned != nil)+" Nothing sent or run.")
                .font(.callout).fixedSize(horizontal:false,vertical:true)
                .padding(9).frame(maxWidth:.infinity,alignment:.leading)
                .background(tint.opacity(0.10),in:RoundedRectangle(cornerRadius:10))
        }
    }

    private var savedRequests:some View {
        let items=controls.saved
        return VStack(alignment:.leading,spacing:7) {
            HStack(spacing:6) {
                Text("Saved until quit").font(.callout.weight(.semibold))
                Text("\(items.count)/\(QuickDrafts.limit)").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Pin draft") {
                    withAnimation(motion) {
                        switch controls.pinDraft() {
                        case .saved:shelfHint="Pinned. Your draft is unchanged."
                        case .alreadySaved:shelfHint="That request is already pinned."
                        case .full:shelfHint="Remove one request to make room."
                        case .invalid:shelfHint="Use a shorter request without credentials."
                        case .unavailable:shelfHint="Finish your current request first."
                        }
                    }
                }
                .controlSize(.small)
                .disabled(session.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("quick.pin")
            }
            Text(shelfHint ?? (items.isEmpty ? "Type a request, then pin it for later." :
                session.draft.isEmpty ? "Choose one to edit before sending." : "Clear the draft to load another request."))
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ForEach(items) {item in
                HStack(spacing:8) {
                    Button {
                        if controls.recall(item.id) {
                            withAnimation(motion) {savedOpen=false;preview=false}
                            typing=true
                        }
                    } label:{
                        Text(verbatim:item.text).lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!session.draft.isEmpty)
                    Button {
                        withAnimation(motion){controls.unpin(item.id);shelfHint=nil}
                    } label:{Image(systemName:"minus.circle").frame(width:22,height:22)}
                    .accessibilityLabel("Remove saved request")
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
        }.font(.caption).padding(10).frame(maxWidth:.infinity,alignment:.leading)
            .background(tint.opacity(0.09),in:RoundedRectangle(cornerRadius:12))
            .transition(.opacity)
    }

    private var microphone:some View {
        Button {if controls.canToggle {send(.voice)}} label:{
            HStack(spacing:5) {
                Image(systemName:controls.voiceOn ? "waveform":"mic.fill")
                if session.autoAsk {InlineMicMeter(level:session.meter,motion:!reduce && store.enabled("motionFX"))}
                else {Text(controls.voiceOn ? "On":"Talk").font(.callout.weight(.semibold))}
            }
            .padding(.horizontal,12).frame(height:32)
            .foregroundStyle(controls.voiceOn ? Color.orange:tint)
            .background((controls.voiceOn ? Color.orange:tint).opacity(0.16),in:Capsule())
            .contentShape(Capsule())
        }.buttonStyle(.plain).disabled(!controls.canToggle || session.recordingHostedRequest)
            .accessibilityLabel("Microphone").accessibilityValue(controls.voiceOn ? "On":"Off")
            .accessibilityIdentifier("quick.voice")
            .help(controls.voiceOn ? "Microphone active" : "Start voice input")
            .onHover {inside in if inside && controls.canToggle && !controls.voiceOn {session.prepareVoiceInput(store)}}
    }

    private var modes:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(spacing:5) {
                ForEach(SetupModeView.Mode.allCases,id:\.rawValue) { item in
                    let active = mode == item.rawValue
                    let hot = hover == item.rawValue
                    let name = item == .foreground ? "Auto" : item.title
                    Button {
                        problem = !controls.choose(item.rawValue)
                    } label: {
                        VStack(spacing:5) {
                            Image(systemName:item.symbol)
                                .font(.system(size:15,weight:.medium))
                                .scaleEffect(hot && !reduce ? 1.12:1)
                                .frame(height:18)
                            Text(name).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth:.infinity).frame(height:56)
                        .foregroundStyle(active ? tint:Color.primary)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius:14,style:.continuous)
                                    .fill(tint.opacity(0.18))
                                    .matchedGeometryEffect(id:"choice",in:selection)
                            } else {
                                RoundedRectangle(cornerRadius:14,style:.continuous)
                                    .fill(Color.primary.opacity(hot ? 0.09:0.035))
                            }
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(name).accessibilityAddTraits(active ? .isSelected:[])
                        .accessibilityIdentifier("quick.mode."+item.rawValue)
                        .onHover { over in
                            if over {hover=item.rawValue}
                            else if hover==item.rawValue {hover=nil}
                        }
                        .help(item.detail)
                }
            }.disabled(!controls.available)
                .animation(reduce || motion==nil ? nil:.spring(duration:0.27,bounce:0.08),value:mode)
                .animation(motion,value:hover)
            Text(problem ? "Unable to save this mode." : !controls.available ?
                 "Finish work and turn off the mic to switch modes." :
                    (SetupModeView.Mode(rawValue:mode)?.detail ?? ""))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if mode != "Private",let hub=controls.hub,hub.pinned != nil {
                HStack {
                    Label("Pinned window only",systemImage:"pin.fill")
                    Spacer()
                    Button("Unpin") {
                        guard controls.canPick else {return}
                        hub.pinned=nil
                        session.resetDestination()
                    }.disabled(!controls.canPick)
                }.font(.callout)
            }
            if mode=="Private",let hub=controls.hub {
                Button(hub.pinned == nil ? "Choose a private window…":"Private window pinned · Change…") {picking=true}
                    .lineLimit(1).disabled(!controls.canPick)
                    .popover(isPresented:$picking) {
                        SetupWindowPicker(pinned:hub.pinned) {target in
                            defer {picking=false}
                            guard picking,mode=="Private",controls.canPick,hub === controls.hub,hub.pinned != target else {return}
                            hub.pinned=target
                            session.resetDestination()
                        }
                    }
            }
        }
    }
    @ViewBuilder private var jobs:some View {
        let active=controls.hub?.tasks.filter(\.active) ?? []
        ForEach(active,id:\.id) { job in
            HStack {
                VStack(alignment:.leading) {
                    Text(session.activity.entries.first(where:{$0.id==job.id})?.quickTitle ??
                         (job.external ? "MCP window":"Window task")).lineLimit(1).font(.body.weight(.medium))
                    Text(job.paused ? "Paused":"Working").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !job.external {
                    Button(job.paused ? "Resume":"Pause"){job.setPaused(!job.paused)}.controlSize(.small)
                }
                Button("Stop"){job.stop()}.controlSize(.small)
            }
        }
        if let job=active.first {
            if let target=controls.paceTarget,target.job==job.id {
                VStack(alignment:.leading,spacing:5) {
                    HStack {
                        Text("Action pace").font(.callout.weight(.medium))
                        Picker("Action pace",selection:Binding(get:{job.pace},set:{ value in
                            stalePace=controls.setPace(value,for:target) ? nil:controls.paceTarget
                        })) {
                            Text("Slower").tag(TaskPace.slower)
                            Text("Normal").tag(TaskPace.normal)
                            Text("Faster").tag(TaskPace.faster)
                        }
                        .labelsHidden().pickerStyle(.segmented).controlSize(.small)
                        .accessibilityValue(job.pace.rawValue.capitalized)
                        .accessibilityIdentifier("quick.pace").id(target)
                    }
                    Text(stalePace==target ? "Task changed. Check the current task." : "Applies to upcoming actions.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(active.count>1 ? "Action pace requires a single active task." :
                     job.external ? "MCP controls this task’s pace." :
                     job.paused ? "Resume this task to change its pace." : "Action pace is unavailable right now.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private var history:some View {
        let entries=session.activity.entries
        return VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("Recent").font(.callout.weight(.semibold))
                Spacer()
                if entries.count>3 {
                    Button(expanded ? "Show less":"See all") {withAnimation(motion){expanded.toggle()}}
                        .buttonStyle(.link).font(.caption)
                }
            }
            if entries.isEmpty {
                Label("Your next task will appear here.",systemImage:"clock")
                    .foregroundStyle(.secondary).font(.callout)
            } else {
                TimelineView(.periodic(from:.now,by:10)) { tick in
                    VStack(spacing:8) {
                        ForEach(entries.prefix(expanded ? entries.count:3)) { entry in
                            HStack(spacing:7) {
                                Image(systemName:entry.state == .finished ? "checkmark.circle.fill" :
                                        entry.waiting ? "pause.circle":entry.state == .running ? "clock":
                                        entry.state == .stopped ? "stop.circle":"exclamationmark.circle")
                                    .foregroundStyle(entry.state == .finished ? Color.green :
                                                        entry.state.needsAttention ? .orange:tint)
                                    .help(entry.waiting ? "Paused":entry.state.rawValue)
                                Text(entry.quickTitle).lineLimit(1).truncationMode(.tail)
                                Spacer(minLength:3)
                                if let ms=entry.totalMS {
                                    Text(ms<1000 ? "\(ms) ms":String(format:"%.1f s",Double(ms)/1000)).monospacedDigit()
                                }
                                Text(Self.age(entry.date,now:tick.date)).monospacedDigit().foregroundStyle(.secondary)
                                    .frame(minWidth:38,alignment:.trailing)
                            }
                            .font(.callout).accessibilityElement(children:.combine)
                            .accessibilityValue(entry.waiting ? "Paused":entry.state.rawValue)
                        }
                    }
                }
            }
        }
    }
    /// Pick a size only when opening. A new caption or a changing timer should
    /// never move the controls underneath the pointer.
    static func panelHeight(screen:CGFloat,recent:Int,running:Int,pinned:Bool)->CGFloat {
        let history = CGFloat(min(2,max(0,recent-1))) * 25
        let activity = CGFloat(min(2,max(0,running))) * 46
        let content:CGFloat = 400 + history + activity + (pinned ? 32:0)
        return min(532,content,max(260,screen-58))
    }
    static func age(_ date:Date,now:Date)->String {
        let seconds=max(0,Int(now.timeIntervalSince(date)))
        if seconds<60 {return "now"}
        if seconds<3600 {return "\(seconds/60)m"}
        if seconds<86400 {return "\(seconds/3600)h"}
        return "\(seconds/86400)d"
    }
    private var footer:some View {
        HStack(spacing:14) {
            Button("History") {send(.history)}.disabled(session.agentActive || session.busy || session.preparingVoice || session.autoAsk)
            Button("Agents & MCP") {send(.agents)}
            Spacer()
            Menu("More") {
                Button("Show Cloudy") {send(.show)}
                Button("Voice check…") {send(.check)}
                Button("Permissions…") {send(.permissions)}
                Button("Welcome and practice…") {send(.welcome)}
                Divider()
                Menu("Pointer speed") {
                    ForEach(["Deliberate","Balanced","Instant"],id:\.self) { value in
                        Button {
                            if store.set("motion",value) {session.currentMotion=value}
                        } label:{Label(value,systemImage:store.value("motion")==value ? "checkmark":"cursorarrow")}
                    }
                }
                Toggle("Spoken replies",isOn:Binding(get:{store.enabled("spokenStatus")},set:{controls.setSpokenReplies($0)}))
                    .disabled(!store.enabled("spokenStatus") && (!session.mayChangeVoiceInput || session.usesReplyAPI(store)))
                Toggle("Require “Cloudy”",isOn:Binding(get:{store.enabled("addressVoice")},set:{on in
                    _=store.set("addressVoice",on ? "1":"0")
                })).disabled(!session.mayChangeVoiceInput)
            }.menuStyle(.borderlessButton).fixedSize()
            Button("Quit") {send(.quit)}
        }.buttonStyle(.plain).font(.callout.weight(.medium))
    }
}
