import AppKit
import SwiftUI
import QuartzCore

/// Opt-in local rendering exercise. No mouse events, API, audio or capture.
/// Intervals are measured at display-link callbacks on the main run loop.
/// They are not a GPU presentation fence or a pointer-to-photon measurement.
@MainActor @Observable final class MotionMeter: NSObject {
    static let shared = MotionMeter()
    private(set) var target: String?
    private(set) var summary = ""
    private(set) var running = false
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var start: CFTimeInterval = 0
    @ObservationIgnored private var last: CFTimeInterval = 0
    @ObservationIgnored private var step = -1
    @ObservationIgnored private var intervals:[Double] = []
    @ObservationIgnored private var frameChanges = 0
    @ObservationIgnored private var includesBar = false
    @ObservationIgnored private var timeout:Task<Void,Never>?
    private let sequence = ["General","Voice","Appearance","Permissions","Appearance","Voice","General","Voice",
                            "Speed and settings","Voice input","Speed and settings","Voice input"]
    var barTarget: String? {
        guard includesBar, let target, ["Voice input","Speed and settings"].contains(target) else { return nil }
        return target
    }
    func frameChanged() { if running { frameChanges += 1 } }

    func begin() {
        guard !running, let view = NSApp.windows.first(where: { $0.identifier?.rawValue == "settings" && $0.isVisible })?.contentView else { return }
        includesBar = NSApp.windows.contains { window in
            guard let panel = window as? ShortcutPanel, let session = panel.session else { return false }
            return panel.isVisible && !session.busy && !session.hasTray && !session.optionsOpen && session.draft.isEmpty
        }
        intervals = []
        step = -1
        summary = ""
        running = true
        start = CACurrentMediaTime() + 0.25
        last = 0
        frameChanges = 0
        let timer = view.displayLink(target:self,selector:#selector(tick(_:)))
        timer.add(to:.main,forMode:.common)
        link = timer
        timeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(7)) } catch { return }
            self?.finish()
        }
    }
    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        guard now >= start else { return }
        if last > 0 { intervals.append(1000*(now-last)) }
        last = now
        let index = Int((now - start)/0.24)
        guard index != step else { return }
        step = index
        if index >= (includesBar ? sequence.count : 8) { finish(); return }
        target = sequence[index]
    }
    func finish() {
        guard running else { return }
        link?.invalidate()
        link = nil
        timeout?.cancel()
        target = nil
        running = false
        let data = intervals.sorted()
        guard data.count > 5 else { summary = "Check interrupted"; return }
        let scope = includesBar ? "Sidebar + bar" : "Sidebar"
        let stats = String(format:"%d intervals · median %.1f ms · p95 %.1f ms · max %.1f ms",
                           data.count,data[data.count/2],data[Int(Double(data.count-1)*0.95)],data.last ?? 0)
        summary = scope + " · " + stats + (includesBar ? " · \(frameChanges) bar resizes" : "")
    }
}

struct MotionCheckButton: View {
    private let meter = MotionMeter.shared
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Button(meter.running ? "Checking…" : "Check smoothness") { meter.begin() }
                .buttonStyle(SoftButton()).disabled(meter.running)
            if !meter.summary.isEmpty {
                Text(meter.summary).font(.caption).monospacedDigit().fixedSize(horizontal:false,vertical:true)
                    .accessibilityIdentifier("motion.summary")
            }
        }.onDisappear { meter.finish() }
    }
}
