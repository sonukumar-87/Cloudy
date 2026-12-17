import AppKit
import SwiftUI
import AssistantCore

/// Floating composer shared by the Dock, menu, keyboard and helper.
@MainActor final class ShortcutPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Actual AppKit screen coordinates, including negative display origins.
    /// The hosting window is intentionally much larger than either control.
    @MainActor static var cursorHome: CGPoint? {
        guard let target = PanelHome.current, let panel = target.window as? ShortcutPanel,
              panel.isVisible, panel.isOnActiveSpace, !panel.isMiniaturized, !NSApp.isHidden,
              panel.alphaValue > 0, !target.isHiddenOrHasHiddenAncestor, !target.bounds.isEmpty
        else { return nil }
        let center = CGPoint(x: target.bounds.midX, y: target.bounds.midY)
        return panel.convertPoint(toScreen: target.convert(center, to: nil))
    }

    static func showsActivity(_ session: ComposerSession, preferences: SettingsStore) -> Bool {
        session.busy || session.autoAsk || session.followUpMic != nil || session.pausedRequest != nil ||
            session.reviewPill != nil || session.isCompact(preferences)
    }

    weak var session: ComposerSession?
    private var anchor: NSScreen?
    private var tipPanel: NSPanel?
    private var tipView: NSHostingView<HoverLabel>?
    // Hints used to move the key panel twice per hover, changing its tracking
    // areas while an event was in flight. A mouse-transparent child keeps
    // the field, caret and hit rectangles stationary.
    private func updateHint(_ text:String?, motion:Bool) {
        guard let text, isVisible, !NSApp.isHidden else {
            if let tipPanel {
                if tipPanel.parent === self { removeChildWindow(tipPanel) }
                tipPanel.orderOut(nil)
            }
            return
        }
        if tipPanel == nil {
            let tip = NSPanel(contentRect:NSRect(x:0,y:0,width:292,height:43),
                              styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
            tip.isReleasedWhenClosed = false
            tip.ignoresMouseEvents = true
            tip.animationBehavior = .none
            tip.backgroundColor = .clear
            tip.isOpaque = false
            tip.hasShadow = false
            tip.level = level
            tip.collectionBehavior = [.fullScreenAuxiliary,.transient,.ignoresCycle]
            let view = NSHostingView(rootView:HoverLabel(text:text))
            view.sizingOptions = []
            tip.contentView = view
            tipView = view
            tipPanel = tip
        }
        guard let tip = tipPanel else { return }
        tipView?.rootView = HoverLabel(text:text)
        tip.setFrameTopLeftPoint(.init(x:round(frame.midX-tip.frame.width/2),y:frame.maxY - 10 - (session?.editorHeight ?? 38)))
        guard tip.parent == nil else { return }
        let fade = motion && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        tip.alphaValue = fade ? 0 : 1
        addChildWindow(tip,ordered:.above)
        if fade {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.09
                tip.animator().alphaValue = 1
            }
        }
    }
    override func cancelOperation(_ sender: Any?) {
        if let host = contentView as? ComposerHost { host.rootView.escape() }
        else { session?.escape() }
    }
    override func performClose(_ sender: Any?) {
        session?.showOptions(false)
        session?.suspendVoice()
        orderOut(nil)
    }
    override func resignKey() {
        super.resignKey()
        session?.showOptions(false)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown, let session,
           let host = contentView as? ComposerHost, !host.rootView.showsActivity {
            makeKey()
            session.showOptions(!session.optionsOpen)
            return
        }
        if event.type == .keyDown, let session, session.optionsOpen,
           let preferences = (contentView as? ComposerHost)?.rootView.preferences {
            if session.speedTarget != nil {
                if event.keyCode == 53 { session.speedTarget = nil }
                else { super.sendEvent(event) }
                return
            }
            switch event.keyCode {
            case 53: session.showOptions(false)
            case 125, 126, 48:
                let back = event.keyCode == 126 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
                var next=ComposerOption.next(after:session.selectedOption,direction:back ? -1 : 1,in:preferences)
                while session.hub?.profiles.selected != nil && next.speed {
                    next=ComposerOption.next(after:next,direction:back ? -1 : 1,in:preferences)
                }
                session.selectedOption=next
            case 36, 76:
                if let option = session.selectedOption { session.choose(option,store:preferences) }
                else { session.showOptions(false) }
            default:
                session.showOptions(false)
                super.sendEvent(event)
            }
            return
        }
        super.sendEvent(event)
    }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 480, height: 54),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        title = "Cloudy"
        identifier = NSUserInterfaceItemIdentifier("assistant.shortcutPanel")
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications,
                              .transient, .ignoresCycle]
        backgroundColor = .clear
        hasShadow = false
        isOpaque = false
        isMovableByWindowBackground = false
        animationBehavior = .none
    }

    func resizeForContent(_ session: ComposerSession, preferences: SettingsStore) {
        guard let screen = anchor ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let gap = min(120, max(0, Double(preferences.value("offset")) ?? 12))
        if session.optionsOpen {
            let compact=session.hub?.profiles.selected == nil ? 0 : 3*ComposerOption.rowHeight + ComposerOption.dividerHeight
            session.optionHeight = min(ComposerOption.height-compact, max(90,visible.height - gap - session.editorHeight - 36))
        }
        // Only the painted surfaces resize. The AppKit hosting rectangle
        // stays at one pixel-aligned origin throughout editing and streaming.
        let rect = Self.envelope(visible:visible,gap:gap)
        guard frame != rect else { return }
        MotionMeter.shared.frameChanged()
        setFrame(rect,display:false)
    }

    static func envelope(visible:NSRect,gap:CGFloat) -> NSRect {
        let w = min(504,visible.width)
        let h = min(510,max(1,visible.height-gap))
        return NSRect(x:round(visible.midX-w/2),y:round(visible.maxY-gap-h+10),width:w,height:h)
    }

    func show(settings: SettingsStore, controller: ShortcutController, sent: UInt64, session: ComposerSession) {
        anchor = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        session.display = anchor
        self.session = session
        session.showHint = { [weak self] text in
            self?.updateHint(text,motion:settings.enabled("motionFX"))
        }
        if !session.busy, !session.autoAsk, session.pausedRequest == nil {
            if !session.actionSummary.isEmpty { session.clearTray() }
            else if session.isCompact(settings) { session.expand(true) }
        }
        session.showOptions(false)
        session.currentMotion = settings.value("motion")
        if contentView as? ComposerHost == nil {
            let host = ComposerHost(rootView: ComposerSurface(session: session, preferences: settings))
            host.sizingOptions = []
            contentView = host
        }
        resizeForContent(session, preferences: settings)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        orderFrontRegardless()
        if settings.value("focus") != "Keep active app" {
            makeKey()
            session.focusID += 1
        }
        #if DEBUG
        let count = controller.received
        Task { @MainActor [weak self, weak controller] in
            // Measure AppKit presentation separately from finishing the reveal animation.
            for _ in 0..<160 {
                try? await Task.sleep(for: .milliseconds(8))
                guard let self, let controller, controller.received == count else { return }
                guard isVisible, isOnActiveSpace, occlusionState.contains(.visible) else { continue }
                let now = DispatchTime.now().uptimeNanoseconds
                guard now >= sent else { return }
                let elapsed = Int((now - sent) / 1_000_000)
                let otherApp = NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier
                controller.reportVisibility(elapsed, count: count, otherApp: otherApp)
                setAccessibilityHelp("Visible on active Space")
                return
            }
            controller?.reportVisibility(nil, count: count, otherApp: false)
        }
        #endif
    }
}

