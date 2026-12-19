import Speech
import AssistantCore
import AssistantSystem
import SwiftUI

private struct SkyScaleKey:EnvironmentKey { static let defaultValue:CGFloat = 1 }
extension EnvironmentValues {
    var skyScale:CGFloat {
        get { self[SkyScaleKey.self] }
        set { self[SkyScaleKey.self] = newValue }
    }
}

extension QuickDestination {
    enum GeneralResetResult: Equatable { case completed, unavailable, shortcutFailure }

    // General includes both the work mode and voice routes. A shortcut
    // helper round trip can outlive the idle session that requested reset.
    func resetGeneral(restoreShortcuts: @MainActor () async -> Bool) async -> GeneralResetResult {
        guard available else { return .unavailable }
        let owner = store.profile, source = hub, pin = hub?.pinned
        let mode = store.value("workMode")
        guard await restoreShortcuts() else { return .shortcutFailure }
        store.reload()
        guard available, store.profile == owner, source === hub, hub?.pinned == pin,
              store.value("workMode") == mode else { return .unavailable }
        store.reset(.general)
        session.stopVoiceReply()
        if mode != store.value("workMode") {
            hub?.pinned = nil
            session.resetDestination()
        }
        return .completed
    }
}

struct PreferencesView: View {
    @Bindable var store: SettingsStore
    let helper: HelperSettings
    let session: ComposerSession
    let permissions: () -> Void
    let welcome: () -> Void
    let microphone: () -> Void
    let previewActivity: () -> Void
    let preview: () -> Void
    @State private var query = ""
    @State private var scrollPosition = ScrollPosition(edge:.top)
    @State private var reset = false
    @State private var resetIssue: String?
    private var destination: QuickDestination { .init(store: store, session: session) }
    @Environment(ShortcutController.self) private var shortcuts
    @State private var folderIssue: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemScheme
    @FocusState private var searchFocus: Bool
    @State private var voice = false
    @State private var agentPage = false
    private var searching: Bool { !term.isEmpty }
    private var title: String { searching ? "Search results" : agentPage ? "Agents & MCP" : voice ? "Voice" : page.rawValue }
    private var moving: Bool { !reduceMotion && store.enabled("motionFX") }
    @Namespace private var selection
    private var colors: SurfaceColors { .init(store.scheme ?? systemScheme) }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var page: SettingsPage { store.page == .appearance ? .appearance : .general }

