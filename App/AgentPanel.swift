import SwiftUI
import AssistantCore

@MainActor struct AgentPanel:View {
    let hub:AgentHub
    let session:ComposerSession
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editor=false
    @State private var edited:AgentProfile?
    @State private var windows:[WindowWorkspace.Choice]=[]
    @State private var window:CGWindowID?
    @State private var selected:UUID?
    @State private var task=""
    @State private var loading=false
    @State private var status:String?
    @State private var sharing=false
    @State private var groupIDs:[UUID]=[]
    @State private var sharingGroup=false
    @State private var groupNotice:String?
    @AppStorage(CodexPlanner.modelKey) private var codexModel: String?
    enum Section:Int {case tasks,mcp,models}
    @State private var section:Section = .tasks
    private var preview:Bool {CommandLine.arguments.contains("--preview-agent-controls")}
    @State private var reload:Task<Void,Never>?
    private var target:WindowWorkspace.Choice? {windows.first {$0.id==window}}
    private var colors:SurfaceColors {SurfaceColors(scheme)}
    private var selection:Binding<UUID?> {
        Binding(get:{hub.profiles.selectedID},set:{id in
            guard session.mayChangeDestination,hub.running==0,hub.codexAccess.allows(id) else {return}
            guard id != hub.profiles.selectedID else {return}
            hub.profiles.select(id)
            guard hub.profiles.selectedID == id else {return}
            selected=hub.profiles.selectedID
            hub.profiles.selected?.runtime?.prewarm()
            session.resetDestination()
        })
    }
    private var motion:Animation? {reduceMotion || !hub.store.enabled("motionFX") ? nil : .smooth(duration:0.19)}
    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            Picker("Agents",selection:$section) {
                Text("Background").tag(Section.tasks)
                Text("MCP").tag(Section.mcp)
                Text("Models").tag(Section.models)
            }.pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("agents.sections")
            if section == .models {
                SetupProviderView(session:session,store:hub.store).padding(.vertical,9).modifier(SoftCard())
                smartRoutingCard
                DisclosureGroup("Advanced model settings") {modelCard}
                    .font(.body.weight(.medium))
            }
            else if hub.restrictedMode {
                Text("Switch to Background in General for separate window tasks and MCP sessions.")
                    .font(.callout).foregroundStyle(colors.footnote).fixedSize(horizontal:false,vertical:true)
            }
            else {backgroundCard}
            if !hub.tasks.isEmpty {
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        Label("Window tasks",systemImage:"rectangle.stack").font(.headline)
                        Spacer()
                        if hub.running>0 { Button("Stop all"){hub.shutdown()}.buttonStyle(SoftButton()) }
                    }
                    ForEach(hub.tasks) { job in
                        Divider()
                        WindowAgentRow(hub:hub,job:job)
                    }
                    if hub.sharedWindows.count>1 {
                        Divider()
                        Button {
                            groupIDs=hub.sharedWindows.map(\.id)
                            sharingGroup=true
                        } label: {
                            Label("Connect \(hub.sharedWindows.count) windows to one client…",systemImage:"square.stack.3d.up")
                        }.buttonStyle(SoftButton()).accessibilityIdentifier("agents.group")
                        .confirmationDialog("Give one MCP client access to these windows?",isPresented:$sharingGroup) {
                            Button("Copy combined configuration") {
                                if let value=hub.groupedConfig(groupIDs) {
                                    let pasteboard=NSPasteboard.general
                                    pasteboard.clearContents()
                                    groupNotice=pasteboard.setString(value,forType:.string) ?
                                        "Copied. Each window disconnects when its session ends." : "Copy failed. Try again."
                                } else {
                                    groupNotice="Shared windows changed. Choose the current group again."
                                }
                            }
                            Button("Cancel",role:.cancel) {}
                        } message: {
                            Text("The client can read and operate each of these MCP windows. It can send results to its own service.\n\n" +
                                 hub.sharedWindows.map{$0.target.name}.joined(separator:"\n"))
                        }
                        if let groupNotice {hint(groupNotice)}
                    }
                    if !hub.sharedWindows.isEmpty {
                        hint("Keep configurations private. Access ends when you stop each session.")
                    }
                }.padding(.vertical,9).modifier(SoftCard())
                    .onChange(of:hub.sharedWindows.map(\.id)) {_,_ in groupNotice=nil}
            }
            if section == .models && hub.profiles.selected?.vision != false {
                VStack(alignment:.leading,spacing:6) {
                    Toggle("Include recent motion",isOn: Binding(get:{hub.watchMotion},set:{hub.motion($0)}))
                        .toggleStyle(.switch).font(.headline)
                        .disabled(!session.mayChangeDestination || hub.pinned != nil)
                        .accessibilityIdentifier("agents.motion")
                    Text(hub.pinned != nil ? "Switch the main bar back to the desktop to use motion." : "During desktop tasks, send up to two earlier views with the latest screen when movement is detected. Uses more image tokens. No sound or saved video.")
                        .font(.callout).foregroundStyle(colors.footnote).fixedSize(horizontal:false,vertical:true)
                }.padding(.vertical,9).modifier(SoftCard())
            }
        }
        .onAppear {
            selected=hub.profiles.selectedID
            if preview {
                section=hub.tasks.isEmpty ? .models:.mcp
            } else {refresh()}
        }
        .task(id:hub.profiles.localOnly ? nil : ObjectIdentifier(hub)) {
            guard !preview,!hub.profiles.localOnly else {return}
            await hub.codexAccess.check()
        }
        .onDisappear {reload?.cancel()}
        .onChange(of:hub.profiles.selectedID) {_,id in selected=id}
        .onChange(of:hub.profiles.entries) {_,entries in
            if !entries.contains(where:{$0.id==selected}) {selected=hub.profiles.selectedID}
        }
        .sheet(isPresented:$editor) { AgentEditor(hub:hub,session:session,saved:edited) }
        .animation(motion,value:hub.tasks.map(\.id))
        .animation(motion,value:section)
    }

    private var codexModelName: String {
        guard let codexModel else { return "Account default" }
        return CodexModels.title(codexModel)
    }

    private var canManageModels: Bool { session.mayChangeDestination && hub.running == 0 }

    private var smartPrimaryName: String {
        guard let primary = hub.profiles.selected else { return "OpenAI · " + hub.store.value("agent") }
        if primary == .codex { return "Codex · " + codexModelName }
        return primary.name == primary.model ? primary.name : primary.name + " · " + primary.model
    }

    private var smartQwenInstalled: Bool {
        let qwen = LocalModelServer.shared
        return qwen.installed && !qwen.installation.installingQwen && !qwen.installation.qwenUnverified
    }

    private var smartRoutingCard: some View {
        let profiles = hub.profiles
        let primary = profiles.selected
        let qwen = LocalModelServer.shared
        let canEdit = !preview && canManageModels && hub.owner == hub.store.profile
        let installed = smartQwenInstalled
        let eligible = profiles.canUseSmartRouting && hub.codexAccess.allows(profiles.selectedID)
        let enabled = Binding(get: { profiles.smartRouting }, set: { value in
            guard !preview, canManageModels, hub.owner == hub.store.profile,
                  !value || (primary == profiles.selected && smartQwenInstalled
                             && hub.codexAccess.allows(profiles.selectedID)) else { return }
            profiles.setSmartRouting(value)
            if value, profiles.smartHelper(owner: hub.owner, primary: primary) == .onDevice,
               qwen.canStart {
                qwen.prewarm()
            }
        })
        return VStack(alignment: .leading, spacing: 7) {
            Toggle("Smart routing", isOn: enabled)
                .toggleStyle(.switch).font(.headline)
                .disabled(!canEdit || (!profiles.smartRouting && (!installed || !eligible)))
                .accessibilityIdentifier("agents.smartRouting")
            if !profiles.canUseSmartRouting {
                hint(profiles.localOnly
                     ? "Fully local is on. Smart routing is inactive."
                     : "Smart routing needs a hosted main model that accepts images.")
                hint("To pair built-in Qwen, choose ChatGPT plan (Codex), OpenAI API key or a hosted vision model above.")
            } else {
                Text("Qwen on this Mac + " + smartPrimaryName)
                    .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                hint("Qwen can handle short, standalone requests and read button labels on this Mac. Complex, uncertain or visual tasks go to your main model, which may receive screen images.")
                hint("If Qwen isn’t ready, your main model may also handle small requests.")
                hint(profiles.selected == .codex
                     ? "Codex usage counts toward your ChatGPT plan limits."
                     : "Your API provider may charge for requests and images.")
                if !eligible { hint("Check your Codex sign-in above to use this pairing.") }
            }
            if qwen.installation.installingQwen {
                hint(qwen.status)
            } else if !installed || qwen.offersQwenRepair {
                hint("Set up or repair Qwen under Fully local, then reselect your hosted model. Smart routing never downloads models.")
            } else if profiles.smartRouting && eligible {
                hint("Qwen · " + qwen.status)
            }
            if !canManageModels { hint("Finish active tasks and stop listening to change Smart routing.") }
        }.padding(.vertical, 9).modifier(SoftCard())
    }

    private var modelCard:some View {
        VStack(alignment:.leading,spacing:9) {
            Toggle("Local only",isOn:Binding(get:{hub.profiles.localOnly},set:{local in
                guard session.mayChangeDestination,hub.running == 0,
                      hub.profiles.setLocalOnly(local) else {return}
                selected=hub.profiles.selectedID
                hub.profiles.selected?.runtime?.prewarm()
                session.resetDestination()
            })).toggleStyle(.switch).font(.headline)
                .disabled(!session.mayChangeDestination || hub.running>0)
                .accessibilityIdentifier("agents.localOnly")
            hint(hub.profiles.localOnly
                 ? "No API key needed. If a local model stops, Cloudy won’t switch to a paid service."
                 : "Hosted models can receive task text and screen images. Your provider may charge for use.")
            Divider()
            HStack {
                Label("Main bar",systemImage:"sparkle.magnifyingglass").font(.headline)
                Spacer(minLength:6)
                Picker("Main bar model",selection:selection) {
                    if !hub.profiles.localOnly {Text("OpenAI · "+hub.store.value("agent")).tag(UUID?.none)}
                    ForEach(hub.profiles.available.filter(\.vision)) {entry in
                        Text(entry == .codex ? entry.name+" · "+codexModelName : entry.name).tag(Optional(entry.id)).disabled(!hub.codexAccess.allows(entry.id))
                    }
                }.labelsHidden().frame(maxWidth:250).disabled(!session.mayChangeDestination || hub.running>0)
                    .accessibilityIdentifier("agents.active")
            }
            if !canManageModels {
                hint("Finish active tasks and stop listening to change models.")
            } else if let runtime=hub.profiles.selected?.runtime {
                if let notice = runtime.installationNotice { hint(notice) }
                if let download = runtime.download {
                    Button(runtime.installTitle(for: download)) {
                        guard canManageModels, hub.profiles.selected?.runtime === runtime else { return }
                        runtime.install(download, session: session)
                    }.buttonStyle(SoftButton(primary:true))
                } else if runtime.status=="Setup needed" {
                    hint(InstallLocations.packaged ? "The model installer is unavailable. Check your Cloudy installation or add another local model." : "Run tools/setup-local-models --download in the Cloudy project or add a local vision model below.")
                } else {
                    hint("8-bit · Text and images · No paid fallback")
                }
            } else if hub.profiles.selected == .codex {
                hint("Uses Codex with your ChatGPT plan. Choose speech separately in Voice.")
            } else if let current=hub.profiles.selected {
                hint(current.model+" · "+current.baseURL)
            } else {
                hint("Use the OpenAI model in General or add a vision model here.")
            }
            if !hub.profiles.entries.isEmpty {
                ForEach(hub.profiles.available) { item in
                    Divider()
                    HStack(spacing:9) {
                        Image(systemName:item.runsLocally ? "laptopcomputer":"cloud.fill").foregroundStyle(colors.accent)
                        VStack(alignment:.leading,spacing:2) {
                            Text(item.name).font(.body.weight(.medium)).lineLimit(1)
                            Text(item == .codex ? "Vision · " + codexModelName :
                                 item.runtime?.status ?? ((item.cloudTag ? "Cloud · " : "")+(item.vision ? "Vision · ":"Text only · ")+item.model))
                                .font(.caption).foregroundStyle(colors.footnote).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength:5)
                        if hub.profiles.selectedID==item.id {
                            Image(systemName:"checkmark.circle.fill").foregroundStyle(colors.accent)
                                .accessibilityLabel("In use on the main bar")
                        }
                        if !AgentProfile.reservedIDs.contains(item.id) {
                            Button("Edit") {edited=item;editor=true}.buttonStyle(SoftButton())
                                .accessibilityLabel("Edit "+item.name)
                        } else if let runtime = item.runtime, runtime.canStart {
                            Button("Start") {
                                guard canManageModels, runtime.canStart else { return }
                                runtime.prewarm()
                            }.buttonStyle(SoftButton()).disabled(!canManageModels)
                        }
                    }
                }
            }
            Divider()
            Text("Small actions on this Mac").font(.headline)
            hint("Built-in by default. When Apple’s English sentence embeddings are installed, Cloudy can focus a named app, arrange a window or check a menu shortcut without an API key.")
            if hub.profiles.selected?.runsLocally == true {
                hint("Your main model already runs locally.")
            } else if hub.profiles.localHelpers.isEmpty {
                hint("Complex or uncertain requests go to your main model. A separate local server is optional.")
            } else {
                Picker("Local helper",selection:Binding(get:{hub.profiles.localHelperID},set:{id in
                    guard canManageModels else { return }
                    hub.profiles.selectLocalHelper(id)
                    hub.profiles.localHelpers.first{$0.id==id}?.runtime?.prewarm()
                })) {
                    Text("Built-in only").tag(UUID?.none)
                    ForEach(hub.profiles.localHelpers) { entry in Text(entry.name).tag(Optional(entry.id)) }
                }.disabled(!canManageModels).accessibilityIdentifier("agents.localHelper")
                hint("This helper receives only the short request. Smart routing takes priority while active.")
            }
            Button {edited=nil;editor=true} label: {Label("Add model",systemImage:"plus")}
                .buttonStyle(SoftButton()).accessibilityIdentifier("agents.add")
        }.padding(.vertical,9).modifier(SoftCard())
    }

    private func hint(_ text:String)->some View {
        Text(text).font(.callout).foregroundStyle(colors.footnote).fixedSize(horizontal:false,vertical:true)
    }
    private var backgroundCard:some View {
        VStack(alignment:.leading,spacing:11) {
            HStack {
                Label(section == .mcp ? "Connect an MCP client" : "Work in the background",
                      systemImage:section == .mcp ? "cable.connector" : "macwindow.on.rectangle").font(.headline)
                Spacer()
                Text("\(hub.running) of 4 active").font(.caption).foregroundStyle(colors.footnote)
            }.accessibilityIdentifier("agents.windows")
            if let pinned=hub.pinned {
                HStack {
                    Text("Main bar → "+pinned.name).font(.callout.weight(.medium)).lineLimit(2)
                    Spacer()
                    Button("Use desktop") {hub.pinned=nil;session.resetDestination()}.disabled(hub.restrictedMode)
                        .disabled(!session.mayChangeDestination).buttonStyle(SoftButton())
                }
            }
            if section == .tasks {
                hint("Say “Play Chess” or name an open app and say “in the background”. For several tasks, choose one window per app. Use another app while Cloudy works.")
            } else {
                HStack {
                    if let issue=hub.mcpIssue {
                        hint(issue.rawValue)
                        if issue != .checking {
                            Button("Check again") {Task {await hub.checkMCP()}}.buttonStyle(SoftButton())
                        }
                    } else {
                        hint("Choose a window. Create a session, then copy its configuration into your MCP client.")
                    }
                }.task {
                    if InstallLocations.packaged {await hub.checkMCP()}
                }
            }
            Group {
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Picker("Window",selection:$window) {
                            Text(loading ? "Checking…":"Choose a window").tag(CGWindowID?.none)
                            ForEach(windows) { choice in
                                Text(choice.name).tag(Optional(choice.id)).disabled(hub.active(for:choice) != nil)
                            }
                        }.accessibilityIdentifier("agents.target")
                        Button(action:refresh) {Image(systemName:"arrow.clockwise")}
                            .accessibilityLabel("Refresh windows").buttonStyle(SoftButton()).disabled(loading)
                    }
                    if section == .tasks {
                    Picker("Run with",selection:$selected) {
                        if !hub.profiles.localOnly {Text("OpenAI · "+hub.store.value("agent")).tag(UUID?.none)}
                        ForEach(hub.profiles.available) {entry in
                            Text(entry == .codex ? entry.name+" · "+codexModelName : entry.name).tag(Optional(entry.id)).disabled(!hub.codexAccess.allows(entry.id))
                        }
                    }.accessibilityIdentifier("agents.planner")
                    if !hub.profiles.localOnly && !hub.codexAccess.ready {
                        HStack {
                            hint(hub.codexAccess.message)
                            Button("Check again") {Task {await hub.codexAccess.check()}}
                                .disabled(hub.codexAccess.checking).buttonStyle(SoftButton())
                        }
                    }
                    TextField("What should the agent do?",text:$task,axis:.vertical)
                        .lineLimit(2...6).textFieldStyle(.plain).padding(10)
                        .background(colors.rule,in:RoundedRectangle(cornerRadius:13))
                        .accessibilityIdentifier("agents.task")
                    hint(hub.profiles.entries.first(where:{$0.id==selected})?.vision == false
                         ? "Shares window text only, including text read on this Mac from an image. No images are sent."
                         : "Shares this window’s picture and text with the selected model.")
                    ViewThatFits(in:.horizontal) {
                        HStack { windowButtons }
                        VStack(alignment:.leading) { windowButtons }
                    }
                    } else {
                    HStack {
                        Text("External agents").font(.body.weight(.medium))
                        Spacer()
                        Button("Connect MCP…"){sharing=true}.buttonStyle(SoftButton())
                            .disabled(target==nil || hub.restrictedMode || hub.mcpIssue != nil)
                            .accessibilityIdentifier("agents.share")
                    }
                    .confirmationDialog("Share this window with an MCP client?",isPresented:$sharing) {
                        Button("Create session"){share()}
                        Button("Cancel",role:.cancel) {}
                    } message: {
                        Text("An agent you configure can read the picture and text of \(target?.name ?? "this window") and operate its controls for up to ten minutes. Its service may receive what is visible. Stop the session here at any time.")
                    }
                    hint("Only that window is shared. Access expires after ten minutes or when you stop the session.")
                    }
                    if let status {hint(status)}
                }
                .onChange(of:window) {_,_ in status=nil}
            }
        }.padding(.vertical,9).modifier(SoftCard())
    }

    @ViewBuilder private var windowButtons:some View {
        Button("Run task") {
            guard let target,hub.codexAccess.allows(selected) else {return}
            do {
                _=try hub.submit(task,to:target,using:selected)
                task=""
                window=nil
                status=nil
            } catch {status=WindowAgent.reason(error)}
        }.buttonStyle(SoftButton(primary:true)).disabled(!hub.codexAccess.allows(selected) || target.map(hub.permits) != true || task.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("agents.run")
        Button("Use with main bar") {
            guard let target,session.mayChangeDestination,!hub.restrictedMode,hub.codexAccess.allows(selected) else {return}
            hub.profiles.select(selected)
            guard hub.profiles.selectedID == selected else {return}
            hub.pinned=target
            session.resetDestination()
            status="Voice and typing now use the chosen window. Return here to switch to your desktop."
        }.buttonStyle(SoftButton()).disabled(!hub.codexAccess.allows(selected) || target==nil || hub.restrictedMode || !session.mayChangeDestination ||
            hub.profiles.entries.first(where:{$0.id==selected})?.vision == false)
            .accessibilityIdentifier("agents.pin")
    }
    private func refresh() {
        guard !loading else {return}
        loading=true
        status=nil
        reload=Task {
            defer {loading=false}
            do {
                let result=try await WindowWorkspace.choices()
                try Task.checkCancellation()
                windows=result
                if !result.contains(where:{$0.id==window}) {window=nil}
                if result.isEmpty {status="No supported window is open. Try opening Calculator or TextEdit."}
            } catch {if !Task.isCancelled {status=WindowAgent.reason(error)}}
        }
    }
    private func share() {
        guard let target else {return}
        do {_=try hub.share(target);status=nil;window=nil}
        catch {status=WindowAgent.reason(error)}
    }
}

