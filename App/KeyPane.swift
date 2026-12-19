import AssistantCore
import Observation
import SwiftUI

protocol KeyPaneStore: Actor {
    func state() async -> KeyState
    func test(candidate: String?, model: String) async throws -> ModelAccess
    func models(candidate: String?) async throws -> ModelCatalog
    func save(_ value: String) async throws
    func remove() async throws
}

extension CredentialVault: KeyPaneStore {}

@MainActor @Observable final class KeyPaneState {
    struct Scope: Equatable {
        let profile: UUID
        let model: String
        let provider: UUID?
        var speechModels: [String] = []
    }
    enum Action { case test, save, remove, refresh }

    private(set) var state: KeyState = .empty
    private(set) var loaded = false
    private(set) var draft = ""
    private(set) var notice: String?
    private(set) var action: Action?
    var expanded = false
    private var verified: Scope?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    var checking: Bool { action != nil }

    func canSave(_ scope: Scope) -> Bool {
        !checking && verified == scope && !draft.isEmpty
    }

    // Invalidate in the binding setter, before Return or Save can be handled.
    func edit(_ value: String) {
        guard draft != value, action == nil || action == .test else { return }
        cancel()
        draft = value
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        action = nil
        verified = nil
        draft = ""
        notice = nil
    }

    @discardableResult
    func perform(_ request: Action, scope: Scope, vault: any KeyPaneStore) -> Task<Void, Never>? {
        guard !checking, request != .save || canSave(scope) else { return nil }
        if request == .test { verified = nil }
        let candidate = draft
        action = request
        notice = nil
        generation += 1
        let current = generation
        let task = Task { @MainActor in
            // cancel() releases the controls immediately. A late task cannot
            // release a newer check or publish its result in the new pane.
            defer {
                if current == generation {
                    action = nil
                    operation = nil
                }
            }
            do {
                try Task.checkCancellation()
                switch request {
                case .test:
                    let draftKey = candidate.isEmpty ? nil : candidate
                    let result: ModelAccess
                    let detail: String
                    if scope.speechModels.isEmpty {
                        result = try await vault.test(candidate: draftKey, model: scope.model)
                        detail = result.message
                    } else {
                        // One catalog request checks both independently selected routes.
                        let list = try await vault.models(candidate: draftKey)
                        result = list.access
                        if result.authenticated {
                            let missing = scope.speechModels.filter { !list.ids.contains($0) }
                            detail = missing.isEmpty
                                ? "Key accepted. Listed for speech · " + scope.speechModels.joined(separator: ", ") + "."
                                : "Key accepted. Missing from the model list · " + missing.joined(separator: ", ") + "."
                        } else { detail = result.message }
                    }
                    try Task.checkCancellation()
                    if result.authenticated && !candidate.isEmpty { verified = scope }
                    notice = detail + (verified != nil ? " Save to keep it on this Mac." : "")
                    // Testing a typed draft did not change the stored key.
                    if !candidate.isEmpty { return }
                case .save:
                    try await vault.save(candidate)
                    try Task.checkCancellation()
                    verified = nil
                    draft = ""
                    expanded = false
                case .remove:
                    try await vault.remove()
                    try Task.checkCancellation()
                    verified = nil
                    draft = ""
                case .refresh: break
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                notice = (error as? CredentialIssue)?.errorDescription ?? "Couldn’t update the key. Try again."
            }
            let latest = await vault.state()
            guard !Task.isCancelled else { return }
            state = latest
            loaded = true
        }
        operation = task
        return task
    }
}

@MainActor struct KeyPane: View {
    let vault: CredentialVault
    let scope: KeyPaneState.Scope
    let compact: Bool
    let speech: SpeechKeyUse?
    @State private var form = KeyPaneState()
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var confirmRemove = false
    private var state: KeyState { form.state }