private final class ComposerHost: NSHostingView<ComposerSurface> {
    // The agent normally leaves another app key. One click must still stop it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        rootView.showsActivity || super.acceptsFirstMouse(for: event)
    }
}

/// A single transparent layout reference tracks the top control across state
/// changes. Reading it never forces a layout or subscribes to microphone data.
private struct PanelHome: NSViewRepresentable {
    @MainActor static weak var current: NSView?

    final class Reference: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window is ShortcutPanel { PanelHome.current = self }
            else if PanelHome.current === self { PanelHome.current = nil }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Reference { Reference() }
    func updateNSView(_ nsView: Reference, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Reference, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

struct Plate: ViewModifier {
    let radius: CGFloat
    var focused = false
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if opaque { shape.fill(Color(red: 0.18, green: 0.20, blue: 0.32)) }
                else {
                    shape.fill(LinearGradient(colors: [
                        Color(rgb:0x161c22).opacity(0.90),
                        Color(rgb:0x171c21).opacity(0.84),
                        Color(rgb:0x21262d).opacity(0.88)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                        .glassEffect(.regular.tint(.black.opacity(0.10)), in: shape)
                        .overlay(shape.strokeBorder(.white.opacity(0.065),lineWidth:2.7))
                }
            }
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.46), .white.opacity(0.10),
                .white.opacity(0.30)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.85).allowsHitTesting(false))
            .overlay {
                if focused {
                    shape.strokeBorder(LinearGradient(colors:[Color(rgb:0x60caf4).opacity(0.8),Color(rgb:0x678cec).opacity(0.48),
                        Color(rgb:0x76e3ff).opacity(0.82)],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:1.25).allowsHitTesting(false)
                }
            }
            .allowsHitTesting(true)
            .shadow(color: Color.black.opacity(0.24),radius: 7,y: 4)
            .contentShape(shape)
    }
}

private struct ComposerSurface: View {
    @Bindable var session: ComposerSession
    let preferences: SettingsStore
    @FocusState private var focused: Bool
    @State private var hover: String?
    private var pointed:String? { hover ?? MotionMeter.shared.barTarget }
    @State private var inside = false
    private var reveal: AnyTransition {
        reduced || !preferences.enabled("motionFX") ? .identity :
            .asymmetric(insertion:.opacity.combined(with:.offset(y:-5)).combined(with:.scale(scale:0.985,anchor:.top)),
                        removal:.opacity.combined(with:.offset(y:-3)))
    }
    private var pendingHint: String? {
        guard !showsActivity, inside || MotionMeter.shared.barTarget != nil, !session.optionsOpen, !session.preparingVoice, !session.hasTray else { return nil }
        switch pointed {
        case "Voice input": return "Start live voice · tasks share the screen"
        case "Minimize": return "Minimize"
        case "Send": return "Run task with screen and window text"
        case "Speed and settings": return "Speed & settings"
        default: return session.draft.isEmpty ? "Type a question or use the mic" : nil
        }
    }
    @Environment(\.accessibilityReduceMotion) private var reduced