private struct WindowAgentRow:View {
    let hub:AgentHub
    let job:WindowAgent
    @State private var copied=false
    @State private var next=""
    @State private var steering=false
    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:9) {
                Image(systemName:job.active ? "circle.dotted" : job.complete ? "checkmark.circle.fill":"stop.circle")
                    .symbolEffect(.pulse,options:.repeating,isActive:job.active)
                VStack(alignment:.leading,spacing:3) {
                    Text(job.verifiedMoves>0 ? String(job.target.name.prefix(while:{$0 != "("})).trimmingCharacters(in:.whitespaces) : job.target.name).font(.headline).lineLimit(1)
                    if job.verifiedMoves>0 {
                        Text("\(job.verifiedMoves) verified \(job.verifiedMoves == 1 ? "move":"moves") · \(job.lastMove)")
                            .font(.caption).monospacedDigit()
                    }
                    Text(job.external && job.active ? job.status :
                         "\(job.provider) · \(job.steps) \(job.external ? (job.steps==1 ? "action":"actions"):(job.steps==1 ? "step":"steps"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if job.external && job.active {
                    Button {
                        if let value=hub.config(job) {
                            let p=NSPasteboard.general
                            p.clearContents()
                            copied=p.setString(value,forType:.string)
                        }
                    } label: {
                        Image(systemName:copied ? "checkmark":"doc.on.doc")
                            .contentTransition(.symbolEffect(.replace)).frame(width:15)
                    }.buttonStyle(SoftButton())
                        .accessibilityLabel(copied ? "Configuration copied":"Copy MCP configuration")
                        .help("Copy MCP configuration")
                }
                if job.active && !job.external {
                    Button(job.paused ? "Resume":"Pause"){job.setPaused(!job.paused)}.buttonStyle(SoftButton())
                    Button("Update"){steering.toggle()}.buttonStyle(SoftButton())
                }
                Button(job.active ? "Stop":"Dismiss") {
                    if job.active {job.stop()} else {hub.remove(job)}
                }.buttonStyle(SoftButton())
            }
            if !job.external || !job.active {
                Text(job.status).font(.callout).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }
            if steering && job.active {
                HStack {
                    TextField("Updated goal",text:$next).textFieldStyle(.roundedBorder)
                    Button("Apply"){if job.redirect(next) {steering=false;next=""}}
                        .buttonStyle(SoftButton()).disabled(next.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || next.utf8.count>8192)
                }
            }
        }.padding(.vertical,5)
        .task(id:copied) {
            guard copied else {return}
            do {try await Task.sleep(for:.seconds(2));copied=false} catch {}
        }
    }
}