    var body: some View {
        GeometryReader { geometry in
            let shape = RoundedRectangle(cornerRadius:38,style:.continuous)
            let layout = SkyLayout(size:geometry.size)
            HStack(alignment:.top,spacing:layout.padding) {
                sidebar(size:layout.sidebarSize).padding(.top,geometry.size.height < 505 ? 32 : 54 * layout.scale)
                    .zIndex(2)
                VStack(spacing:0) {
                    HStack(spacing:10) {
                        VStack(alignment:.leading,spacing:6) {
                            search
                            Text(title).font(.system(size:24 * layout.scale,weight:.bold,design:.rounded))
                                .tracking(-0.5).accessibilityAddTraits(.isHeader)
                        }
                        Spacer(minLength:0)
                        SettingsMascot(store:store,scale:layout.mascot)
                    }.frame(height:max(82,90 * layout.mascot)).padding(.horizontal,12)
                    if let hub=session.hub,agentPage && !searching {
                        ScrollView {
                            AgentPanel(hub:hub,session:session)
                                .padding(.horizontal,10).padding(.bottom,16)
                        }.scrollBounceBehavior(.basedOnSize)
                    } else {panel}
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }.padding(.horizontal,layout.sideInset).padding(.top,16).padding(.bottom,12)
                .environment(\.skyScale,layout.scale)
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
                .background(CloudBackdrop())
                .clipShape(shape)
                .overlay(shape.strokeBorder(.white.opacity(colors.dark ? 0.19 : 0.76),lineWidth:1).allowsHitTesting(false))
                .foregroundStyle(colors.ink).tint(colors.dark ? Color(rgb:0xd1c4ff) : Color(rgb:0x506bb7))
                .fontDesign(.rounded)
        }
        .ignoresSafeArea(.container,edges:.top)
        .environment(\.colorScheme, store.scheme ?? systemScheme)
        .preferredColorScheme(store.scheme)
        .transaction {
            if reduceMotion || !store.enabled("motionFX") { $0.animation = nil; $0.disablesAnimations = true }
        }
         .frame(minWidth:600,idealWidth:728,minHeight:440,idealHeight:662)

        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in store.reload() }
        .onChange(of:session.hub?.openPanel,initial:true) {_,n in
            guard (n ?? 0)>0 else {return}
            showAgents()
            session.hub?.openPanel=0
        }
        .confirmationDialog("Reset \(page.rawValue) settings?", isPresented:$reset) {
            Button("Restore defaults",role:.destructive) {
                guard page == .general else { store.reset(page); return }
                Task {
                    let result = await destination.resetGeneral { await shortcuts.restoreDefaults() }
                    switch result {
                    case .completed: break
                    case .shortcutFailure: resetIssue = shortcuts.notice ?? "Wait for the helper to finish, then try again."
                    case .unavailable:
                        resetIssue = "The session changed. Shortcuts may have reset. Finish work and stop listening before trying again."
                    }
                }
            }
            Button("Cancel",role:.cancel) {}
        } message: {
            if page == .general && store.value("workMode") != "Foreground" {
                Text("Work mode will return to Automatic and any pinned window will be unpinned. Your API key and files will stay on this Mac.")
            } else {
                Text("Only this section will change. Your API key and files will stay on this Mac.")
            }
        }
        .alert("Couldn’t reset General settings", isPresented: Binding(get: { resetIssue != nil }, set: { if !$0 { resetIssue = nil } })) {
            Button("OK") { resetIssue = nil }
        } message: { Text(resetIssue ?? "") }
        .alert("Recording folder",isPresented: Binding(get:{ folderIssue != nil },set:{ if !$0 { folderIssue = nil } })) {
            Button("OK") { folderIssue = nil }
        } message: { Text(folderIssue ?? "") }
    }

    private func select(_ next: SettingsPage, showVoice: Bool = false) {
        searchFocus = false
        agentPage=false
        if page != next || voice != showVoice || searching {
            SelectionAudio.shared.play(.change,enabled:store.enabled("effectSound"))
        }
        query = ""
        voice = showVoice
        if store.page != next { store.page = next }
    }
    private func showAgents() {
        searchFocus=false
        query=""
        voice=false
        agentPage=true
    }

