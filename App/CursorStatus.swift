import AppKit
import SwiftUI

/// Transient composer feedback. The desktop agent owns the only in-flight cursor.
enum CursorCue: Equatable {
    case listening, thinking, working, writing, done, missing, error(String)

    var caption: String {
        switch self {
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .working: "Working"
        case .writing: "Writing"
        case .done: "Done"
        case .missing: "No match found"
        case .error(let reason): reason
        }
    }
    var tint: Color {
        switch self {
        case .done: Color(rgb:0x78e4ad)
        case .missing,.error: Color(rgb:0xff809e)
        default: Color(rgb:0xffac89)
        }
    }
    var lifetime: Duration? {
        switch self {
        case .done: .milliseconds(1350)
        case .missing,.error: .milliseconds(2600)
        default: nil
        }
    }

    static func placement(compact:Bool,editorHeight:CGFloat,extra:CGFloat) -> CGPoint {
        if compact { return CGPoint(x:143,y:14) }
        return CGPoint(x:0, y:min(411,editorHeight+extra+17))
    }
}

@MainActor @Observable final class CursorStatus {
    private(set) var current:CursorCue?
    private var hide:Task<Void,Never>?
    func show(_ cue:CursorCue?) {
        hide?.cancel()
        current = cue
        guard let duration = cue?.lifetime else { return }
        hide = Task { [weak self] in
            do { try await Task.sleep(for:duration) } catch { return }
            if self?.current == cue { self?.current = nil }
        }
    }
}

struct CloudPointer:View {
    let cue:CursorCue
    let motion:Bool
    let level:Double
    let stop:()->Void
    var demo = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var changed = Date()
    private var active:Bool { cue.lifetime == nil }
    var body:some View {
        let animate = motion && !reduced
        TimelineView(.animation(minimumInterval:1.0/60,paused:!animate)) { clock in
            let age = max(0,clock.date.timeIntervalSince(changed))
            let pulse = active && animate ? 0.5 - 0.5*cos(age*4.6) : 0
            let wiggle = animate && !active && cue != .done && age < 0.32 ? sin(age*39)*1.6*(1-age/0.32) : 0
            VStack(spacing:5) {
                if demo {
                    let arrow = Path(CursorFlight.outline(contact: false))
                        .applying(.init(a:1,b:0,c:0,d:-1,tx:5,ty:5))
                    arrow.fill(.black).overlay(arrow.stroke(.white,style:.init(lineWidth:1.2,lineJoin:.round)))
                        .shadow(color:.black.opacity(0.38),radius:2.1,y:1.3)
                        .frame(width:22,height:22)
                        .offset(y:active && animate ? 1-2*pulse : 0)
                        .allowsHitTesting(false)
                }
                HStack(spacing:6) {
                    Circle().fill(cue.tint).frame(width:5,height:5)
                        .shadow(color:cue.tint.opacity(0.55+pulse*0.35),radius:2+pulse)
                    Text(cue.caption).font(.system(size:11.5,weight:.medium))
                        .foregroundStyle(.white).lineLimit(1).contentTransition(.opacity)
                    if active {
                        Button(action:stop) {
                            Circle().fill(.white.opacity(0.14)).frame(width:15,height:15)
                                .overlay(RoundedRectangle(cornerRadius:1).fill(.white).frame(width:5,height:5))
                                .frame(width:19,height:22).contentShape(Rectangle())
                        }.buttonStyle(PearlControl()).accessibilityLabel("Stop task")
                    }
                }
                .padding(.leading,9).padding(.trailing,active ? 3 : 9).frame(height:22)
                .background(Color(rgb:0x1b1b1e).opacity(0.98),in:Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.17),lineWidth:0.65))
                .shadow(color:.black.opacity(0.25),radius:3,y:1)
                .offset(y:wiggle)
            }
        }
        .frame(width:194,height:demo ? 68 : 24)
        .accessibilityElement(children:.contain).accessibilityIdentifier("cloudy.pointer")
        .onChange(of:cue) { _,_ in changed = Date() }
    }
}