    var showsActivity: Bool {
        ShortcutPanel.showsActivity(session, preferences: preferences)
    }

    private var activityCaption: String? {
        if let mic=session.followUpMic {
            return CloudActivity.liveCaption(mic.liveText, speaking:mic.speaking) ??
                (mic.preparingVoice ? "Starting mic" : mic.mode == .transcribing ? "Finishing…" : mic.controlHint ??
                 mic.lastVoiceFallback?.caption(for:preferences.profile) ?? "Listening")
        }
        guard session.reviewPill == nil, session.pausedRequest == nil else { return nil }
        if session.autoAsk, !session.switchingInput,
           let words = CloudActivity.liveCaption(session.liveText, speaking: session.speaking) { return words }
        if let hint = session.controlHint, !hint.isEmpty { return hint }
        if session.autoAsk && session.listeningStatus == "No mic signal" {return "No mic signal"}
        if session.notice == "Press Escape again to stop" {return "Esc again to stop"}
        return session.lastVoiceFallback?.caption(for:preferences.profile)
    }

    func escape() {
        if session.pausedRequest != nil || session.reviewPill != nil { session.cancelFromEscape(preferences) }
        else { session.escape() }
    }

    var body: some View {
        let active = showsActivity
        let animate = !reduced && preferences.enabled("motionFX")
        VStack(spacing: 8) {
            if active {
                PanelActivity(session: session, preferences: preferences, caption: activityCaption)
                    .transition(.identity)
            } else {
                field.transition(.identity)
                if session.optionsOpen {
                    ComposerMenu(session:session,store:preferences)
                        .transition(reveal)
                } else if session.hasTray && !session.showingOutput {
                    tray.frame(maxWidth:session.answer.isEmpty ? 388 : 480)
                        .transition(reveal)
                }
            }
            Spacer(minLength: 0)
        }
        .background(alignment: .top) {
            PanelHome()
                .frame(width: 2, height: active ? CloudActivity.markHeight : session.editorHeight)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .padding(.horizontal,12).padding(.top,10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(alignment:.top) {
            if !active, !session.optionsOpen, let cue = session.pointer.current {
                let pos = CursorCue.placement(compact:false, editorHeight:session.editorHeight,
                                              extra:session.showingOutput ? 0 : session.trayHeight)
                CloudPointer(cue:cue,motion:animate,level:session.meter,stop:session.stop)
                    .offset(x:pos.x,y:pos.y)
                    .animation(animate ? .smooth(duration:0.22) : nil,value:pos)
                    .transition(reveal)
            }
        }
        .preferredColorScheme(.dark)
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .task(id:pendingHint) {
            guard let text = pendingHint else { session.hint(nil); return }
            if session.hoverTip == nil {
                do { try await Task.sleep(for:.milliseconds(pointed == nil ? 360 : 140)) } catch { return }
            }
            guard !Task.isCancelled, text == pendingHint else { return }
            session.hint(text)
        }
        .onChange(of: preferences.enabled("compactTask")) { _,_ in session.relayout() }
        .onChange(of: preferences.enabled("addressVoice")) { _,required in
            if !required {
                session.clearNamePrompt()
                session.followUpMic?.clearNamePrompt()
            }
        }
        .onChange(of: preferences.value("offset")) { _,_ in session.relayout() }
        .onChange(of: session.draft) { _, _ in session.showOptions(false) }
        .onChange(of: active) { _, showing in
            if showing {
                hover = nil
                inside = false
                focused = false
                session.hint(nil)
            } else if preferences.value("focus") != "Keep active app" {
                focused = true
            }
        }
        .onChange(of: session.focusID, initial: true) { _, _ in
            if !active, preferences.value("focus") != "Keep active app" { focused = true }
        }
        .onExitCommand { escape() }
        .animation(animate && !active ? .spring(response:0.22,dampingFraction:1) : nil,value:session.editorHeight)
        .animation(animate && !active ? .easeOut(duration:0.1875) : nil,value:session.hasTray)
        .animation(animate && !active ? .smooth(duration:0.14) : nil,value:session.pointer.current)
        .animation(animate && !active ? .easeOut(duration:0.1875) : nil,value:session.optionsOpen)
        .transaction { if !animate { $0.animation = nil; $0.disablesAnimations = true } }
        // Never crossfade private draft or reply content behind a new activity.
        .transaction(value: active) { $0.animation = nil; $0.disablesAnimations = true }
    }

    private func icon(_ title:String, symbol:String, action:@escaping ()->Void) -> some View {
        let highlighted = pointed == title || (title == "Speed and settings" && session.optionsOpen)
        return Button(action:action) {
            Image(systemName:symbol)
                .font(.system(size:title == "Send" ? 22 : 13,weight:.medium))
                .frame(width:26,height:26)
                .foregroundStyle(title == "Voice input" ? Color(rgb:0x313961) : .white)
                .background(.white.opacity(title == "Voice input" ? (highlighted ? 1 : 0.93) : highlighted ? 0.18 : 0),in:Circle())
                .contentShape(Circle())
                .scaleEffect(highlighted && !reduced && preferences.enabled("motionFX") ? 1.065 : 1)
                .animation(reduced ? nil : .easeOut(duration:0.10),value:highlighted)
        }
        .buttonStyle(PearlControl()).accessibilityLabel(title)
        .onHover { over in
            if over { hover = title }
            else if hover == title { hover = nil }
        }
    }

    private var field: some View {
        HStack(alignment: .center, spacing: 2) {
            TextField("", text: $session.draft,
                prompt: Text(String(session.targetHint.prefix(19))).foregroundColor(Color(rgb:0xc7c9cb)), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size:14,weight:.medium,design:.rounded))
                .tint(Color(red: 0.62,green: 0.87,blue: 1))
                .lineLimit(1...8)
                .fixedSize(horizontal:false,vertical:true)
                .onGeometryChange(for:CGFloat.self) { $0.size.height } action: { session.measureText($0) }
                .focused($focused)
                .accessibilityLabel("Request")
                .accessibilityIdentifier("composer.request")
                .simultaneousGesture(TapGesture().onEnded { session.showOptions(false) })
                .onKeyPress(.return, phases: .down) { press in
                    guard !press.modifiers.contains(.shift),
                          (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
                    if !session.busy { session.send(preferences) }
                    return .handled
                }
                .onSubmit { if !session.busy { session.send(preferences) } }
                .frame(maxWidth:.infinity,alignment:.leading)
                .frame(height:session.editorHeight - 19,alignment:.topLeading)
                .clipped()
            if session.preparingVoice {
                Button {session.stop()} label: {
                    HStack(spacing:5) {
                        ProgressView().controlSize(.small)
                        Text("Starting").font(.system(size:11,weight:.medium))
                    }.foregroundStyle(.white).frame(width:82,height:26)
                }.buttonStyle(.plain).accessibilityLabel("Cancel microphone startup")
            } else {
                HStack(spacing:2) {
                if !session.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                    icon("Send",symbol:"arrow.up.circle.fill") { session.showOptions(false); session.send(preferences) }
                        .transition(.opacity)
                }
                icon("Speed and settings",symbol:"slider.horizontal.3") {
                    session.showOptions(!session.optionsOpen)
                }.opacity(inside || session.optionsOpen ? 1 : 0.78)
                    .accessibilityIdentifier("composer.menu")
                    .accessibilityValue(session.optionsOpen ? "Expanded" : "Collapsed")
                icon("Voice input",symbol:"mic.fill") { session.voice(preferences) }
                    .onHover {over in if over {session.prepareVoiceInput(preferences)}}
                    .disabled(session.preparingVoice).accessibilityIdentifier("mic")
                }.frame(width:82,alignment:.trailing)
                    .animation(reduced ? nil : .smooth(duration:0.15),value:session.draft.isEmpty)
            }
        }
        .padding(.leading, 15).padding(.trailing, 6)
        .frame(width:session.fieldWidth,height:session.editorHeight)
        .modifier(Plate(radius: 19, focused: focused))
        .overlay(alignment:.leading) {
            if session.onScreen,session.pages.isEmpty,!session.busy,!session.optionsOpen {
                HStack(spacing:0) {
                    if !session.answer.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(session.answer,forType:.string)
                        } label: { Image(systemName:"doc.on.doc").frame(width:25,height:27) }
                            .accessibilityLabel("Copy reply").accessibilityValue(session.timing)
                            .accessibilityHint(String(session.answer.prefix(400)))
                    }
                    Button { session.clearTray() } label: { Image(systemName:"xmark").frame(width:25,height:27) }
                        .accessibilityLabel("Dismiss")
                        .accessibilityValue(session.notice.isEmpty ? session.annotationSummary : session.notice)
                        .accessibilityHint(session.notice.isEmpty ? "" : session.timing)
                }
                .foregroundStyle(.white).buttonStyle(PearlControl()).font(.system(size:11,weight:.semibold))
                .padding(.horizontal,4).background(.black.opacity(0.90),in:Capsule())
                .fixedSize()
                .offset(x:session.fieldWidth+7)
                .transition(.opacity)
            }
        }
        .overlay(alignment:.topLeading) {
            if !session.busy && !session.optionsOpen {
                Button { session.hide() } label: {
                    Image(systemName:"xmark").font(.system(size:8,weight:.bold))
                        .foregroundStyle(.white).frame(width:15,height:15)
                        .background(Color(rgb:0x40496c),in:Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.5),lineWidth:0.8))
                }.buttonStyle(PearlControl()).offset(x:-5,y:-5).accessibilityLabel("Minimize")
                    .opacity(inside ? 1 : 0)
                    .animation(reduced ? nil : .easeOut(duration:0.10),value:inside)
                    .allowsHitTesting(inside).accessibilityHidden(!inside)
            }
        }
        .onHover { over in
            if inside != over { inside = over }
            if !over { hover = nil }
        }
    }

    private var fold: some View {
        Button { session.expand(false) } label: { Image(systemName:"chevron.up") }
            .accessibilityLabel("Minimize activity")
    }
    @ViewBuilder private var tray: some View {
        if !session.answer.isEmpty {
            VStack(alignment:.leading,spacing:6) {
                if !session.notice.isEmpty {
                    Label("Partial reply · " + session.notice,
                          systemImage: "exclamationmark.circle.fill")
                        .font(.system(size:12, weight:.medium)).lineLimit(2)
                        .foregroundStyle(.white).accessibilityAddTraits(.isHeader)
                }
                ScrollView {
                    Text(ReplyFormatting.render(session.answer))
                        .font(.system(size:14)).textSelection(.enabled)
                        .tint(Color(rgb:0xbceaff))
                        .environment(\.openURL,OpenURLAction { url in
                            LocalRequest.safeLink(url.absoluteString) == url ? .systemAction : .discarded
                        })
                        .frame(maxWidth:.infinity,alignment:.leading)
                }
                HStack {
                    if !session.actionSummary.isEmpty || (preferences.enabled("developer") && preferences.enabled("timings")) {
                        Text(session.timing).font(.caption).foregroundStyle(.white.opacity(0.72))
                    }
                    Spacer()
                    if preferences.enabled("compactTask") && session.notice.isEmpty { fold }
                    Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(session.answer, forType:.string) } label: {
                        Image(systemName:"doc.on.doc")
                    }.help("Copy reply").accessibilityValue(session.timing)
                    closeTray
                }.buttonStyle(.plain)
            }
            .padding(.horizontal,16).padding(.vertical,10)
            .frame(height: session.trayHeight-8)
            .modifier(Plate(radius:19))
            .animation(reduced ? nil : .smooth(duration:0.15),value:session.trayHeight)
        } else {
            HStack(spacing:10) {
                Text(session.notice).font(.system(size:12.5,weight:.medium)).lineLimit(2)
                if let missing = session.permissionNeeded {
                    Button("Fix access") { session.fixPermission(missing) }
                        .font(.system(size:12,weight:.bold)).fixedSize()
                } else {
                    Button { session.settings() } label: { Image(systemName:"gearshape") }
                        .accessibilityLabel("Open settings").help("Settings")
                }
                closeTray
            }.buttonStyle(.plain).padding(.horizontal,15).frame(height:session.trayHeight-8)
                .modifier(Plate(radius:17)).transition(.opacity.combined(with: .scale(scale:0.96)))
        }
    }
    private var closeTray: some View {
        Button { session.clearTray() } label: { Image(systemName:"xmark") }
            .accessibilityLabel("Dismiss").help("Dismiss")
    }

}

