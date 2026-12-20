import AssistantCore
import SwiftUI

extension LocalModelInstallation {
    func title(for download: Download) -> String {
        let retry = self != .idle && self != .installedStockfish
        switch download {
        case .both: return retry ? "Retry Qwen and Stockfish" : "Download Qwen and Stockfish · 1.05 GB"
        case .qwen: return retry ? "Retry Qwen only · 967 MB" : "Download Qwen only · 967 MB"
        case .stockfish: return retry ? "Retry Stockfish only · 82 MB" : "Download Stockfish only · 82 MB"
        }
    }
}

extension LocalModelServer {
    func installTitle(for download: LocalModelInstallation.Download) -> String {
        if download == .qwen && offersQwenRepair { return "Repair Qwen · Download up to 967 MB" }
        return installation.title(for: download)
    }

    var installationNotice: String? {
        // A manual repair can change which component is missing between visits.
        switch installation {
        case .idle, .downloading(.both), .downloading(.qwen): nil
        case .downloading(.stockfish): "Downloading and checking Stockfish…"
        case .installedStockfish where download == .stockfish || download == .both: nil
        case .installedStockfish: "Stockfish is installed."
        case .failedToStart: "Couldn’t start the local installer."
        case .missing(let component) where download != component: nil
        case .missing(.stockfish): "Qwen is installed. Stockfish is missing."
        case .missing(.qwen): "Stockfish is installed. Qwen is missing."
        case .missing(.both): "Download failed. Check your connection and free space."
        case .unverified(.stockfish): "Stockfish verification failed. You can keep using Qwen."
        case .unverified: "The installer couldn’t verify all the requested files. Try again."
        }
    }
}

/// Show the transfer size before downloading. The planning model works
/// independently of the optional chess engine.
struct LocalDownloadButtons: View {
    let runtime: LocalModelServer
    let download: LocalModelInstallation.Download
    let start: (LocalModelInstallation.Download) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if download == .stockfish {
                    Text("Stockfish is optional and only used for chess.")
                } else if download == .both && runtime.installation == .idle {
                    Text("Start with **Download Qwen only**. Add Stockfish now or later for chess. Keep Cloudy open until verification finishes.")
                } else {
                    Text("Keep Cloudy open while it downloads and checks the files.")
                }
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(download.choices, id: \.self) { choice in
                Button(runtime.installTitle(for: choice)) { start(choice) }
                    .buttonStyle(SoftButton(primary: choice == .qwen))
                    .accessibilityIdentifier("setup.download." + String(describing: choice))
            }
        }
    }
}

/// Shared by Welcome and Agents. The parent supplies the card surface and scrolling.
@MainActor
struct SetupProviderView: View {
    let session: ComposerSession
    let store: SettingsStore

    private enum Section: String { case local, codex, openAI, other }
    private struct Editor: Identifiable {
        let id = UUID()
        let hub: AgentHub
        let profile: AgentProfile?
        let preset: ModelService
    }

    @Environment(\.colorScheme) private var scheme
    @State private var expanded: Section?
    @State private var editor: Editor?
    private var loginStatus:String? {
        guard let access=hub?.codexAccess,!access.checking else {return nil}
        return access.result?.message
    }

    init(session: ComposerSession, store: SettingsStore) {
        self.session = session
        self.store = store
    }

    private var colors: SurfaceColors { SurfaceColors(scheme) }
    private var hub: AgentHub? {
        guard let hub = session.hub, hub.owner == store.profile else { return nil }
        return hub
    }
    private var profiles: AgentProfiles? { hub?.profiles }
    private var canChange: Bool { session.mayChangeDestination && hub?.running == 0 }
    private var signedIn: Bool { hub?.codexAccess.ready == true }
    private var localModels: [AgentProfile] {
        profiles?.entries.filter { $0.runsLocally && $0.vision } ?? []
    }
    private var otherModels: [AgentProfile] {
        profiles?.entries.filter { !AgentProfile.reservedIDs.contains($0.id) } ?? []
    }

    private func mainBarName(_ profiles: AgentProfiles) -> String {
        guard let model = profiles.selected else {
            return profiles.localOnly ? "Choose a local vision model" : "OpenAI · " + store.value("agent")
        }
        if let runtime = model.runtime {
            let missing = !runtime.installed && !runtime.installing && runtime.status == "On demand"
            return model.name + " · " + (missing ? "Setup needed" : runtime.status)
        }
        if model == .codex || model.name == model.model { return model.name }
        return model.name + " · " + model.model
    }

    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered:Section?
    private var selection:Section? {
        guard let profiles else {return nil}
        if profiles.localOnly {return .local}
        if profiles.selected == .codex {return .codex}
        // Qwen is still the planner with hosts allowed, but neither the
        // Fully local policy nor an Other providers entry is selected.
        if profiles.selected?.managedQwen == true { return nil }
        return profiles.selectedID == nil ? .openAI:.other
    }