    private var search: some View {
        HStack(spacing:9) {
            Button { searchFocus = true } label: { Image(systemName:"magnifyingglass") }
                .buttonStyle(PearlControl()).keyboardShortcut("f",modifiers:.command)
                .accessibilityLabel("Search settings").accessibilityIdentifier("settings.Search settings")
            TextField("Search settings",text:$query).textFieldStyle(.plain).focused($searchFocus)
                .accessibilityLabel("Search settings").onExitCommand { query = ""; searchFocus = false }
            if !query.isEmpty {
                Button { query = ""; searchFocus = true } label: { Image(systemName:"xmark.circle.fill") }
                    .buttonStyle(PearlControl()).accessibilityLabel("Clear search")
            }
        }.padding(.horizontal,15).frame(height:40).background(.white.opacity(0.18),in:Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.4),lineWidth:1))
    }

    private func sidebar(size:CGFloat) -> some View {
        VStack(spacing:max(3,size*0.4-9)) {
            railButton("General","gearshape",size:size,active:!voice && !agentPage && !searching && page == .general) { select(.general) }
            railButton("Voice","mic",size:size,active:voice && !searching) { select(.general,showVoice:true) }
            if session.hub != nil {
                railButton("Agents","rectangle.stack",size:size,active:agentPage && !searching) {showAgents()}
            }
            railButton("Appearance","paintbrush",size:size,active:!voice && !agentPage && !searching && page == .appearance) { select(.appearance) }
            Capsule().fill(colors.ink.opacity(0.13)).frame(width:24,height:1).padding(.vertical,2)
            railButton("Permissions","shield",size:size) { permissions() }
        }.padding(.horizontal,8).padding(.vertical,11)
            .background(.white.opacity(colors.dark ? 0.105 : 0.45),in:Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(colors.dark ? 0.3 : 0.82),lineWidth:0.9).allowsHitTesting(false))
    }

    private func railButton(_ name:String,_ icon:String,size:CGFloat,active:Bool = false,action:@escaping ()->Void) -> some View {
        SidebarControl(name:name,icon:icon,size:size,active:active,colors:colors,
                       moving:moving,selection:selection,action:action)
    }

    @ViewBuilder private func item(_ id: String) -> some View {
        if let row = SettingsRegistry.rows[id],id != "customEffort" || store.value("effort") == "Custom" {
            SettingControl(store:store,session:session,row:row,run:run)
        }
    }

    private func matches(_ text: String) -> Bool {
        term.isEmpty || text.localizedCaseInsensitiveContains(term)
    }

    private func matchingRows(_ ids: [String]) -> [String] {
        ids.filter { id in
            guard let row = SettingsRegistry.rows[id] else { return false }
            if id == "customEffort" && store.value("effort") != "Custom" { return false }
            if !searching { return true }
            let aliases: String = switch id {
            case "agent": "General Model"
            case "speed": "General Speed"
            case "effort", "customEffort": "Advanced model settings reasoning"
            case "steps", "localFast": "Advanced model settings"
            case "transcribe": "Advanced transcription settings Voice Dictate into draft"
            case "effectSound": "Appearance Sounds"
            case "motionFX": "Appearance Motion"
            case "theme", "compactTask": "Appearance"
            case "motion", "offset": "Bar position and cursor preview"
            default: ""
            }
            return matches(aliases + " " + row.title + " " + row.hint)
        }
    }

    private var microphoneRow: some View {
        HStack {
            RowSymbol(name:"mic.fill",hue:0x749fee)
            Text("Microphone").font(.system(size:15,weight:.semibold,design:.rounded))
            Spacer()
            MicChooser().frame(maxWidth:230)
            Button("Review access",action:microphone).buttonStyle(SoftButton())
        }.padding(.vertical,12)
    }

    private var shortcutDetails: some View {
        VStack(spacing:4) {
            HelperSetup(model:helper,shortcuts:shortcuts).padding(.vertical,8)
            if let keyboard = SettingsGroup.visible(page:.general,available:store.pages,search:"",customEffort:false)
                .first(where:{ $0.title == "Keyboard shortcuts" }) {
                ForEach(keyboard.rows) { row in
                    ShortcutRow(id:row.id).padding(.vertical,7)
                }
            }
            if let action = shortcuts.lastAction {
                Text(action).font(.callout).foregroundStyle(colors.footnote)
                    .accessibilityIdentifier("assistant.lastAction")
            }
        }
    }

    private var panel: some View {
        let general = searching || (!voice && page == .general)
        let audio = searching || voice
        let appearance = searching || (!voice && page == .appearance)
        let hosted = session.allowsHostedRequests
        let showOpenAI = general && hosted && session.hub?.profiles.selected == nil
        let codex = general && session.hub?.profiles.selected == .codex && session.hub?.profiles.localOnly == false
            && matches("General Codex model ChatGPT plan CLI model GPT-6.1 Terra GPT-6.3 Astra account default")
        let account = showOpenAI && matches("General OpenAI API key account profile test replace remove Keychain")
        let shortcut = general && matches("General keyboard shortcut open Cloudy hotkey")
        let keyboard = general && matches("Advanced keyboard shortcuts and background helper open stop login items after quit")
        let models = showOpenAI ? matchingRows(["agent","speed"]) : []
        let advanced = general ? matchingRows(hosted ? ["effort","customEffort","steps","localFast","saveHistory"] : ["steps","localFast","saveHistory"]) : []
        let mic = audio && matches("Voice microphone review access")
        let ask = audio && matches("Voice Apple speech Automatic NVIDIA Parakeet download install GPT Live input output spoken reply replies Realtime model mini Marin Cedar System voice OpenAI API key language recognition dictation English India Hands-free voice Ask after a pause auto ask listening nearby voices wake word wake name require Cloudy before requests local keychain")
        let transcription = audio && hosted ? matchingRows(["transcribe"]) : []
        let style = appearance ? matchingRows(["theme","compactTask","motionFX","effectSound"]) : []
        let placement = appearance ? matchingRows(["offset","motion"]) : []
        let sample = appearance && matches("Appearance activity preview try on desktop check smoothness")
        let cursor = appearance && matches("Try cursor pointer preview")
        let access = searching && matches("Permissions microphone access accessibility screen recording privacy")
        let agents=general && session.hub != nil && matches("Agents windows background multitask local server model Ollama Qwen LM Studio API provider key MCP video recent motion Codex ChatGPT CLI Guide Private mode")
        let basics = account || shortcut || !models.isEmpty || agents
        let empty = !codex && !basics && !keyboard && advanced.isEmpty && !mic && !ask && transcription.isEmpty
            && style.isEmpty && placement.isEmpty && !sample && !cursor && !access

        return ScrollView {
            VStack(alignment:.leading,spacing:14) {
                if empty { ContentUnavailableView.search(text:term).frame(minHeight:200) }
                if access { Button("Review permissions",action:permissions).buttonStyle(SoftButton()) }
                if codex, let hub = session.hub {
                    CodexModelPicker(hub: hub, session: session).padding(.vertical,9).modifier(SoftCard())
                }
                if agents {
                    SetupModeView(session:session,store:store).padding(.vertical,9).modifier(SoftCard())
                }
                if basics {
                    VStack(spacing:3) {
                        if agents {
                            Button {showAgents()} label: {
                                HStack {
                                    Image(systemName:"rectangle.stack")
                                    Text("Agents & MCP")
                                    Spacer()
                                    Text(session.hub?.destination ?? "").lineLimit(1)
                                    Image(systemName:"chevron.right")
                                }.contentShape(Rectangle()).padding(.vertical,10)
                            }.buttonStyle(.plain)
                        }
                        if account {
                            KeyPane(profile:store.profile,model:store.value("agent"),compact:true)
                                .id(store.profile).padding(.vertical,9)
                        }
                        if shortcut { QuickShortcut(store:store) }
                        ForEach(models,id: \.self) { item($0) }
                    }.modifier(SoftCard())
                }
                if !advanced.isEmpty {
                    SettingsDisclosure("Advanced model settings",searching:searching) {
                        ForEach(advanced,id: \.self) { item($0) }
                        if hosted { AgentBudgetPicker() }
                    }
                }
                if keyboard {
                    SettingsDisclosure("Keyboard shortcuts and background helper",searching:searching) {
                        shortcutDetails
                    }
                }
                if mic || ask {
                    VStack(alignment:.leading,spacing:4) {
                        if mic { microphoneRow }
                        if ask {
                            SetupVoiceView(session:session,store:store)
                            item("addressVoice")
                        }
                        Text(hosted
                             ? "“Dictate into draft” sends recorded audio to OpenAI. The task model receives the request and applicable screen context."
                             : "The task model gets the request and applicable screen context.")
                            .font(.callout).foregroundStyle(colors.footnote).fixedSize(horizontal:false,vertical:true)
                            .padding(.vertical,8)
                    }.modifier(SoftCard())
                }
                if !transcription.isEmpty {
                    SettingsDisclosure("Advanced transcription settings",searching:searching) {
                        item("transcribe")
                    }
                }
                if sample { ActivitySample(store:store,previewActivity:previewActivity) }
                if !style.isEmpty {
                    VStack(spacing:3) {
                        ForEach(style,id: \.self) { item($0) }
                    }.modifier(SoftCard())
                }
                if cursor || !placement.isEmpty {
                    SettingsDisclosure("Bar position and cursor preview",searching:searching) {
                        ForEach(placement,id: \.self) { item($0) }
                        if cursor {
                            Button(action:preview) { Label("Try cursor",systemImage:"cursorarrow") }
                                .buttonStyle(SoftButton()).padding(.vertical,8)
                        }
                    }
                }
                if !searching && !voice {
                    Button("Reset \(page.rawValue)…") { reset = true }
                        .buttonStyle(SoftButton()).padding(.bottom,10)
                        .disabled(page == .general && !destination.available)
                }
            }.padding(.horizontal,10).padding(.top,4).padding(.bottom,22)
                .frame(maxWidth:.infinity,alignment:.leading)
        }.scrollIndicators(.hidden)
            .onChange(of:title) { _,_ in scrollPosition.scrollTo(edge:.top) }
            .scrollPosition($scrollPosition)
    }

    private func run(_ id: String) {
        if id == "directory" {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.prompt = "Choose"
            panel.directoryURL = store.folder
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                if !store.chooseFolder(url) { folderIssue = "Choose a writable local folder." }
            }
        } else if id == "openFolder" {
            if !FileManager.default.fileExists(atPath: store.folder.path) || !NSWorkspace.shared.open(store.folder) {
                folderIssue = "The folder isn’t available yet. Choose an existing folder or create one in the folder picker."
            }
        }
    }
}

