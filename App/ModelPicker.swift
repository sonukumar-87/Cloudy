import SwiftUI
import AssistantCore

/// The only network trigger is an explicitly opened picker (or Refresh in it).
/// No request goes out on launch or just because Settings was opened.
struct ModelPicker: View {
    let store: SettingsStore
    let session: ComposerSession
    let role: String
    @Binding var selection: String
    @State private var visible = false
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Button { visible = true } label: {
            HStack(spacing:9) {
                Text(ModelCatalog.matches(selection,role:role) ? ModelCatalog.name(selection) : "Choose a compatible model").lineLimit(1).truncationMode(.middle)
                    .font(.system(size:14,weight:.medium,design:.rounded))
                Image(systemName:"chevron.down").font(.system(size:10,weight:.semibold))
                    .rotationEffect(.degrees(visible ? 180 : 0))
            }.padding(.horizontal,13).frame(height:31)
                .background(.white.opacity(hover || visible ? 0.22 : 0.001),in:Capsule())
                .contentShape(Capsule())
        }.buttonStyle(PearlControl()).frame(maxWidth:244,alignment:.trailing)
            .disabled(!session.allowsHostedRequests)
            .onHover { hover = $0 }.animation(.smooth(duration:0.17),value:hover)
            .accessibilityLabel("Choose " + (SettingsRegistry.rows[role]?.title ?? "model"))
            .accessibilityValue(selection)
            .help("Find models with your saved OpenAI key")
            .popover(isPresented:$visible,arrowEdge:.bottom) {
                if session.allowsHostedRequests {
                    ModelChoices(store:store,session:session,role:role,selection:$selection)
                        .environment(\.colorScheme,scheme)
                }
            }
    }
}

private struct ModelChoices: View {
    let store: SettingsStore
    let session: ComposerSession
    let role: String
    @Binding var selection: String
    @State private var search = ""
    @State private var list = ModelCatalog.presets
    @State private var loading = true
    @State private var refresh = 0
    @State private var message: String?
    @State private var hover: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private var colors: SurfaceColors { .init(scheme) }

    var body: some View {
        let ids = list.choices(for:role,search:search)
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) {
                Image(systemName:"magnifyingglass")
                TextField("Search models",text:$search).textFieldStyle(.plain).focused($focused)
                    .onSubmit {
                        if let exact = ids.first(where: { $0.lowercased() == search.lowercased() }) { choose(exact) }
                        else if ids.count == 1, let match = ids.first { choose(match) }
                    }
                if loading { ProgressView().controlSize(.small) }
                else {
                    Button { refresh += 1 } label: { Image(systemName:"arrow.clockwise") }
                        .help("Refresh model list").accessibilityLabel("Refresh model list")
                }
            }.padding(.horizontal,13).frame(height:34).background(.white.opacity(0.18),in:Capsule())
            Text(loading ? "Looking up your models…" : message ?? "\(ids.count) models · Suggested matches first")
                .font(.system(size:12,weight:.medium,design:.rounded)).foregroundStyle(colors.footnote)
                .fixedSize(horizontal:false,vertical:true)
            if ids.isEmpty {
                ContentUnavailableView("No matches",systemImage:"magnifyingglass")
            } else {
                ScrollView {
                    LazyVStack(spacing:3) {
                        ForEach(ids,id:\.self) { id in
                            Button { choose(id) } label: {
                                HStack {
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(ModelCatalog.name(id)).font(.system(size:14,weight:.medium,design:.rounded))
                                        if ModelCatalog.name(id) != id {
                                            Text(id).font(.system(size:11)).foregroundStyle(colors.footnote)
                                        }
                                    }.lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if selection == id { Image(systemName:"checkmark") }
                                }.padding(.horizontal,12).frame(minHeight:43)
                                    .background(.white.opacity(hover == id ? 0.24 : selection == id ? 0.15 : 0.001),
                                                in:RoundedRectangle(cornerRadius:13))
                                    .contentShape(Rectangle())
                            }.buttonStyle(PearlControl()).onHover { inside in hover = inside ? id : nil }
                        }
                    }
                }
            }
        }.padding(14).frame(width:340,height:370)
            .buttonStyle(.plain).foregroundStyle(colors.ink).background(CloudBackdrop())
            .task { await Task.yield(); focused = true }
            .onExitCommand { dismiss() }
            .task(id:refresh) { await discover() }
    }
    private func choose(_ id:String) {
        guard session.allowsHostedRequests, store.allowed(id,for:role),
              list.choices(for:role,search:search).contains(id) else {return}
        selection = id
        dismiss()
    }
    private func discover() async {
        guard session.allowsHostedRequests, !Task.isCancelled else { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let result = try await CredentialVault(profile:store.profile).models()
            try Task.checkCancellation()
            guard session.allowsHostedRequests else { return }
            if !result.ids.isEmpty {
                list = result
                message = nil
            } else {
                let status = result.access.authenticated ? "No models listed." : result.access.message
                message = status + (list.access.authenticated ? " Showing previous results." : " Showing presets.")
            }
        } catch is CancellationError { return }
        catch { message = "Model list unavailable. Showing presets." }
    }
}