/// Use one account-backed menu in General, Welcome and Agents.
@MainActor struct CodexModelPicker: View {
    let hub: AgentHub
    let session: ComposerSession
    @AppStorage(CodexPlanner.modelKey) private var codexModel: String?
    @State private var catalog: (id:CodexAvailability.CatalogID, models:CodexModels?, error:String?)?
    private var codexModels:CodexModels? {
        catalog?.id == hub.codexAccess.catalogID ? catalog?.models : nil
    }
    private var preview: Bool { CommandLine.arguments.contains("--preview-agent-controls") }

    private func hint(_ message: String) -> some View {
        Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var canChangeCodex: Bool {
        !preview && session.mayChangeDestination && hub.running == 0 && hub.owner == hub.store.profile &&
        hub.profiles.selected == .codex && !hub.profiles.localOnly && hub.codexAccess.ready
    }

    private var codexSelection: Binding<String?> {
        Binding(get: { codexModel }, set: { model in
            guard canChangeCodex, model != codexModel else { return }
            if let model {
                guard codexModels?.choices.contains(model) == true else { return }
            } else if codexModels?.defaultRejected == true { return }
            codexModel = model
            CodexPlanner.discardIdle()
            session.resetDestination()
        })
    }

    var body: some View {
        let catalogID = hub.codexAccess.catalogID
        let codexError = catalog?.id == catalogID ? catalog?.error : nil
        let choices = codexModels?.choices ?? []
        let loading = !preview && (hub.codexAccess.checking || (hub.codexAccess.ready && codexModels == nil && codexError == nil))
        let missing = codexModel.map { !choices.contains($0) } ?? false
        let defaultRejected = codexModels?.defaultRejected == true
        let defaultLabel = codexModels?.defaultModel.map { "Account default · " + CodexModels.title($0) } ?? "Account default"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Codex model").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button { Task {await hub.codexAccess.check()} } label: {
                    if !hub.codexAccess.ready && !loading && !preview { Text("Check again") }
                    else { Image(systemName: "arrow.clockwise") }
                }
                    .buttonStyle(SoftButton()).disabled(loading || preview)
                    .accessibilityLabel("Refresh Codex models")
                    .accessibilityIdentifier("agents.codex.refresh")
            }
            Picker("Codex model", selection: codexSelection) {
                Text(defaultLabel).tag(String?.none).disabled(defaultRejected)
                ForEach(choices, id: \.self) { model in Text(CodexModels.title(model)).tag(Optional(model)) }
                if missing, let codexModel {
                    Text(CodexModels.title(codexModel)).tag(Optional(codexModel))
                }
            }.pickerStyle(.menu).labelsHidden().accessibilityLabel("Codex model").frame(maxWidth: .infinity, alignment: .leading)
                .disabled(!canChangeCodex || (choices.isEmpty && codexModel == nil))
                .accessibilityIdentifier("agents.codex.model")
            if !hub.codexAccess.ready && !preview {
                hint(hub.codexAccess.message)
            } else if !canChangeCodex && !preview {
                hint("Finish active tasks and stop listening to change models.")
            }
            if let codexError {
                hint(codexError)
            } else if defaultRejected {
                hint("Codex rejected the account default. Choose another model or refresh the list.")
            } else if let codexModels, codexModels.defaultModel == nil {
                if let recommended = codexModels.recommended {
                    hint("Codex recommends \(recommended). The account default couldn’t be verified.")
                } else {
                    hint("The account default couldn’t be verified.")
                }
            }
            if codexModels != nil && missing {
                hint("Your saved model isn’t listed. It stays selected until you change it.")
            } else if codexModels != nil && choices.isEmpty {
                hint("Codex didn’t list any models that accept text and images.")
            }
            // A model can be listed but rejected at turn time. Keep the
            // explicit reset available even if the catalog failed to load.
            if let saved = codexModel, hub.codexAccess.ready, !defaultRejected {
                Button("Use Account default") {
                    guard catalogID == hub.codexAccess.catalogID, saved == codexModel else {return}
                    codexSelection.wrappedValue = nil
                }
                .buttonStyle(SoftButton()).disabled(!canChangeCodex)
                .accessibilityIdentifier("agents.codex.useDefault")
            }
        }
        .task(id:ObjectIdentifier(hub)) {
            if !preview {await hub.codexAccess.check(ifNeeded:true)}
        }
        .task(id:catalogID) {
            guard !preview,!Task.isCancelled,let catalogID,hub.codexAccess.catalogID == catalogID else { return }
            catalog = nil
            do {
                let models = try await CodexPlanner.models()
                guard !Task.isCancelled,hub.codexAccess.catalogID == catalogID else {return}
                catalog = (catalogID,models,nil)
            } catch {
                guard !Task.isCancelled,hub.codexAccess.catalogID == catalogID else {return}
                if case CodexFailure.login(let login) = error {hub.codexAccess.loginFailed(login)}
                else { catalog = (catalogID,nil,"Couldn’t check Codex models or the account default. Try refreshing.") }
            }
        }
    }
}