    init(profile: UUID, model: String, compact: Bool = false, speech: SpeechKeyUse? = nil, provider: UUID? = nil) {
        self.speech = speech
        self.compact = compact
        vault = CredentialVault(profile: profile)
        scope = .init(profile: profile, model: model, provider: provider, speechModels: speech?.modelIDs ?? [])
    }

    private var status: String {
        if let notice = form.notice { return notice }
        if form.action == .save { return "Saving in Keychain…" }
        if form.action == .test { return "Checking access with OpenAI…" }
        if !form.loaded { return "Checking key status…" }
        if !form.draft.isEmpty && state == .present { return "Test the new key before replacing the saved key." }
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
                    if compact && !form.expanded && state != .present {
                        Text(speech?.status(form.loaded ? state : nil) ?? (state == .empty ? "Offline setup available" : status))
                            .foregroundStyle(.secondary).font(.system(size:12)).fixedSize(horizontal:false,vertical:true)
                            .accessibilityIdentifier("key.status")
                    }
                }
                Spacer()
                if compact {
                    if state == .present && !form.expanded {
                        Label("Saved",systemImage:"checkmark")
                            .font(.system(size:12.5,weight:.semibold,design:.rounded))
                            .foregroundStyle(.primary).padding(.horizontal,10).frame(height:27)
                            .background(Color.mint.opacity(0.21),in:Capsule())
                            .accessibilityLabel("Saved in Keychain").accessibilityIdentifier("key.status")
                    }
                    Button(form.expanded ? "Close" : state == .present ? "Manage" : "Add key") {
                        if form.expanded { form.cancel() }
                        withAnimation(reduced ? nil : .easeOut(duration:0.16)) { form.expanded.toggle() }
                    }.buttonStyle(SoftButton(primary: !form.expanded && state == .empty))
                        .disabled((form.checking && form.action != .test) || (speech != nil && !form.loaded))
                        .accessibilityIdentifier("key.manage")
                }
            }
            if form.expanded || !compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { controls }
                    VStack(alignment: .leading, spacing: 8) { controls }
                }
                Text(status).font(.system(size:12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("key.status")
                Text(speech == nil ? "Test contacts OpenAI to check model access. It sends no audio or screen content."
                     : "Test checks the model list only. It sends no audio and does not start a paid session.")
                    .font(.system(size:11.5)).foregroundStyle(.secondary)
            }
        }
        .onAppear { perform(.refresh) }
        .onChange(of: scope) { _, _ in
            confirmRemove = false
            form.cancel()
            perform(.refresh)
        }
        .onDisappear { confirmRemove = false; form.cancel() }
        .confirmationDialog("Remove the saved API key from this Mac?", isPresented: $confirmRemove) {
            Button("Remove key", role: .destructive) { perform(.remove) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Your local preferences and history will stay on this Mac.") }
    }

    @ViewBuilder private var controls: some View {
        SecureField(state == .present ? "New key" : "Enter API key",
                    text: Binding(get: { form.draft }, set: { form.edit($0) }))
            .disabled(form.checking && form.action != .test)
            .frame(width: 230).textFieldStyle(.roundedBorder).accessibilityIdentifier("key.input")
            .onSubmit { if !form.draft.isEmpty { perform(.test) } }
        HStack(spacing: 8) {
            Button("Test") { perform(.test) }.disabled(form.draft.isEmpty && state != .present)
            Button(state == .present ? "Replace" : "Save") { perform(.save) }
                .disabled(!form.canSave(scope)).buttonStyle(.borderedProminent)
            if state == .present {
                Button("Remove", role: .destructive) { confirmRemove = true }
            }
            if state == .locked || state == .unavailable {
                Button("Retry") { perform(.refresh) }
            }
            if form.checking { ProgressView().controlSize(.small) }
        }.disabled(form.checking)
    }

    private func perform(_ action: KeyPaneState.Action) {
        form.perform(action, scope: scope, vault: vault)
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
