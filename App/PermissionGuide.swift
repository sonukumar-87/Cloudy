import AppKit
import ApplicationServices
import AssistantPermissions
import Carbon.HIToolbox
import SwiftUI

private struct GuideArrow: Shape {
    let leading: Bool
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let x = leading ? rect.maxX : rect.minX
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: leading ? rect.minX : rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: x, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct Callout: View {
    let title: String
    let instruction: String
    let position: GuidePlacement

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(instruction).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 9)
            GuideArrow(leading: position.leadingArrow)
                .fill(Color(nsColor: .windowBackgroundColor))
                .frame(width: 10, height: 16)
                .offset(x: position.leadingArrow ? 0 : 290, y: position.arrowY - 8)
                .accessibilityHidden(true)
        }
    }
}

/// A visual hint only. No AX actions, text values, key events or screen images.
@MainActor
final class PermissionGuide {
    private var panel: NSPanel?
    private var previous: GuidePlacement?
    private var observed: AXObserver?
    private var appPID: pid_t?
    private var listening = false
    private var invalidated = true
    private var refreshed = Date.distantPast

    func dismiss() {
        hide()
        if let observed {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observed), .commonModes)
        }
        observed = nil
        appPID = nil
        listening = false
    }

    private func hide() {
        panel?.orderOut(nil)
        previous = nil
        invalidated = true
    }

    private func observe(_ app: AXUIElement, pid: pid_t) {
        if appPID == pid { return }
        dismiss()
        appPID = pid
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                let guide = Unmanaged<PermissionGuide>.fromOpaque(context).takeUnretainedValue()
                guide.hide()
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        observed = observer
        for item in [kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification, kAXSheetCreatedNotification,
                     kAXWindowMovedNotification, kAXWindowResizedNotification, kAXLayoutChangedNotification] {
            if AXObserverAddNotification(observer, app, item as CFString,
                                         Unmanaged.passUnretained(self).toOpaque()) == .success {
                listening = true
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func update(capability: Capability) {
        guard !IsSecureEventInputEnabled(),
              let active = NSWorkspace.shared.frontmostApplication,
              active.bundleIdentifier == "com.apple.systempreferences",
              active.isActive, AXIsProcessTrusted() else { dismiss(); return }
        guard invalidated || !listening || Date().timeIntervalSince(refreshed) > 0.65 else { return }
        let app = AXUIElementCreateApplication(active.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.08)
        observe(app, pid: active.processIdentifier)
        guard let window = element(app, kAXFocusedWindowAttribute),
              attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              let children = attribute(window, kAXChildrenAttribute) as? [AXUIElement],
              !children.contains(where: { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }),
              let title = attribute(window, kAXTitleAttribute) as? String,
              title == capability.pane,
              let target = targetRect(window),
              let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(target) }),
              let placement = GuidePlacement.position(near: target, in: screen.visibleFrame, height: 120),
              active.isActive, !IsSecureEventInputEnabled() else { hide(); return }
        let decision = GuideDecision.decide(.scopedList, front: .settings, trusted: true, paneMatches: true, targetMatches: true)
        guard decision.visible && decision.arrow else { hide(); return }
        refreshed = Date()
        invalidated = false
        guard placement != previous else { return }
        previous = placement
        let hint = panel ?? NSPanel(contentRect: placement.frame, styleMask: [.nonactivatingPanel, .borderless],
                                   backing: .buffered, defer: false)
        let animate = !hint.isVisible
        hint.isReleasedWhenClosed = false
        hint.level = .floating
        hint.hidesOnDeactivate = false
        hint.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        hint.isOpaque = false
        hint.backgroundColor = .clear
        hint.ignoresMouseEvents = true
        hint.hasShadow = true
        hint.contentView = NSHostingView(rootView: Callout(title: capability.title,
                                                           instruction: decision.stage.instructions,
                                                           position: placement))
        hint.setFrame(placement.frame, display: true)
        panel = hint
        hint.alphaValue = animate ? 0 : 1
        hint.orderFrontRegardless()
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.09 : 0.26
                hint.animator().alphaValue = 1
            }
        }
    }

    private func attribute(_ target: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(target, key as CFString, &result) == .success else { return nil }
        return result
    }

    private func element(_ target: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(target, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func frame(_ target: AXUIElement) -> CGRect? {
        guard let origin = attribute(target, kAXPositionAttribute), CFGetTypeID(origin) == AXValueGetTypeID(),
              let size = attribute(target, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID(),
              let primary = NSScreen.screens.first else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(origin as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        point.y = primary.frame.maxY - point.y - dimensions.height
        return .init(origin: point, size: dimensions)
    }

    private func targetRect(_ window: AXUIElement) -> CGRect? {
        guard let bounds = frame(window) else { return nil }
        var stack = [window]
        var remaining = 180
        var results: [CGRect] = []
        while remaining > 0, let node = stack.popLast() {
            guard !IsSecureEventInputEnabled() else { return nil }
            remaining -= 1
            guard let role = attribute(node, kAXRoleAttribute) as? String else { continue }
            if [kAXSheetRole, kAXDialogSubrole].contains(role) { return nil }
            if [kAXCheckBoxRole, "AXSwitch"].contains(role) {
                let label = attribute(node, kAXTitleAttribute) as? String ?? attribute(node, kAXDescriptionAttribute) as? String
                let identifier = attribute(node, kAXIdentifierAttribute) as? String
                guard (identifier == Bundle.main.bundleIdentifier || ["Cloudy", "Desktop Assistant", "DesktopAssistant"].contains(label ?? "")),
                      let rect = frame(node), bounds.contains(rect) else { continue }
                results.append(rect)
            } else if [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, kAXListRole, kAXOutlineRole,
                       kAXTableRole, kAXRowRole, kAXSplitGroupRole, kAXCellRole].contains(role) {
                if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                    stack.append(contentsOf: children.prefix(remaining))
                }
            }
        }
        guard results.count == 1 && stack.isEmpty else { return nil }
        return results.first
    }
}

/// A user-driven file drag, independent of the optional Accessibility guide.
/// Supply only this signed app's file URL. Never allow moving or deleting the bundle.
private final class BundleDragView: NSImageView, NSDraggingSource {
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor:.openHand) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        guard let image, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let item = NSDraggingItem(pasteboardWriter:Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds,contents:image)
        let session = beginDraggingSession(with:[item],event:event,source:self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }
    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { [.copy, .generic] }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
}

struct AppDragIcon: NSViewRepresentable {
    func makeNSView(context: Context) -> NSImageView {
        let icon = BundleDragView()
        icon.image = NSWorkspace.shared.icon(forFile:Bundle.main.bundlePath)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.isEditable = false
        icon.toolTip = "Drag Cloudy to the app list or the + dialog"
        icon.setAccessibilityLabel("Drag Cloudy")
        return icon
    }
    func updateNSView(_ nsView: NSImageView,context:Context) {}
}

/// Always in the same window as the user's setup action. Holding or dragging
/// the icon must never dismiss the guide, even when another app takes focus.
struct DragTile: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var breathe = false
    var size: CGFloat = 84
    var body: some View {
        ZStack {
            Circle().fill(.white.opacity(0.18))
            Circle().stroke(.white.opacity(0.7),style:StrokeStyle(lineWidth:1.5,dash:[4,4]))
                .opacity(!reduced && breathe ? 0.52 : 1)
                .animation(reduced ? nil : .easeInOut(duration:1.9).repeatForever(autoreverses:true),value:breathe)
                .allowsHitTesting(false)
            AppDragIcon().frame(width:size,height:size)
        }.frame(width:size+8,height:size+8).onAppear { breathe = true }
    }
}

