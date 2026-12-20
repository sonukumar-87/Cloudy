import AssistantCore
import SwiftUI

enum ModelService:String,CaseIterable,Identifiable {
    case ollama="Ollama", studio="LM Studio", llama="llama.cpp", router="OpenRouter", gemini="Gemini", groq="Groq", deepseek="DeepSeek", custom="Other compatible service"
    var id:String {rawValue}
    var base:String {
        switch self {
        case .ollama:"http://127.0.0.1:11434/v1"
        case .studio:"http://127.0.0.1:1234/v1"
        case .llama:"http://127.0.0.1:8080/v1"
        case .router:CompatibleEndpoint.openRouterBaseURL
        case .gemini:"https://generativelanguage.googleapis.com/v1beta/openai"
        case .groq:"https://api.groq.com/openai/v1"
        case .deepseek:"https://api.deepseek.com"
        case .custom:""
        }
    }
    var local:Bool {[Self.ollama,.studio,.llama].contains(self)}
}

@MainActor struct AgentEditor:View {
    let hub:AgentHub
    let session:ComposerSession
    let saved:AgentProfile?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var entry:AgentProfile
    @State private var service:ModelService
    @State private var key=""
    @State private var fetched:CompatibleEndpoint.Catalog?
    @State private var search=""
    @State private var issue:String?
    @State private var picking=false
    @State private var operation:Task<Void,Never>?
    @State private var removing=false
    @State private var pending=false
    @State private var useOnDesktop=false
    private var colors:SurfaceColors {SurfaceColors(scheme)}
    private var host:String {entry.baseURL.trimmingCharacters(in:.whitespacesAndNewlines)}
    private var endpoint:CompatibleEndpoint? {try? .init(baseURL:host)}
    private var keyless:Bool {endpoint?.isLocal == true}
    private var publicCatalog:Bool {endpoint?.isOpenRouter == true}
    private var catalog:[String] {
        guard let fetched else {return []}
        return entry.vision ? fetched.images : fetched.text
    }
    // Manual IDs can be absent from the catalog. Only block a known conflict.
    static func imageMismatch(model:String, vision:Bool, endpoint:CompatibleEndpoint?,
                              catalog:CompatibleEndpoint.Catalog?) -> Bool {
        guard vision, endpoint?.isOpenRouter == true, let catalog else { return false }
        let id = model.trimmingCharacters(in:.whitespacesAndNewlines)
        return catalog.text.contains(id) && !catalog.images.contains(id)
    }
    private var modelMismatch:Bool {
        Self.imageMismatch(model:entry.model, vision:entry.vision, endpoint:endpoint, catalog:fetched)
    }
    private var canSave:Bool {
        !busy && !inUse && !entry.model.isEmpty && endpoint != nil && !needsKey && !modelMismatch
            && (!isSelected || entry.vision) && (!hub.profiles.localOnly || keyless)
    }
    private var sameHost:Bool {saved?.baseURL == host && saved != nil}
    private var isSelected:Bool {saved != nil && saved?.id==hub.profiles.selectedID}
    private var options:[String] {search.isEmpty ? catalog:catalog.filter{$0.localizedCaseInsensitiveContains(search)}}
    private var needsKey:Bool {!keyless && key.isEmpty && !sameHost}
    private var busy:Bool {operation != nil}
    private var inUse:Bool {
        (isSelected && !session.mayChangeDestination) || hub.tasks.contains{$0.active && $0.profileID==entry.id}
    }
    init(hub:AgentHub,session:ComposerSession,saved:AgentProfile?,preset:ModelService = .ollama){
        self.hub=hub
        self.session=session
        self.saved=saved
        let initial = hub.profiles.localOnly && !preset.local ? ModelService.ollama : preset
        _entry=State(initialValue:saved ?? AgentProfile(name:initial == .router ? initial.rawValue:"",baseURL:initial.base,model:""))
        _service=State(initialValue:saved.map{ model in ModelService.allCases.first{$0.base==model.baseURL} ?? .custom } ?? initial)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Image(systemName:keyless && !entry.cloudTag ? "laptopcomputer" : "cloud").font(.title2)
                Text(saved==nil ? (service == .router ? "Add OpenRouter":"Add a model"):"Edit model").font(.title2.bold())
                Spacer()
                if busy {ProgressView().controlSize(.small)}
            }
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        Text("Provider").font(.headline)
                        Spacer()
                        Picker("Provider",selection:$service) {
                            ForEach(ModelService.allCases.filter{!hub.profiles.localOnly || $0.local || $0 == .custom}) { item in
                                if item == .router || item == .custom {Divider()}
                                Text(item.rawValue).tag(item)
                            }
                        }.labelsHidden().fixedSize()
                    }
                    .onChange(of:service) { previous,next in
                        if previous == .router && saved == nil && entry.name == previous.rawValue {entry.name=""}
                        entry.baseURL=next.base
                        entry.vision=next != .deepseek
                        key=""
                        invalidate()
                    }
                    TextField("Name, e.g. Desk helper",text:$entry.name).accessibilityLabel("Model nickname")
                    if service == .custom {
                        TextField("OpenAI-compatible base URL",text:$entry.baseURL)
                            .accessibilityLabel("Base URL")
                    } else {
                        Text(entry.baseURL).font(.callout.monospaced()).foregroundStyle(colors.footnote)
                    }
                    if keyless {
                        Text("Start the model server on this Mac first. Choose a downloaded vision model, such as Qwen VL, for screen tasks. Cloud models listed by a local server may still use the internet.")
                            .font(.callout)
                        if entry.cloudTag {
                            Label("This model uses cloud inference. Its service can receive the selected screen or text.",systemImage:"cloud.fill")
                                .font(.callout.weight(.medium)).fixedSize(horizontal:false,vertical:true)
                        }
                    } else if endpoint != nil {
                        SecureField(sameHost ? "Leave blank to keep the saved key" : "API key for this provider",text:$key)
                            .accessibilityLabel("Provider API key")
                        Text(publicCatalog
                             ? "Fetch the public catalog without sending a key. Saving and using a model requires an OpenRouter key in this Mac’s Keychain."
                             : "The key goes only to the address above and is saved in this Mac’s Keychain. Your OpenAI key stays separate.")
                            .font(.callout)
                    } else {
                        Text("Use an HTTPS API base or http://127.0.0.1 with a port and API path. Leave keys out of the address.")
                            .font(.callout)
                    }
                    HStack {
                        Text("Model").font(.headline)
                        Spacer()
                        Button(fetched == nil ? "Fetch models":"Refresh models",action:fetch)
                            .buttonStyle(SoftButton()).disabled(endpoint==nil || (needsKey && !publicCatalog) || (hub.profiles.localOnly && !keyless))
                            .accessibilityIdentifier("agents.fetch")
                    }
                    if !catalog.isEmpty {
                        Button {
                            picking.toggle()
                        } label: {
                            HStack {
                                Text(entry.model.isEmpty ? "Choose from \(catalog.count) models":entry.model)
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName:picking ? "chevron.up":"chevron.down")
                            }.padding(.horizontal,11).padding(.vertical,8)
                                .background(colors.rule,in:RoundedRectangle(cornerRadius:11))
                        }.buttonStyle(.plain)
                        if picking {
                            TextField("Filter models",text:$search)
                            if options.isEmpty {Text("No matching models.").font(.callout)}
                            ScrollView {
                                LazyVStack(alignment:.leading,spacing:1) {
                                    ForEach(options,id:\.self) { model in
                                        AgentModelOption(label:model,selected:entry.model==model) {
                                            entry.model=model
                                            picking=false
                                            search=""
                                            issue=nil
                                        }
                                    }
                                }
                            }.frame(height:min(162,CGFloat(options.count)*32))
                        }
                    }
                    if publicCatalog && fetched != nil && catalog.isEmpty {
                        Text("No matching models in the public catalog. Change the image setting or enter a model ID.").font(.callout)
                    }
                    if publicCatalog || catalog.isEmpty || picking {
                        TextField("Or enter an exact model ID",text:$entry.model)
                            .accessibilityLabel("Model ID")
                    }
                    Toggle("Model accepts images",isOn:$entry.vision).toggleStyle(.switch).disabled(isSelected)
                        .onChange(of:entry.vision) {_,enabled in
                            if !enabled {useOnDesktop=false}
                            if publicCatalog,let fetched {
                                let previous=enabled ? fetched.text:fetched.images
                                if previous.contains(entry.model) && !catalog.contains(entry.model) {entry.model=""}
                                search=""
                                picking=true
                            }
                        }
                    if modelMismatch {
                        Text(isSelected
                             ? "OpenRouter lists this model as text-only. Choose a model that accepts images for the main bar."
                             : "OpenRouter lists this model as text-only. Choose another model or turn off “Model accepts images” to use it in a window.")
                            .font(.callout.weight(.medium)).foregroundStyle(colors.accent)
                    } else if isSelected && !entry.vision {
                        Text("Select a different model for the main bar before changing this entry to a text-only service.")
                            .font(.callout.weight(.medium))
                    }
                    Text(entry.vision ? "Desktop requests include the active display. A window agent shares just its selected window." :
                         "Text-only models can work with accessibility rows in a selected window. They receive no images.")
                        .font(.callout)
                    if !isSelected && entry.vision && !modelMismatch && session.mayChangeDestination {
                        Toggle("Use for the main bar",isOn:$useOnDesktop)
                    }
                    if let issue {Text(issue).font(.callout.bold()).foregroundStyle(colors.accent).textSelection(.enabled)}
                    if inUse {Text("Finish this model’s current work before editing it.").font(.callout)}
                }.disabled(busy).frame(maxWidth:.infinity,alignment:.leading).padding(.trailing,6)
                    .fixedSize(horizontal:false,vertical:true)
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                if saved != nil {
                    Button("Remove",role:.destructive) {removing=true}.buttonStyle(SoftButton())
                        .disabled(busy || inUse || isSelected)
                    if isSelected {
                        Text("Choose another main bar model before removing this one.")
                            .font(.caption).foregroundStyle(colors.footnote)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }
                Spacer()
                Button("Cancel"){operation?.cancel();key="";dismiss()}.buttonStyle(SoftButton())
                    .disabled(pending).keyboardShortcut(.cancelAction)
                Button("Save",action:save).buttonStyle(SoftButton(primary:true))
                    .disabled(!canSave)
                    .accessibilityIdentifier("agents.save")
            }
        }
        .textFieldStyle(.roundedBorder).fontDesign(.rounded).padding(23)
        .frame(minWidth:420,idealWidth:470,maxWidth:510,minHeight:350,idealHeight:535,maxHeight:610)
        .background(CloudBackdrop()).foregroundStyle(colors.ink)
        .onChange(of:entry.baseURL) {_,_ in key="";invalidate()}
        .onChange(of:key) {_,_ in
            if !publicCatalog && fetched != nil {fetched=nil;picking=false;issue=nil}
        }
        .onDisappear {operation?.cancel();key=""}
        .interactiveDismissDisabled(pending)
        .confirmationDialog("Remove this model and its saved key?",isPresented:$removing) {
            Button("Remove",role:.destructive) {delete()}
            Button("Cancel",role:.cancel) {}
        }
    }

    private func invalidate() {fetched=nil;picking=false;search="";entry.model="";issue=nil}
    private func fetch() {
        guard let endpoint,!busy else {return}
        guard !hub.profiles.localOnly || endpoint.isLocal else {issue="Choose a server on this Mac.";return}
        issue=nil
        operation=Task {
            defer {operation=nil}
            do {
                let token:String?
                if endpoint.isLocal || endpoint.isOpenRouter {token=nil}
                else if !key.isEmpty {try CredentialVault.validate(key);token=key}
                else {token=try await hub.profiles.key(for:entry)}
                guard !hub.profiles.localOnly || endpoint.isLocal else {return}
                let choices=try await endpoint.catalog(key:token)
                try Task.checkCancellation()
                guard self.endpoint == endpoint,!hub.profiles.localOnly || endpoint.isLocal else {return}
                fetched=choices
                picking=true
                search=""
                if !endpoint.isOpenRouter && choices.text.isEmpty {issue="This server reports no loaded models."}
            } catch {
                if !Task.isCancelled {issue=WindowAgent.reason(error)}
            }
        }
    }
    private func save() {
        guard canSave,let endpoint else {return}
        var item=entry
        item.baseURL=endpoint.baseURL
        guard !hub.profiles.localOnly || item.runsLocally else {issue="Choose a model that runs on this Mac.";return}
        if item.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {item.name=item.model}
        pending=true
        let reset=isSelected || useOnDesktop
        operation=Task {
            defer {operation=nil;pending=false}
            do {
                try await hub.profiles.save(item,newKey:keyless || key.isEmpty ? nil : key)
                if useOnDesktop && session.mayChangeDestination && item.vision {hub.profiles.select(item.id)}
                if reset {session.resetDestination()}
                key=""
                dismiss()
            } catch {issue=WindowAgent.reason(error)}
        }
    }
    private func delete() {
        guard let saved,!busy,!inUse,!isSelected else {return}
        pending=true
        operation=Task {
            defer {operation=nil;pending=false}
            do {
                try await hub.profiles.remove(saved.id)
                key=""
                dismiss()
            } catch {issue=WindowAgent.reason(error)}
        }
    }
}

private struct AgentModelOption:View {
    let label:String
    let selected:Bool
    let choose:()->Void
    @State private var hovered=false
    var body: some View {
        Button(action:choose) {
            HStack {
                Text(label).lineLimit(1).truncationMode(.middle)
                Spacer()
                if selected {Image(systemName:"checkmark")}
            }.padding(.horizontal,10).frame(height:31)
                .background(Color.accentColor.opacity(hovered ? 0.16:selected ? 0.1:0),in:RoundedRectangle(cornerRadius:9))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover{hovered=$0}
    }
}
