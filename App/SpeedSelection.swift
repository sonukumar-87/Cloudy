import SwiftUI
import AssistantCore

struct SpeedSelection: View {
    let store:SettingsStore
    @State private var target:ComposerOption?
    @Environment(\.skyScale) private var scale
    var body: some View {
        PearlSegment(items:["Standard","Fast","Ultrafast"],value:Binding(
            get:{ store.value("speed") },
            set:{ choice in
                if store.allowed(choice,for:"speed") {
                    _ = store.set("speed",choice)
                } else { target = ComposerOption(rawValue:choice) }
            }),available:{ _ in true })
        .frame(width:244 * scale)
        .popover(item:$target,arrowEdge:.bottom) { tier in
            SpeedModels(store:store,tier:tier,back:{ target = nil },finished:{ target = nil })
                .padding(14).frame(width:310,height:274)
                .background(CloudBackdrop()).environment(\.colorScheme,.dark)
        }
    }
}

/// A tier unavailable on the current model leads to an explicit choice.
/// Only ids returned by the user's API project can be selected here.
struct SpeedModels: View {
    let store:SettingsStore
    let tier:ComposerOption
    let back:()->Void
    let finished:()->Void
    @State private var choices:[String] = []
    @State private var message = "Checking model access…"
    @State private var hovered:String?

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Button(action:back) {
                    Image(systemName:"chevron.left").frame(width:24,height:24).contentShape(Rectangle())
                }.accessibilityLabel("Back")
                Text(tier.rawValue + " models").font(.system(size:14,weight:.semibold))
                Spacer()
            }
            Text("Choose a model to switch from \(ModelCatalog.name(store.value("agent"))). Higher API rates apply.")
                .font(.system(size:11.5,weight:.medium)).foregroundStyle(.white.opacity(0.80))
                .fixedSize(horizontal:false,vertical:true)
            if choices.isEmpty {
                Text(message).font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                    .padding(.top,8)
                Spacer(minLength:0)
            } else {
                ScrollView {
                    VStack(spacing:1) {
                        ForEach(choices,id:\.self) { id in
                            Button {
                                if store.selectSpeed(tier.rawValue,model:id,available:choices) {
                                    SelectionAudio.shared.play(.change,enabled:store.enabled("effectSound"))
                                    finished()
                                }
                            } label: {
                                HStack {
                                    Text(ModelCatalog.name(id)).font(.system(size:13,weight:.medium))
                                    Spacer()
                                    Image(systemName:"arrow.up.right").font(.system(size:11))
                                }.padding(.horizontal,10).frame(height:30).contentShape(Rectangle())
                                    .background(.white.opacity(hovered == id ? 0.18 : 0.065),in:RoundedRectangle(cornerRadius:10))
                            }.onHover { inside in
                                if inside { hovered = id } else if hovered == id { hovered = nil }
                            }.accessibilityLabel("Use \(ModelCatalog.name(id)) with \(tier.rawValue)")
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
            }
        }
        .buttonStyle(PearlControl()).foregroundStyle(.white).fontDesign(.rounded)
        .task(id:tier) {
            do {
                let result = try await CredentialVault(profile:store.profile).models()
                try Task.checkCancellation()
                choices = ModelSpeed.supported(tier.rawValue,available:result.ids)
                if choices.isEmpty {
                    message = result.access.authenticated ? "No compatible model is listed for this API key." : result.access.message
                }
            } catch is CancellationError { return }
            catch { message = "Check the API key in Settings and try again." }
        }
    }
}