/// Keep the meter's observation and the popover's lifetime independent of the
/// editor. Switching between listening and work never replaces this view.
private struct PanelActivity: View {
    let session: ComposerSession
    let preferences: SettingsStore
    let caption: String?
    @State private var detailsOpen = false
    @AppStorage(MicrophoneRoute.preference) private var selectedInput = ""

    private var complete: Bool {
        !session.busy && !session.autoAsk && session.followUpMic == nil && session.pausedRequest == nil && session.reviewPill == nil
    }

    private var prompt: ActivityPrompt? {
        if let label = session.reviewPill {
            return .confirmation(label, cancel: { session.cancelOne(preferences) })
        }
        if session.pausedRequest != nil {
            return .paused(session.pauseLabel, resume: { session.resumeControl(preferences) },
                           cancel: { session.cancelOne(preferences) })
        }
        return nil
    }

    private func open() {
        if complete || session.mode == .preview { session.expand(true) }
        else { detailsOpen.toggle() }
    }

    private func stop() {
        detailsOpen = false
        if complete { session.clearTray() }
        else { session.stop() }
    }

    private var finishTurn:(()->Void)? {
        guard session.followUpMic==nil,session.reviewPill==nil,let id=session.finishOption else {return nil}
        return {session.finishRequest(id)}
    }

