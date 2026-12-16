import AssistantPermissions
import AssistantCore
import SwiftUI

struct PermissionsView: View {
    let coordinator: PermissionCoordinator
    let preferences: SettingsStore
    let compact: (Bool) -> Void
    let close: () -> Void
    @State private var guide = PermissionGuide()
    @State private var tour: AccessTour?
    @State private var waiting = false
    @State private var finishMessage = ""
    @State private var skipped = false
    private var dragTarget: Capability? { tour?.current }
    @State private var help = false
    @State private var reaction = 0
    @Environment(\.colorScheme) private var system
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var colors: SurfaceColors { .init(preferences.scheme ?? system) }

    private var allGranted: Bool {
        Capability.allCases.allSatisfy { coordinator.states[$0] == .authorized }
    }
    private var overview: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                VStack(alignment:.leading,spacing:6) {
                    Text("Permissions").font(.system(size:29,weight:.bold,design:.rounded)).accessibilityAddTraits(.isHeader)
                    Text(allGranted ? "All permissions are enabled on this Mac." :
                         finishMessage.isEmpty ? "Set up opens each remaining Mac privacy list in turn." : finishMessage)
                        .font(.system(size:13,design:.rounded)).foregroundStyle(colors.footnote)
                }
                Spacer()
                if allGranted {
                    Button { reaction += 1 } label: {
                        CloudCompanion(reaction:reaction,animated:preferences.enabled("motionFX") && !reduced)
                            .scaleEffect(1.2).frame(width:148,height:105)
                    }.buttonStyle(PearlControl()).accessibilityLabel("Play next expression")
                        .accessibilityValue("Next · " + CompanionReaction.at(reaction+1).title)
                } else {
                    DragTile(size:68).padding(.trailing,14)
                }
            }.frame(height:88).padding(.horizontal,12)
            ScrollView {
                if let current = coordinator.current {
                    detail(current)
                } else {
                    VStack(spacing:0) {
                        ForEach(Capability.allCases) { capability in
                            if capability != .microphone { colors.rule.frame(height:0.6) }
                            row(capability)
                        }
                    }.modifier(SoftCard())
                }
            }
            HStack(spacing:12) {
                if coordinator.current != nil {
                    Button("Back") { guide.dismiss(); coordinator.back() }
                        .buttonStyle(SoftButton()).keyboardShortcut(.cancelAction)
                }
                Spacer()
                Button("Check again") { coordinator.returned() }.buttonStyle(SoftButton())
                Button("Done") { close() }.buttonStyle(SoftButton(primary:true)).keyboardShortcut(.defaultAction)
            }.disabled(coordinator.busy != nil)
        }.padding(.horizontal,24).padding(.bottom,20).padding(.top,12)
        .frame(minWidth:620,idealWidth:700,minHeight:450,idealHeight:636)
        .foregroundStyle(colors.ink).fontDesign(.rounded)
        .background(CloudBackdrop().ignoresSafeArea())
    }

    var body: some View {
        Group {
            if let dragTarget {
                DragCard(capability:dragTarget,progress:"\(tour?.index ?? 1) / \(tour?.total ?? 1)",
                         back:restore,skip:{ advance(skip:true) },open:{ reopen(dragTarget) },waiting:waiting)
                    .id(dragTarget)
                    .transition(.opacity)
            } else { overview }
        }
        .environment(\.colorScheme,preferences.scheme ?? system)
        .preferredColorScheme(preferences.scheme)
        .onChange(of:coordinator.current) { _,current in
            help = false
            if let dragTarget, current != dragTarget {
                tour = nil
                compact(false)
            }
        }
        .onAppear { coordinator.refresh() }
        .onDisappear { guide.dismiss(); coordinator.returned() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            guide.dismiss()
            coordinator.returned()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for:NSWorkspace.didActivateApplicationNotification)) { _ in
            guide.dismiss()
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didChangeScreenParametersNotification)) { _ in guide.dismiss() }
        .task(id:dragTarget) {
            guard let current = dragTarget else { return }
            var count = 0
            while !Task.isCancelled && current == dragTarget {
                do { try await Task.sleep(for:.milliseconds(420)) } catch { return }
                guard !Task.isCancelled, current == dragTarget else { return }
                count += 1
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                let visible = front == "com.apple.systempreferences" || front == Bundle.main.bundleIdentifier
                guard let window = NSApp.windows.first(where:{ $0.identifier?.rawValue == "permissions" }) else { return }
                let level: NSWindow.Level = visible ? .floating : .normal
                if window.level != level { window.level = level }
                guard visible else { continue }
                if count <= 5 || count % 3 == 0 { compact(true) }
                if count == 15 { waiting = true }
                // A successful file drag alone is never proof of a privacy grant.
                guard coordinator.inspect(current) == .authorized,
                      NSEvent.pressedMouseButtons == 0 else { continue }
                advance(skip:false)
                return
            }
        }
        .task(id:coordinator.guiding) {
            guard coordinator.guiding, let current = coordinator.current else { guide.dismiss(); return }
            defer { guide.dismiss() }
            while !Task.isCancelled && coordinator.guiding {
                guide.update(capability:current)
                try? await Task.sleep(for:.milliseconds(300))
            }
        }
    }

    private func restore() {
        guide.dismiss()
        tour = nil
        coordinator.returned()
        coordinator.back()
        compact(false)
    }

    private func advance(skip: Bool) {
        guard var next = tour else { return }
        coordinator.returned()
        guard next.advance(states:coordinator.states,skip:skip) else { return }
        skipped = skipped || skip
        if !skip { SelectionAudio.shared.play(.confirm,enabled:preferences.enabled("effectSound")) }
        if let target = next.current {
            tour = next
            reopen(target)
        } else {
            finishMessage = skipped ? "You can finish skipped permissions later." : "Mac privacy lists checked. Voice access is separate."
            restore()
            NSApp.activate()
        }
    }

    private func reopen(_ c: Capability) {
        waiting = false
        guide.dismiss()
        coordinator.returned()
        coordinator.select(c)
        if dragTarget != nil { compact(true) }
        coordinator.openSettings()
    }

    private func openList(_ c: Capability) {
        guard coordinator.busy == nil else { return }
        coordinator.returned()
        if c.showsAppForDragging && coordinator.states[c] != .authorized && coordinator.states[c] != .restricted {
            finishMessage = ""
            skipped = false
            tour = AccessTour(start:c,states:coordinator.states)
        }
        reopen(c)
    }

    private func request(_ capability: Capability) {
        Task {
            await coordinator.request(capability)
            coordinator.refresh()
        }
    }

    private func row(_ c: Capability) -> some View {
        let state = coordinator.states[c] ?? .unknown
        return HStack(spacing:12) {
            Image(systemName:c.symbol).font(.system(size:16)).frame(width:34,height:34)
                .background(colors.ink.opacity(0.08),in:Circle()).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:4) {
                Text(c.title).font(.system(size:13.5,weight:.medium))
                Text(c.purpose).foregroundStyle(colors.footnote).font(.system(size:12))
                    .fixedSize(horizontal:false,vertical:true)
            }.frame(maxWidth:.infinity,alignment:.leading)
            if state == .notDetermined {
                Button(c == .microphone ? "Request microphone" : "Set up") {
                    if c.showsAppForDragging { openList(c) }
                    else { Task { await coordinator.beginSetup(c) } }
                }
                    .buttonStyle(SoftButton(primary:c == .microphone))
                    .accessibilityIdentifier("request." + c.id)
                    .accessibilityLabel((c == .microphone ? "Request " : "Set up ") + c.title)
            } else if state == .authorized {
                Label("Allowed",systemImage:"checkmark")
                    .font(.system(size:12.5,weight:.semibold,design:.rounded)).padding(.horizontal,10)
                    .frame(height:27).background(Color.mint.opacity(0.21),in:Capsule())
            } else if state == .restricted {
                Text("Restricted").foregroundStyle(colors.footnote)
            } else {
                Button("Open Settings") { openList(c) }
                    .buttonStyle(SoftButton()).accessibilityLabel("Open Settings for " + c.title)
            }
            Button { coordinator.select(c) } label: {
                Image(systemName:"chevron.right").font(.system(size:12,weight:.semibold))
                    .frame(width:24,height:32).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(colors.footnote)
                .accessibilityIdentifier("review." + c.id)
                .accessibilityLabel("Review " + c.title).help("Review " + c.title)
        }.frame(minHeight:66).disabled(coordinator.busy != nil)
    }

    private func instruction(_ c: Capability, _ state: AccessState) -> String {
        if coordinator.busy != nil { return "Respond to the macOS prompt to continue." }
        if state == .authorized {
            return c == .microphone ? "Ready. Click the mic in the composer to start recording." : "Access is enabled on this Mac."
        }
        if state == .restricted { return "Access is restricted by macOS. You can still type requests." }
        if coordinator.stage == .restart { return coordinator.stage.instructions }
        if state == .notDetermined {
            return c == .microphone
                ? "Click Request microphone, then choose Allow in the macOS prompt. This won’t start recording."
                : "Open System Settings. Drag the app icon to the list, or click + and drag it into the file picker. Then enable Cloudy."
        }
        if let message = coordinator.message { return message }
        if coordinator.stage != .pane && coordinator.stage != .confirmTarget { return coordinator.stage.instructions }
        return "Turn on Cloudy in System Settings. If macOS asks, quit and reopen this copy of the app."
    }

    private func detail(_ c: Capability) -> some View {
        let state = coordinator.states[c] ?? .unknown
        return VStack(alignment:.leading,spacing:17) {
            HStack(spacing:10) {
                Label(c.title,systemImage:c.symbol).font(.system(size:16,weight:.semibold))
                Spacer()
                Text(state.title).foregroundStyle(colors.footnote)
            }
            Text(c.purpose).foregroundStyle(colors.footnote)
            Divider()
            Text(instruction(c,state)).font(.system(size:14)).fixedSize(horizontal:false,vertical:true)
                .accessibilityIdentifier("guide.instructions")
            HStack(spacing:10) {
                if c.showsAppForDragging && state != .authorized && state != .restricted {
                    AppDragIcon().frame(width:48,height:48)
                }
                if c == .microphone && state == .notDetermined {
                    Button("Request microphone") { request(c) }
                        .buttonStyle(SoftButton(primary:true)).accessibilityIdentifier("guide.request")
                }
                if coordinator.busy != nil { ProgressView().controlSize(.small) }
                Button("Open System Settings") { openList(c) }
                    .buttonStyle(SoftButton(primary:c.showsAppForDragging || state == .denied || state == .unknown))
                if c.showsAppForDragging && state == .notDetermined {
                    Button("Request prompt") { request(c) }.buttonStyle(SoftButton()).accessibilityIdentifier("guide.request")
                }
            }
            Text("Privacy & Security → " + c.pane).font(.callout).foregroundStyle(colors.footnote)
            if state != .authorized && state != .restricted {
                Divider()
                DisclosureGroup("Trouble finding the app?",isExpanded:$help) {
                    VStack(alignment:.leading,spacing:12) {
                        Text(c == .microphone
                            ? "Microphone lists apps only after they request access. Use Request microphone first."
                            : "If this pane has a + button, choose the app shown in Finder. You can also drag its icon into supported lists.")
                            .fixedSize(horizontal:false,vertical:true)
                        HStack {
                            Image(nsImage:NSWorkspace.shared.icon(forFile:Bundle.main.bundlePath))
                                .resizable().frame(width:34,height:34)
                                .onDrag { NSItemProvider(object:Bundle.main.bundleURL as NSURL) }
                                .accessibilityLabel("Drag this copy of Cloudy")
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                            Button("Existing entry") { coordinator.show(GuideDecision.recovery(.existing)) }
                            Button("Restart requested") { coordinator.show(.restart) }
                        }
                        if coordinator.stage == .removeApp || coordinator.stage == .restart {
                            Text(coordinator.stage.instructions).font(.callout)
                        }
                    }.padding(.top,10)
                }
            }
        }.padding(.vertical,14).modifier(SoftCard()).disabled(coordinator.busy != nil)
    }
}
