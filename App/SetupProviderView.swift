import AssistantCore
import SwiftUI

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
    }

    @Environment(\.colorScheme) private var scheme
    @State private var expanded: Section?
    @State private var editor: Editor?
    @State private var loginStatus: String?
    @State private var loginCheck = 0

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
    private var signedIn: Bool { loginStatus == "Ready with ChatGPT" }
    private var localModels: [AgentProfile] {
        profiles?.entries.filter { $0.runsLocally && $0.vision } ?? []
    }
    private var otherModels: [AgentProfile] {
        profiles?.entries.filter { !AgentProfile.reservedIDs.contains($0.id) } ?? []
    }

    private var localSummary: String {
        if let runtime = profiles?.selected?.runtime, !runtime.installed {
            return runtime.installing ? runtime.status : "Set up Qwen or connect a model on this Mac. No key needed."
        }
        return "Keep requests on this Mac without an API key or paid fallback."
    }

    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var hovered:Section?
    private var selection:Section? {
        guard let profiles else {return nil}
        if profiles.localOnly {return .local}
        if profiles.selected == .codex {return .codex}
        return profiles.selectedID == nil ? .openAI:.other
    }

    private var accountStatus:some View {
        HStack(spacing:8) {
            if signedIn {
                Image(systemName:"checkmark.circle.fill").foregroundStyle(Color(rgb:scheme == .dark ? 0x67dabb:0x167465))
                Text("Signed in").fontWeight(.semibold)
                Text("Codex CLI found on this Mac").foregroundStyle(colors.footnote)
            } else {
                if loginStatus==nil {ProgressView().controlSize(.small)}
                Text(loginStatus ?? "Checking Codex…").foregroundStyle(colors.footnote)
            }
            Spacer(minLength:0)
            Button("Check again") {loginStatus=nil;loginCheck+=1}
                .buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(colors.accent)
                .disabled(loginStatus==nil).accessibilityIdentifier("setup.codex.retry")
        }.font(.callout).padding(.vertical,4)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if let hub, hub.profiles.selected == .codex && !hub.profiles.localOnly {
                CodexModelPicker(hub: hub, session: session)
                Divider()
            }
            Grid(alignment:.leading,horizontalSpacing:10,verticalSpacing:10) {
                GridRow {
                    option(.codex,"ChatGPT plan","bubble.left.and.text.bubble.right.fill",0x8874d4,
                           "Use Codex without an API key.","Sent to OpenAI")
                    option(.openAI,"OpenAI API key","key.fill",0xd88b3e,
                           "Use a key saved in Keychain.","Billed by OpenAI")
                }
                GridRow {
                    option(.other,"Other providers","square.grid.2x2.fill",0x518bd0,
                           "Connect a compatible model.","Your chosen provider")
                    option(.local,"Fully local","laptopcomputer",0x329d90,
                           "Use Qwen, Ollama or LM Studio.","Stays on your Mac")
                }
            }
            accountStatus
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
            } else if selection == .local {
                hint(localSummary)
            }
        }
        .fontDesign(.rounded)
        .foregroundStyle(Color.primary)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: loginCheck) {
            loginStatus = nil
            let status = await CodexPlanner.status()
            guard !Task.isCancelled else { return }
            loginStatus = status
        }
        .sheet(item: $editor) { item in
            if item.hub === hub {
                AgentEditor(hub: item.hub, session: session, saved: item.profile)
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
            } else if section == .local,!selected,let local=localModels.first {
                choose(local,localOnly:true)
                local.runtime?.prewarm()
                expanded=local.runtime?.installed == true ? nil:.local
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
            }
            .padding(.horizontal,13).padding(.vertical,10)
            .frame(maxWidth:.infinity,minHeight:96,alignment:.topLeading)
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

    @ViewBuilder private var localSetup: some View {
        if localModels.isEmpty {
            hint("Add a local model that accepts images to use it on the main bar.")
            if profiles?.localOnly == false {
                Button("Use local only") { choose(nil, localOnly: true) }
                    .buttonStyle(SoftButton())
            }
        }
        ForEach(localModels) { model in
            HStack {
                Text(model.name).lineLimit(2).truncationMode(.middle)
                Spacer()
                useButton(model, localOnly: true)
            }
            if let runtime = model.runtime {
                if runtime.canInstall {
                    Button("Download Qwen and Stockfish · 1.05 GB") {
                        guard canChange else { return }
                        runtime.install()
                    }.buttonStyle(SoftButton())
                } else if !runtime.installed && !runtime.installing {
                    hint("Run tools/setup-local-models --download in the Cloudy project or add your own local model.")
                }
                if runtime.installed || runtime.installing || runtime.status != "On demand" {
                    hint(runtime.status)
                }
            }
        }
        Button("Add a local model…") { edit(nil) }.buttonStyle(SoftButton())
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
        }
    }

    @ViewBuilder private var openAISetup: some View {
        hint("OpenAI receives your requests and screen images.")
        if profiles?.localOnly == false {
            KeyPane(profile: store.profile, model: store.value("agent"))
                .id(store.profile)
            if profiles?.selectedID == nil { hint("Change the model in Settings → General.") }
        } else {
            hint("Select OpenAI to turn off Local only and set up your key.")
        }
        useButton(nil, localOnly: false)
    }

    @ViewBuilder private var otherSetup: some View {
        hint("Choose a provider, then fetch models or enter a model ID. The main bar needs a model that accepts images.")
        hint("Hosted providers can receive task text and screen images and may charge for use.")
        if let profiles, profiles.localOnly {
            if let current = profiles.selected, current.runsLocally {
                hint("Turn off Local only to fetch hosted models. Your main bar will keep using this Mac.")
                Button("Allow hosted providers") {
                    // Turning off Local only can restore a previous host. Keep the current
                    // local model until the user explicitly chooses another main bar.
                    choose(current, localOnly: false)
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
        if let model {
            guard model.vision, profiles.entries.contains(model),
                  !localOnly || model.runsLocally else { return }
            if model.id == AgentProfile.codex.id && !signedIn { return }
        }
        profiles.setLocalOnly(localOnly)
        // setLocalOnly reloads changes made in other windows. Never fall back
        // to a different host if the requested entry disappeared or changed.
        if let model, !profiles.entries.contains(model) {
            profiles.setLocalOnly(true)
            session.resetDestination()
            return
        }
        profiles.select(model?.id)
        session.resetDestination()
    }

    private func edit(_ model: AgentProfile?) {
        guard canChange, let hub else { return }
        editor = Editor(hub: hub, profile: model)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(colors.footnote)
            .fixedSize(horizontal: false, vertical: true)
    }
}