    var body: some View {
        let input=session.followUpMic ?? session
        let listening = input.mode == .recording || (input.autoAsk && !input.busy)
        CloudActivity(title: complete || session.connectionIssue != nil ? session.activityTitle : "",
                      recording: listening, complete: complete,
                      level: (listening || input.autoAsk) ? input.meter : 0,
                      motion: preferences.enabled("motionFX"), expand: open, stop: stop,
                      handsFree: input.autoAsk, issue: session.connectionIssue != nil,
                      sharing: session.agentActive, caption: caption, prompt: prompt, enteringFromBar:true,
                      stage:session.agentActive ? session.activityStage : nil,finishTurn:finishTurn)
            .frame(maxWidth: 420)
            .popover(isPresented: $detailsOpen, attachmentAnchor: .point(.bottom), arrowEdge: .bottom) {
                ActivityDetails(session: session, preferences: preferences)
                    .environment(\.colorScheme, .dark)
                    .onExitCommand { detailsOpen = false }
            }
            .onChange(of: complete) { _, done in if done { detailsOpen = false } }
            .onChange(of: session.reviewPill != nil) { _, reviewing in if reviewing { detailsOpen = false } }
            // Keep observing Settings even when the device picker is closed.
            .onChange(of: selectedInput) { _, uid in
                if session.autoAsk { session.switchInput(uid) }
            }
    }
}