struct DragCard: View {
    let capability: Capability
    let progress: String
    let back: () -> Void
    let skip: () -> Void
    let open: () -> Void
    let waiting: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        VStack(spacing:0) {
            DragTile(size:76)
                .frame(maxWidth:.infinity).frame(height:108)
                .background { PaintedSky(night:scheme == .dark).ignoresSafeArea(edges:.top) }
            VStack(spacing:9) {
                HStack(spacing:5) {
                    Text("Drag this app").font(.system(size:16,weight:.semibold,design:.rounded))
                    Image(systemName:"arrow.right").font(.system(size:13,weight:.semibold))
                }
                Text(capability.pane).font(.system(size:12.5,weight:.medium))
                    .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                Text(waiting ? "Turn on the switch. If macOS asks, reopen the app." :
                        "Drop on the list or use +. Turn on Cloudy.")
                    .font(.system(size:12)).foregroundStyle(SurfaceColors(scheme).footnote)
                    .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                Button("Reopen pane",action:open).buttonStyle(.link).font(.callout)
                Spacer(minLength:1)
                HStack {
                    Button("Back",action:back)
                    Spacer()
                    Text(progress).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Skip",action:skip)
                }.buttonStyle(.plain).font(.system(size:12,weight:.medium))
            }.padding(.horizontal,12).padding(.top,12).padding(.bottom,14)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(SurfaceColors(scheme).canvas.ignoresSafeArea())
            .onExitCommand(perform:back)
    }
}

/// Locate only the outer bounds of the Settings process. No window titles,
/// other applications' contents or screenshots are needed for placement.
@MainActor enum PrivacyPaneFrame {
    static func cardRect() -> CGRect? {
        guard let screen = NSScreen.screens.first else { return nil }
        let app = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.systempreferences").first
        var target: CGRect?
        if let app, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID)
            as? [[String:Any]] {
            for info in list {
                guard info[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier,
                      info[kCGWindowLayer as String] as? Int == 0,
                      let data = info[kCGWindowBounds as String] as? [String:Any],
                      var frame = CGRect(dictionaryRepresentation:data as CFDictionary),
                      frame.width > 540, frame.height > 380 else { continue }
                frame.origin.y = screen.frame.maxY - frame.maxY
                target = frame
                break
            }
        }
        let display = target.flatMap { r in NSScreen.screens.first { $0.frame.contains(CGPoint(x:r.midX,y:r.midY)) } }
        return AccessTour.position(window:target,area:(display ?? NSScreen.main ?? screen).visibleFrame)
    }
}
