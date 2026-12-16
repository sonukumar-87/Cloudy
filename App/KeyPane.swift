import AssistantCore
import SwiftUI

struct KeyPane: View {
    let vault: CredentialVault
    let model: String
    let compact: Bool
    let speech: SpeechKeyUse?
    @State private var loaded = false
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var state: KeyState = .empty
    @State private var draft = ""
    @State private var passed = false
    @State private var notice: String?
    @State private var checking = false
    @State private var confirmRemove = false
    @State private var operation: Task<Void, Never>?

    init(profile: UUID, model: String, compact: Bool = false, speech: SpeechKeyUse? = nil) {
        self.speech = speech
        self.compact = compact
        vault = CredentialVault(profile: profile)
        self.model = model
    }

    private var status: String {
        if let notice { return notice }
        switch state {
        case .empty: return "No key saved. You can set up the app offline."
        case .present: return "Saved in Keychain. Enter a new key to replace it."
        case .locked: return "Unlock the Keychain on this Mac to continue."
        case .unavailable: return "Keychain isn’t available. Try again after unlocking your Mac."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing:12) {
                if compact { RowSymbol(name:"key.fill",hue:0xefa42e) }
                else { Image(systemName:"key").font(.system(size:16,weight:.medium)).frame(width:34,height:34) }
                VStack(alignment:.leading,spacing:3) {
                    Text(compact && speech == nil ? "API key" : "OpenAI API key").font(.system(size:15,weight:.medium,design:.rounded))
                    if compact && !expanded && state != .present {
                        Text(speech?.status(loaded ? state : nil) ?? (state == .empty ? "Offline setup available" : status))
                            .foregroundStyle(.secondary).font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                            .accessibilityIdentifier("key.status")
                    }
                }
                Spacer()
                if compact {
                    if state == .present && !expanded {
                        Label("Saved",systemImage:"checkmark")
                            .font(.system(size:12.5,weight:.semibold,design:.rounded))
                            .foregroundStyle(.primary).padding(.horizontal,10).frame(height:27)
                            .background(Color.mint.opacity(0.21),in:Capsule())
                            .accessibilityLabel("Saved in Keychain").accessibilityIdentifier("key.status")
                    }
                    Button(expanded ? "Close" : state == .present ? "Manage" : "Add key") {
                        if expanded { cancel() }
                        withAnimation(reduced ? nil : .easeOut(duration:0.16)) { expanded.toggle() }
                    }.buttonStyle(SoftButton(primary: !expanded && state == .empty)).disabled(checking || (speech != nil && !loaded))
                        .accessibilityIdentifier("key.manage")
                }
            }
            if expanded || !compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { controls }
                    VStack(alignment: .leading, spacing: 8) { controls }
                }.disabled(checking)
                Text(status).font(.system(size:12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("key.status")
                Text("Test contacts OpenAI to check model access. It sends no audio or screen content.")
                    .font(.system(size:11.5)).foregroundStyle(.secondary)
            }
        }
        .task {
            let latest = await vault.state()
            guard !Task.isCancelled else { return }
            state = latest
            loaded = true
        }
        .onChange(of: draft) { _, _ in passed = false; notice = nil }
        .onChange(of: model) { _, _ in cancel() }
        .onDisappear { cancel() }
        .confirmationDialog("Remove the saved API key from this Mac?", isPresented: $confirmRemove) {
            Button("Remove key", role: .destructive) { perform(.remove) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your local preferences and history will stay on this Mac.") }
    }

    @ViewBuilder private var controls: some View {
        SecureField(state == .present ? "New key" : "Enter API key", text: $draft)
            .frame(width: 230).textFieldStyle(.roundedBorder).accessibilityIdentifier("key.input")
            .onSubmit { if !draft.isEmpty { perform(.test) } }
        HStack(spacing: 8) {
            Button("Test") { perform(.test) }.disabled(draft.isEmpty && state != .present)
            Button(state == .present ? "Replace" : "Save") { perform(.save) }
                .disabled(!passed || draft.isEmpty).buttonStyle(.borderedProminent)
            if state == .present {
                Button("Remove", role: .destructive) { confirmRemove = true }
            }
            if state == .locked || state == .unavailable {
                Button("Retry") { perform(.refresh) }
            }
            if checking { ProgressView().controlSize(.small) }
        }
    }

    private enum Action { case test, save, remove, refresh }
    private func cancel() {
        operation?.cancel()
        operation = nil
        checking = false
        passed = false
        draft = ""
        notice = nil
    }

    private func perform(_ action: Action) {
        guard !checking else { return }
        checking = true
        notice = nil
        operation = Task { @MainActor in
            defer { if !Task.isCancelled { checking = false } }
            do {
                switch action {
                case .test:
                    passed = false
                    let result = try await vault.test(candidate: draft.isEmpty ? nil : draft, model: model)
                    try Task.checkCancellation()
                    passed = result.authenticated && !draft.isEmpty
                    notice = result.message + (passed ? " Save to keep it on this Mac." : "")
                case .save:
                    guard passed, !draft.isEmpty else { return }
                    try await vault.save(draft)
                    if compact { expanded = false }
                    draft = ""
                    passed = false
                case .remove:
                    try await vault.remove()
                    draft = ""
                    passed = false
                case .refresh: break
                }
            } catch is CancellationError { return }
            catch let issue as CredentialIssue { notice = issue.errorDescription }
            catch { notice = "Couldn’t check this key. Try again." }
            let latest = await vault.state()
            if !Task.isCancelled { state = latest }
        }
    }
}

#if DEBUG
/// Synthetic, isolated restart test. No real API credentials or network calls.
struct VaultRestartCheck: View {
    let id: UUID
    @State private var result = "Checking"
    var body: some View {
        Text(result).padding(40)
            .task {
                let store = CredentialVault(isolatedTest: id)
                do {
                    let writing = ProcessInfo.processInfo.arguments.contains("--write-synthetic")
                    let passed = try await store.restartProbe(id: id, write: writing)
                    result = passed ? (writing ? "Probe saved" : "Probe restored and removed") : "Probe failed"
                } catch {
                    try? await store.remove()
                    result = "Probe failed"
                }
            }
    }
}
#endif