private struct ActivityDetails: View {
    let session: ComposerSession
    let preferences: SettingsStore
    @Environment(\.dismiss) private var dismiss

    private var clip: Bool { session.mode == .recording && !session.autoAsk }
    private var current: Bool {
        session.pausedRequest != nil || (session.busy && session.mode != .recording)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.autoAsk || clip {
                MicrophoneStatus(session: session, motion: preferences.enabled("motionFX"))
                if session.autoAsk {
                    HStack(spacing:8) {
                        Label(session.voiceFocusTitle,systemImage:"person.wave.2")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("voiceFocus.mode")
                        if session.hasTemporaryVoice {
                            Spacer(minLength:0)
                            RelearnVoiceControl(session:session,profile:preferences.profile)
                        }
                    }
                    if session.voiceSharing.live(for: preferences.profile) {
                        GuestVoiceControl(session: session, profile: preferences.profile, live: true)
                    }
                    Toggle("Require “Cloudy”",isOn:Binding(
                        get:{preferences.enabled("addressVoice")},
                        set:{value in preferences.set("addressVoice",value ? "1" : "0")}
                    )).toggleStyle(.switch).accessibilityIdentifier("voiceFocus.address")
                }
                Divider()
            }
            if session.agentActive {
                Label("Screen context · "+session.selectedAgent, systemImage: "rectangle.inset.filled.and.person.filled")
                    .font(.callout.weight(.semibold))
            } else if session.autoAsk {
                Text("\(session.recognitionTitle) · \(session.hub?.destination ?? "OpenAI"). Desktop tasks share the display. Window tasks share only that window.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if clip {
                clipActions
            } else {
                taskActions
            }
        }
        .controlSize(.small)
        .padding(15)
        .frame(width: 310, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity.controls")
    }

    private var clipActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(session.canAsk ? "Ask and Edit send this recording to OpenAI for transcription." :
                    "Edit sends this recording to OpenAI for transcription.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if session.canAsk {
                    Button("Ask") {
                        dismiss()
                        session.finishVoice(preferences, ask: true)
                    }.accessibilityHint("Run the transcribed request")
                }
                Button("Edit") {
                    dismiss()
                    session.finishVoice(preferences)
                }.accessibilityHint("Review the transcript in the launch bar")
                Spacer()
                Button("Discard") { dismiss(); session.stop() }
            }
        }
    }

    private var taskActions: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let job=session.hub?.pinnedTask {
                HStack {
                    Text(job.target.name).lineLimit(1)
                    Spacer()
                    Button(job.paused ? "Resume" : "Pause") {job.setPaused(!job.paused)}
                    Button("Stop current") {dismiss();session.cancelOne(preferences)}
                }
            }
            if current {
                HStack {
                    if session.pausedRequest != nil {
                        Button("Resume") { dismiss(); session.resumeControl(preferences) }
                    } else if session.agentActive && session.reviewPill == nil {
                        Button("Pause") { dismiss(); session.pauseControl() }
                    }
                    Button(session.pausedRequest == nil ? "Stop current" : "Cancel") {
                        dismiss()
                        if session.autoAsk || session.pausedRequest != nil { session.cancelOne(preferences) }
                        else { session.stop() }
                    }.accessibilityIdentifier("activity.cancelCurrent")
                }
            }
            if session.autoAsk {
                HStack {
                    if !session.queuedSpeech.isEmpty {
                        let clear: (() -> Void)? = session.clearLater
                        if let clear {
                            Button("Clear later requests") { dismiss(); clear() }
                                .accessibilityIdentifier("activity.clearLater")
                        } else {
                            Button("Stop all requests") {
                                dismiss()
                                session.receiveSpokenTurn("stop everything", store: preferences)
                            }
                            .help("Stop the current request and clear later requests. Keep listening.")
                        }
                    }
                    Spacer()
                    Button("Stop listening") { dismiss(); session.stop() }
                        .accessibilityHint("Stop the foreground task and clear queued requests. Background tasks can continue.")
                }
            }
        }
    }
}
