import AssistantCore
import SwiftUI

/// Shared by Welcome and Settings. Only the mode is a preference. A window
/// belongs to the current hub and must be chosen explicitly for this session.
@MainActor struct SetupModeView: View {
    let session: ComposerSession
    let store: SettingsStore

    @Environment(\.colorScheme) private var scheme
    @State private var picking = false
    @State private var saveFailed = false

    private enum Mode: String, CaseIterable {
        // Preserve the existing desktop mode identifier across upgrades.
        case foreground = "Foreground"
        case background = "Background"
        case guide = "Guide"
        case privateWindow = "Private"
        var title: String {self == .foreground ? "Automatic" : rawValue}

        var symbol: String {
            switch self {
            case .background: "macwindow.on.rectangle"
            case .guide: "hand.point.up.left"
            case .privateWindow: "lock"
            case .foreground: "cursorarrow"
            }
        }

        var detail: String {
            switch self {
            case .background: "Keep tasks in separate windows. Name the app in your request."
            case .guide: "Reads and points only. You do all the clicking and typing."
            case .privateWindow: "Cloudy can see and use only the window you pick."
            case .foreground: "Uses your active app and runs supported tasks like Chess alongside it."
            }
        }
    }

    private var colors: SurfaceColors { SurfaceColors(scheme) }
    private var mode: Mode { Mode(rawValue: store.value("workMode")) ?? .foreground }
    private var hub: AgentHub? {
        guard let hub = session.hub, hub.owner == store.profile else { return nil }
        return hub
    }

    private var canSwitch: Bool {
        session.mayChangeDestination && (session.hub == nil || (hub != nil && hub?.running==0))
    }

    private var canPick: Bool { canSwitch && hub?.running == 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("How Cloudy helps").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text("Switch in Settings → General (⌘,)")
                    .font(.caption).foregroundStyle(colors.footnote)
            }
            .padding(.bottom, 2)

            ForEach(Mode.allCases, id: \.self) { option in
                modeRow(option)
                if option == .privateWindow, mode == option, let hub {
                    windowRow(hub)
                }
            }

            if !canSwitch {
                hint("Finish the current task or end listening to switch modes.")
            } else if hub == nil {
                hint("Window selection is unavailable right now.")
            } else if saveFailed {
                hint("Cloudy couldn’t save this mode. Try again.")
            } else if !canPick {
                hint("End window tasks and MCP sessions before changing Private access.")
            } else if mode == .foreground {
                hint("You can keep working during background tasks. Your input pauses desktop control.")
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: 520, alignment: .leading)
        .onChange(of: canPick) { _, allowed in if !allowed { picking = false } }
        .onChange(of: hub.map { ObjectIdentifier($0) }) { _, _ in picking = false }
        .onChange(of: mode) { _, _ in picking = false; saveFailed = false }
        .onDisappear { picking = false }
    }

    private func hint(_ message: String) -> some View {
        Text(message).font(.callout).foregroundStyle(colors.footnote)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func modeRow(_ option: Mode) -> some View {
        let selected = mode == option
        let enabled = option == .privateWindow ? canPick : canSwitch
        return Button {
            guard option != mode, canSwitch, option != .privateWindow || canPick else { return }
            guard store.set("workMode", option.rawValue) else { saveFailed = true; return }
            // A previous destination must never override Guide or desktop control.
            hub?.pinned = nil
            session.resetDestination()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: option.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 21).foregroundStyle(colors.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(option.title).font(.body.weight(.semibold))
                        if option == .foreground {
                            Text("Default")
                                .font(.caption).foregroundStyle(colors.footnote)
                        }
                    }
                    hint(option.detail)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(selected ? colors.accent : colors.footnote.opacity(0.55))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(selected ? colors.accent.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PearlControl())
        .disabled(!enabled)
        .opacity(enabled || selected ? 1 : 0.55)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("setup.mode." + option.rawValue)
    }

    private func windowRow(_ source: AgentHub) -> some View {
        HStack(spacing: 8) {
            Text(source.pinned?.name ?? "Pick a window to use Private.")
                .font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 0)
            Button(source.pinned == nil ? "Choose window…" : "Change…") {
                guard canPick, mode == .privateWindow, hub === source else { return }
                picking = true
            }
            .buttonStyle(SoftButton())
            .disabled(!canPick)
            .accessibilityLabel("Choose private window")
            .accessibilityIdentifier("setup.private.window")
            .popover(isPresented: $picking) {
                SetupWindowPicker(pinned: source.pinned) { choice in
                    defer { picking = false }
                    guard picking, mode == .privateWindow, canPick, hub === source,
                          source.pinned != choice else { return }
                    source.pinned = choice
                    session.resetDestination()
                }
                .id(ObjectIdentifier(source))
            }
        }
        .padding(.leading, 10).padding(.trailing, 4)
    }
}

/// Inventory exists only while the user has the picker open. Keep the full
/// choice (including the process launch identity), never just a window number.
@MainActor private struct SetupWindowPicker: View {
    let pinned: WindowWorkspace.Choice?
    let choose: (WindowWorkspace.Choice) -> Void
    @State private var choices: [WindowWorkspace.Choice] = []
    @State private var message: String?
    @State private var loading = true
    @State private var refresh = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Choose a private window").font(.headline)
                Spacer()
                Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(loading).accessibilityLabel("Refresh windows")
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if loading {
                ProgressView("Checking windows…").controlSize(.small)
            } else if let message {
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(choices) { choice in
                            Button { choose(choice) } label: {
                                HStack {
                                    Text(choice.name).lineLimit(2).truncationMode(.middle)
                                    Spacer(minLength: 4)
                                    if pinned == choice { Image(systemName: "checkmark") }
                                }
                                .padding(.vertical, 6).padding(.horizontal, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(choice.name)
                            .accessibilityAddTraits(pinned == choice ? .isSelected : [])
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(220, CGFloat(choices.count) * 48))
            }
        }
        .multilineTextAlignment(.leading)
        .frame(width: 320).padding(14)
        .task(id: refresh) {
            loading = true
            choices = []
            message = nil
            do {
                let windows = try await WindowWorkspace.choices()
                try Task.checkCancellation()
                choices = windows
                if windows.isEmpty { message = "Open a supported window, then refresh." }
            } catch {
                guard !Task.isCancelled else { return }
                message = WindowAgent.reason(error)
            }
            loading = false
        }
    }
}