private struct SettingsDisclosure<Content: View>: View {
    let title: String
    let searching: Bool
    let content: () -> Content
    @State private var expanded = false

    init(_ title: String, searching: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.searching = searching
        self.content = content
    }

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            if searching {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            } else {
                Button { expanded.toggle() } label: {
                    HStack {
                        Text(title).font(.system(size:15,weight:.semibold,design:.rounded))
                        Spacer()
                        Image(systemName:expanded ? "chevron.down" : "chevron.right")
                    }.frame(minHeight:40).contentShape(Rectangle())
                }.buttonStyle(PearlControl()).accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }
            if expanded || searching { content() }
        }.modifier(SoftCard())
    }
}

private struct SettingsMascot: View {
    let store: SettingsStore
    let scale: CGFloat
    @State private var reaction = 0
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var animated: Bool { !reduced && store.enabled("motionFX") }

    var body: some View {
        Button {
            reaction += 1
            SelectionAudio.shared.play(.confirm,enabled:store.enabled("effectSound"))
        } label: {
            CloudCompanion(reaction:reaction,animated:animated)
                .scaleEffect(scale).frame(width:122 * scale,height:90 * scale)
        }.buttonStyle(PearlControl()).accessibilityLabel("Cloudy")
            .onChange(of:store.revision) { _,_ in
                if animated { reaction += 1 }
            }
    }
}