    private var accountStatus:some View {
        HStack(spacing:8) {
            if signedIn {
                Image(systemName:"checkmark.circle.fill").foregroundStyle(Color(rgb:scheme == .dark ? 0x67dabb:0x167465))
                Text("ChatGPT signed in").fontWeight(.semibold)
                Text(selection == .codex ? "Codex in use" : "Codex available")
                    .foregroundStyle(colors.footnote)
            } else {
                if loginStatus==nil {ProgressView().controlSize(.small)}
                Text(loginStatus ?? "Checking Codex…").foregroundStyle(colors.footnote)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:0)
            Button("Check again") {if let hub {Task {await hub.codexAccess.check()}}}
                .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(colors.accent)
                .fixedSize()
                .disabled(loginStatus==nil).accessibilityIdentifier("setup.codex.retry")
        }.font(.callout).padding(.vertical,4)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if let hub, hub.profiles.selected == .codex && !hub.profiles.localOnly {
                CodexModelPicker(hub: hub, session: session)
                Divider()
            }
            ProviderGrid {
                option(.codex,"ChatGPT plan","bubble.left.and.text.bubble.right.fill",0x8874d4,
                       "Use Codex without an API key.","Sent to OpenAI")
                option(.openAI,"OpenAI API key","key.fill",0xd88b3e,
                       "Use a key saved in Keychain.","Billed by OpenAI")
                option(.other,"Other providers","square.grid.2x2.fill",0x518bd0,
                       "Use OpenRouter or a compatible service.","Your chosen provider")
                option(.local,"Fully local","laptopcomputer",0x329d90,
                       "Use Qwen, Ollama or LM Studio.","Block hosted providers")
            }
            if let profiles {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Main bar · " + mainBarName(profiles))
                        .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("setup.currentModel")
                    hint(profiles.localOnly
                         ? "Local only is on. Hosted models and paid speech are blocked."
                         : "Local only is off. Hosted providers are allowed.")
                    if expanded != .local, let runtime = profiles.selected?.runtime {
                        if let notice = runtime.installationNotice { hint(notice) }
                        if expanded == nil, profiles.localOnly, let download = runtime.download {
                            downloads(runtime, download)
                        } else if runtime.offersQwenRepair {
                            hint("Open Fully local to verify and repair Qwen.")
                        }
                    }
                    if let current = profiles.selected, current.runsLocally && !current.managedQwen {
                        hint("This server runs on your Mac. Check that it doesn’t forward requests to a cloud service.")
                    }
                }
            }
            if expanded == .codex || (expanded == nil && selection == .codex) {
                accountStatus
            }
            if hub != nil && !canChange && profiles?.selected != .codex {hint("Finish active tasks and stop listening to change models.")}
            if let section=expanded {
                VStack(alignment:.leading,spacing:9) {
                    switch section {
                    case .codex:codexSetup
                    case .local:localSetup
                    case .openAI:openAISetup
                    case .other:otherSetup
                    }
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .disabled(!canChange)
            } else if selection == .codex {
                hint("Cloudy uses your ChatGPT plan for requests and screen images. Plan limits apply. Speech is configured separately in Voice.")
            }
        }
        .fontDesign(.rounded)
        .foregroundStyle(Color.primary)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: hub.map(ObjectIdentifier.init)) {
            if let hub {await hub.codexAccess.check(ifNeeded:true)}
        }
        .sheet(item: $editor) { item in
            if item.hub === hub {
                AgentEditor(hub: item.hub, session: session, saved: item.profile, preset: item.preset)
                    .disabled(!canChange)
                    .safeAreaInset(edge: .top) {
                        if !canChange {
                            HStack {
                                hint("Finish active tasks to continue editing.")
                                Spacer()
                                Button("Cancel") { editor = nil }
                            }.padding()
                        }
                    }
            }
        }
        .onChange(of: hub.map(ObjectIdentifier.init)) { _, _ in
            editor = nil
            expanded = nil
        }
    }

    private func option(_ section:Section,_ title:String,_ symbol:String,_ hue:Int,
                        _ detail:String,_ destination:String)->some View {
        let selected=selection==section
        let over=hovered==section
        let shape=RoundedRectangle(cornerRadius:16,style:.continuous)
        return Button {
            if section == .codex,signedIn {
                if !selected {choose(.codex,localOnly:false)}
                expanded=nil
            } else if section == .local, !selected, let profiles, !localModels.isEmpty {
                guard canChange, profiles.setLocalOnly(true) else { return }
                session.resetDestination()
                let runtime = profiles.selected?.runtime
                runtime?.prewarm()
                expanded = runtime?.installed == true && runtime?.download == nil ? nil : .local
            } else {
                expanded=expanded==section ? nil:section
            }
        } label: {
            VStack(alignment:.leading,spacing:5) {
                HStack(spacing:6) {
                    RowSymbol(name:symbol,hue:hue)
                    Text(title).font(.body.weight(.semibold)).fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:0)
                    Image(systemName:selected ? "checkmark.circle.fill":"circle")
                        .foregroundStyle(selected ? colors.accent:colors.footnote.opacity(0.42))
                }
                Text(detail).foregroundStyle(colors.footnote).font(.callout).fixedSize(horizontal:false,vertical:true)
                Text(destination).font(.callout.weight(.medium))
                    .fixedSize(horizontal:false,vertical:true)
            }
            .fixedSize(horizontal:false,vertical:true)
            .padding(.horizontal,13).padding(.vertical,10)
            .frame(maxWidth:.infinity,minHeight:96,maxHeight:.infinity,alignment:.topLeading)
            .background((selected ? colors.accent:Color.primary).opacity(selected ? 0.11:(over ? 0.064:0.025)),in:shape)
            .overlay(shape.strokeBorder(selected ? colors.accent:colors.rule,lineWidth:selected ? 1.65:1))
            .scaleEffect(over && !reduced ? 1.009:1)
            .animation(reduced ? nil:.smooth(duration:0.16),value:over)
            .animation(reduced ? nil:.smooth(duration:0.16),value:selected)
            .contentShape(shape)
        }
        .buttonStyle(PearlControl())
        .onHover{over in if over {hovered=section} else if hovered==section {hovered=nil}}
        .disabled(!canChange || (section == .codex && loginStatus==nil))
        .accessibilityLabel(title)
        .accessibilityHint(detail+" "+destination)
        .accessibilityValue(selected ? "Selected":"")
        .accessibilityIdentifier("setup."+section.rawValue)
    }

    private func downloads(_ runtime: LocalModelServer, _ next: LocalModelInstallation.Download) -> some View {
        LocalDownloadButtons(runtime: runtime, download: next) { requested in
            guard canChange else { return }
            runtime.install(requested, session: session)
        }.disabled(!canChange)
    }

    @ViewBuilder private var localSetup: some View {
        if localModels.isEmpty {
            hint("Add a local model that accepts images to use it on the main bar.")
            if profiles?.localOnly == false {
                Button("Use local only") {
                    guard canChange, profiles?.setLocalOnly(true) == true else { return }
                    session.resetDestination()
                }
                    .buttonStyle(SoftButton())
            }
        }
        ForEach(localModels) { model in
            HStack {
                Text(model.name).lineLimit(2).truncationMode(.middle)
                Spacer()
                useButton(model, localOnly: true)
            }
            if model == .onDevice, profiles?.selected != model {
                hint("Click “Use local only” here to switch planners. Downloading alone keeps your current choice.")
            }
            if let runtime = model.runtime {
                if let notice = runtime.installationNotice { hint(notice) }
                if let download = runtime.download {
                    downloads(runtime, download)
                } else if !runtime.installed && !runtime.installing {
                    hint(InstallLocations.packaged ? "The model installer is unavailable. Check your Cloudy installation or add another local model." : "Run tools/setup-local-models --download in the Cloudy project or add your own local model.")
                }
                if runtime.installed || runtime.installing || runtime.status != "On demand" {
                    hint(runtime.status)
                }
            }
        }
        Button("Add a local model…") { edit(nil) }.buttonStyle(SoftButton())
        HStack(spacing: 16) {
            Link("Get Ollama", destination: URL(string: "https://ollama.com/download/mac")!)
            Link("Get LM Studio", destination: URL(string: "https://lmstudio.ai/download")!)
        }.font(.callout)
    }

    @ViewBuilder private var codexSetup: some View {
        hint("Codex counts toward your ChatGPT plan’s usage limits. OpenAI receives your requests and screen images.")
        if signedIn {
            if let codex = profiles?.entries.first(where: { $0.id == AgentProfile.codex.id }) {
                if profiles?.localOnly == true { hint("Choosing Codex turns off Local only.") }
                useButton(codex, localOnly: false)
            } else {
                hint("Codex isn’t available in this profile.")
            }
        } else if loginStatus != nil {
            hint("Install the Codex CLI if needed. Run this in Terminal and sign in with ChatGPT.")
            Text("codex login").font(.body.monospaced()).textSelection(.enabled)
            Link("Get Codex CLI", destination: URL(string: "https://developers.openai.com/codex/cli/")!)
        }
    }

    @ViewBuilder private var openAISetup: some View {
        hint("OpenAI receives your requests and screen images.")
        if profiles?.localOnly == false {
            KeyPane(profile: store.profile, model: store.value("agent"), provider: profiles?.selectedID)
                .id(store.profile)
            if profiles?.selectedID == nil { hint("Change the model in Settings → General.") }
        } else {
            hint("Select OpenAI to turn off Local only and set up your key.")
        }
        useButton(nil, localOnly: false)
    }

    @ViewBuilder private var otherSetup: some View {
        if profiles?.localOnly == false {
            Button("Add OpenRouter…") { edit(nil, preset: .router) }
                .buttonStyle(SoftButton(primary: true))
                .accessibilityIdentifier("setup.other.addOpenRouter")
            hint("Browse OpenRouter’s public models without a key. You’ll need an OpenRouter API key to save and use a model.")
        }
        hint("Choose a provider, then fetch models or enter a model ID. The main bar needs a model that accepts images.")
        hint("Hosted providers can receive task text and screen images and may charge for use.")
        if let profiles, profiles.localOnly {
            if profiles.selected?.runsLocally == true {
                hint("Allow hosted models without changing your main bar model. Speech stays on this Mac.")
                Button("Allow hosted providers") {
                    guard canChange, profiles.setLocalOnly(false) else { return }
                    session.resetDestination()
                }.buttonStyle(SoftButton()).accessibilityIdentifier("setup.other.allowHosted")
            } else {
                hint("Local only is on. Choose a main bar model above before enabling hosted setup.")
            }
        }
        Button(profiles?.localOnly == true ? "Add local model…" : "Add model…") { edit(nil) }
            .buttonStyle(SoftButton()).accessibilityIdentifier("setup.other.add")
        ForEach(otherModels) { model in
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name).font(.body.weight(.medium)).lineLimit(2)
                    Text((model.runsLocally ? "Local" : "Hosted") + " · " + (model.vision ? model.model : "Text only"))
                        .font(.callout).foregroundStyle(colors.footnote).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button("Edit") { edit(model) }.buttonStyle(SoftButton())
                    .accessibilityLabel("Edit " + model.name)
                    .disabled(profiles?.localOnly == true && !model.runsLocally)
                if model.vision {
                    useButton(model, localOnly: model.runsLocally && profiles?.localOnly == true)
                }
            }
        }
    }

    @ViewBuilder private func useButton(_ model: AgentProfile?, localOnly: Bool) -> some View {
        if let profiles, profiles.localOnly == localOnly && profiles.selectedID == model?.id {
            Label("Selected", systemImage: "checkmark.circle.fill")
                .font(.callout.weight(.medium)).foregroundStyle(colors.accent).fixedSize()
        } else {
            Button(localOnly ? "Use local only" : "Use for main bar") { choose(model, localOnly: localOnly) }
                .buttonStyle(SoftButton(primary: true))
                .fixedSize()
                .accessibilityLabel("Use " + (model?.name ?? "OpenAI") + " for the main bar")
        }
    }

    private func choose(_ model: AgentProfile?, localOnly: Bool) {
        guard canChange, let profiles else { return }
        guard model != .codex || signedIn else { return }
        guard profiles.choose(model, localOnly: localOnly) else { return }
        session.resetDestination()
    }

    private func edit(_ model: AgentProfile?, preset: ModelService = .ollama) {
        guard canChange, let hub else { return }
        guard !hub.profiles.localOnly || (model?.runsLocally ?? preset.local) else { return }
        editor = Editor(hub: hub, profile: model, preset: preset)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(colors.footnote)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Measure each option at the width it will actually receive. A two-line title
/// or a longer billing label must grow the entire row, including its hit area.
struct ProviderGrid: Layout {
    static let spacing: CGFloat = 10
    static func columns(for width: CGFloat) -> Int {
        width >= 2 * 166 + spacing ? 2 : 1
    }

    private func frames(_ width: CGFloat, _ cards: Subviews) -> [CGRect] {
        let columns = Self.columns(for: width)
        let cardWidth = max(0, (width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns))
        var result = [CGRect]()
        var y: CGFloat = 0
        for first in stride(from: 0, to: cards.count, by: columns) {
            let indices = first..<min(first + columns, cards.count)
            let height = indices.map {
                cards[$0].sizeThatFits(.init(width: cardWidth, height: nil)).height
            }.max() ?? 0
            for i in indices {
                let x = CGFloat(i - first) * (cardWidth + Self.spacing)
                result.append(CGRect(x: x, y: y, width: cardWidth, height: height))
            }
            y += height + Self.spacing
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 490
        return CGSize(width: width, height: frames(width, subviews).last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (card, frame) in zip(subviews, frames(bounds.width, subviews)) {
            card.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}