extension SettingsStore {
    var scheme: ColorScheme? {
        switch value("theme") {
        case "Dark": .dark
        case "Light": .light
        default: nil
        }
    }
}

private struct SettingControl: View {
    let store: SettingsStore
    let session: ComposerSession
    let row: RowDescriptor
    let run: (String) -> Void
    @State private var draft: String?
    @State private var issue: String?
    @FocusState private var editing: Bool
    @Environment(\.skyScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var current: String { store.value(row.id) }
    private var numeric: Double { Double(current) ?? 0 }
    private var value: Binding<String> {
        Binding(get:{ current },set:{ change in
            guard change != current, store.set(row.id,change) else { return }
            SelectionAudio.shared.play(.change,enabled:store.enabled("effectSound"))
        })
    }
    private var formatted: String {
        if case .slider = row.kind {
            return numeric.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
        }
        return current
    }
    private var input: Binding<String> {
        Binding(get: { draft ?? formatted }, set: { draft = $0; issue = nil })
    }

    @Environment(\.colorScheme) private var scheme

    private var hint: String {
        if let reason = store.disabledReason(row) { return reason }
        switch row.id {
        case "agent", "effort", "motion", "effectSound", "motionFX": return ""
        case "transcribe": return "Used only for “Dictate into draft”."
        case "addressVoice": return "Anyone can say the name. You can still say “stop” or “cancel” without it."
        case "speed": return ""
        case "directory": return store.folder.path
        default: return row.hint
        }
    }
    private var label: String {
        switch row.id {
        case "agent": "Model"
        case "speed": "Speed"
        case "effectSound": "Sounds"
        case "motionFX": "Motion"
        default: row.title
        }
    }
    @ViewBuilder private var symbol: some View {
        switch row.id {
        case "agent": RowSymbol(name:"square.3.layers.3d",hue:0x9275de)
        case "speed": RowSymbol(name:"bolt.fill",hue:0xf4ad32)
        case "effort": RowSymbol(name:"sparkles",hue:0x39ab9b)
        case "effectSound": RowSymbol(name:"speaker.wave.2.fill",hue:0xe87e9b)
        case "motionFX": RowSymbol(name:"tornado",hue:0x579af1)
        case "compactTask": RowSymbol(name:"rectangle.compress.vertical",hue:0x9275de)
        default: EmptyView()
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:3) {
            if row.id == "theme" {
                ThemeChoices(choice:value,offset:Double(store.value("offset")) ?? 12)
            } else {
                HStack(spacing:12) {
                    symbol
                    VStack(alignment:.leading,spacing:3) {
                        Text(label).font(.system(size:15 * scale,weight:.medium,design:.rounded)).fixedSize(horizontal:false,vertical:true)
                        if !hint.isEmpty {
                            Text(hint).font(.system(size:12 * scale)).foregroundStyle(SurfaceColors(scheme).footnote)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                    if row.id == "speed" || row.id == "motion" {
                        control.accessibilityElement(children:.contain).accessibilityIdentifier(row.id)
                    } else {
                        control.disabled(store.disabledReason(row) != nil)
                            .accessibilityLabel(row.title).accessibilityIdentifier(row.id)
                            .accessibilityHint(row.id == "transcribe" ? hint : row.hint)
                    }
                }.frame(minHeight:32 * scale).padding(.vertical,7 * scale)
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.red).padding(.bottom,6) }
        }.font(.system(size:13))
        .modifier(SettingHighlight(animated:!reduced && store.enabled("motionFX"), dark:scheme == .dark))
        .onChange(of:editing) { _, focused in
            if !focused { commit() }
        }
    }

    @ViewBuilder private var control: some View {
        switch row.kind {
        case .info: Text(current).foregroundStyle(.secondary)
        case .action: Button(current) { run(row.id) }
        case .toggle:
            Toggle(row.title, isOn: Binding(get: { store.enabled(row.id) }, set: { value.wrappedValue = $0 ? "1" : "0" }))
                .labelsHidden().toggleStyle(PearlSwitch())
        case .choice(let choices):
            if row.id == "speed" {
                if session.allowsHostedRequests { SpeedSelection(store:store) }
            } else if row.id == "motion" {
                PearlSegment(items:choices,value:value,available:{ store.allowed($0,for:row.id) })
                    .frame(width:253 * scale)
            } else {
                PearlChoice(title:row.title,items:choices,selection:value,
                            available:{ store.allowed($0,for:row.id) })
            }
        case .text: ModelPicker(store:store,session:session,role:row.id,selection:value)
        case let .slider(range, step, unit):
            Slider(value: Binding(get: { numeric }, set: { number in
                draft = nil
                issue = nil
                _ = store.set(row.id, String((number * 1_000_000).rounded() / 1_000_000))
            }), in: range, step: step).frame(width: 126)
            editor.frame(width: 78).multilineTextAlignment(.trailing)
            if !unit.isEmpty { Text(unit).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var editor: some View {
        TextField(row.title, text: input)
            .focused($editing).textFieldStyle(.plain).padding(.horizontal,10).frame(height:28)
            .background(.primary.opacity(0.045),in:Capsule())
            .overlay(Capsule().strokeBorder(editing ? SurfaceColors(scheme).accent : .clear).allowsHitTesting(false))
            .onSubmit { commit() }
            .onExitCommand { draft = nil; issue = nil; editing = false }
    }

    private func commit() {
        guard let draft else { return }
        var candidate = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if case let .slider(range, step, unit) = row.kind {
            let decimal = Locale.current.decimalSeparator ?? "."
            candidate = candidate.replacingOccurrences(of: decimal, with: ".")
            guard row.accepts(candidate) else {
                issue = "Enter \(range.lowerBound.formatted())–\(range.upperBound.formatted()) \(unit) in increments of \(step.formatted())."
                return
            }
        }
        guard store.set(row.id, candidate) else {
            issue = "Enter a valid model identifier. Your saved value hasn’t changed."
            return
        }
        self.draft = nil
        issue = nil
    }
}

private struct ActivitySample: View {
    let store: SettingsStore
    let previewActivity: () -> Void
    @State private var paused = false
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        HStack {
            VStack(alignment:.leading,spacing:4) {
                Text("Activity preview").font(.system(size:14,weight:.medium))
                Text("No microphone or API needed.").font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("Try on desktop",action:previewActivity).buttonStyle(SoftButton())
                    MotionCheckButton()
                }
            }
            Spacer()
            if paused {
                Button("Replay") { paused = false }.buttonStyle(SoftButton())
            } else if expanded || !store.enabled("compactTask") {
                HStack(spacing:10) {
                    Text("Expanded preview").font(.system(size:13,weight:.medium))
                    if store.enabled("compactTask") {
                        Button { expanded = false } label: { Image(systemName:"chevron.up") }
                            .accessibilityLabel("Minimize preview")
                    }
                    Button { paused = true; expanded = false } label: { Image(systemName:"xmark.circle.fill") }
                        .accessibilityLabel("Stop preview")
                }.buttonStyle(.plain).foregroundStyle(.white).padding(.horizontal,16).frame(height:48)
                    .environment(\.colorScheme,.dark).modifier(Plate(radius:24))
            } else {
                CloudActivity(title:"Preview",recording:false,complete:false,level:0,
                              motion:store.enabled("motionFX"),expand:{ expanded = true },stop:{ paused = true })
                    .frame(width:160,height:100,alignment:.top)
            }
        }.frame(minHeight:106).padding(.vertical,6).modifier(SoftCard())
            .animation(reduced ? nil : .spring(response:0.24,dampingFraction:0.92),value:paused)
            .animation(reduced ? nil : .spring(response:0.24,dampingFraction:0.92),value:expanded)
    }
}


/// All hover state lives in a single button. Moving along the sidebar does
/// not invalidate the preferences form, re-measure controls or move hit areas.
struct SidebarControl: View {
    let name:String
    let icon:String
    let size:CGFloat
    let active:Bool
    let colors:SurfaceColors
    let moving:Bool
    let selection:Namespace.ID
    let action:()->Void
    @State private var pointerInside = false
    private var over:Bool { pointerInside || MotionMeter.shared.target == name }
    @State private var showName = false

    var body: some View {
        Button(action:action) {
            ZStack {
                if active {
                    Circle().fill(LinearGradient(colors:[Color(rgb:0xf6f3ff),Color(rgb:0xd0c3ff)],
                                                 startPoint:.topLeading,endPoint:.bottomTrailing))
                        .overlay(Circle().strokeBorder(.white.opacity(0.77),lineWidth:1))
                        .shadow(color:Color(rgb:0x6755ac).opacity(0.22),radius:4,y:2)
                        .matchedGeometryEffect(id:"current",in:selection)
                }
                Circle().fill(.white.opacity(colors.dark ? 0.20 : 0.52))
                    .opacity(over && !active ? 1 : 0)
                Image(systemName:icon).font(.system(size:size * 0.44,weight:active ? .semibold : .medium,design:.rounded))
                    .foregroundStyle(active ? Color(rgb:0x5843a5) : colors.ink.opacity(over ? 1 : 0.72))
                    .scaleEffect(over && moving ? 1.13 : 1)
            }
            .frame(width:size,height:size)
            .animation(moving ? .easeOut(duration:0.115) : nil,value:over)
            .contentShape(Rectangle())
        }
        .buttonStyle(PearlControl())
        .frame(width:size,height:size)
        .contentShape(Rectangle())
        .onHover { if pointerInside != $0 { pointerInside = $0 } }
        .overlay(alignment:.leading) {
            if showName && over {
                HoverLabel(text:name).fixedSize().offset(x:size + 16)
                    .transition(.opacity).allowsHitTesting(false)
            }
        }
        .task(id:over) {
            if !over { showName = false; return }
            do { try await Task.sleep(for:.milliseconds(135)) } catch { return }
            if !Task.isCancelled && over {
                withAnimation(moving ? .easeOut(duration:0.09) : nil) { showName = true }
            }
        }
        .accessibilityLabel(name).accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(name == "Permissions" ? "permissions.open" : "settings."+name)
    }
}

private struct SettingHighlight: ViewModifier {
    let animated:Bool
    let dark:Bool
    @State private var hovered = false
    func body(content:Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius:17,style:.continuous)
                .fill(Color.white.opacity(dark ? 0.10 : 0.42))
                .opacity(hovered ? 1 : 0)
                .animation(animated ? .easeOut(duration:0.11) : nil,value:hovered)
                .padding(.horizontal,-11).padding(.vertical,1)
                .allowsHitTesting(false)
        }.contentShape(Rectangle())
            .onHover { if hovered != $0 { hovered = $0 } }
    }
}

enum LiveSpeechLocale {
    static let key="Cloudy.voiceRecognitionLocale"
    static func preferred(_ selection:String = UserDefaults.standard.string(forKey:key) ?? "",current:Locale = .current)->Locale {
        if !selection.isEmpty {return Locale(identifier:selection)}
        if current.language.languageCode?.identifier=="en",current.region?.identifier=="IN" {
            return Locale(identifier:"en_IN")
        }
        return current
    }
}

/// Shared by Welcome and Voice settings. Keep the language control available
/// in Automatic even when the English preference currently selects Parakeet.
struct LiveRecognitionPreference:View {
    let session:ComposerSession
    let usesApple:Bool
    @AppStorage(LiveSpeechLocale.key) private var selected=""
    @State private var choices:[VoiceCaption.Recognition]=[]
    @State private var current:VoiceCaption.Recognition?
    @State private var loadedFor:Locale?
    private var requested:Locale {LiveSpeechLocale.preferred(selected)}
    var body:some View {
        VStack(alignment:.leading,spacing:5) {
            Picker("Preferred language",selection:$selected) {
                Text("Mac language").tag("")
                if !selected.isEmpty && !choices.contains(where:{$0.locale.identifier==selected}) {
                    Text(Locale.current.localizedString(forIdentifier:selected) ?? selected).tag(selected)
                }
                ForEach(choices,id:\.locale.identifier) { choice in
                    Text(choice.localeLabel).tag(choice.locale.identifier)
                }
            }.disabled(!session.mayChangeVoiceInput || loadedFor != requested)
                .accessibilityIdentifier("voice.liveLanguage")
            if usesApple {
                if loadedFor != requested {
                    Text("Checking installed languages…").font(.callout)
                } else if let current {
                    Text(current.summary(for:requested)).font(.callout)
                        .foregroundStyle(current.changesLanguage(from:requested) ? Color.primary : Color.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                } else {
                    Text(choices.isEmpty ? "Install a speech language in macOS to use Apple recognition." :
                         "No matching Apple speech model. Choose an installed language.").font(.callout)
                }
            }
        }
        .task(id:requested) {
            let locale=requested
            let dictation=await DictationTranscriber.installedLocales
            let speech=await SpeechTranscriber.installedLocales
            let resolved=await VoiceCaption.installedRecognition(locale:locale,dictation:dictation,speech:speech)
            guard !Task.isCancelled,locale == requested else {return}
            choices=Set(dictation+speech).map {
                VoiceCaption.Recognition(model:dictation.contains($0) ? .dictation:.speech,locale:$0)
            }.sorted{$0.localeLabel.localizedStandardCompare($1.localeLabel) == .orderedAscending}
            current=resolved
            loadedFor=locale
        }
    }
}
