import AssistantCore
import SwiftUI
import ImageIO
import AppKit
import QuartzCore

/// The shared material is drawn in the whole window so the colors continue
/// behind the sidebar and through the grouped controls.
struct CloudBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    var body: some View {
        let dark = scheme == .dark
        GeometryReader { geo in
            let d = max(geo.size.width,geo.size.height)
            ZStack {
                Color(rgb:dark ? 0x192449 : 0xf3effc)
                if !opaque {
                    RadialGradient(colors:[Color(rgb:dark ? 0x6464a5 : 0xbedfff),.clear],
                        center:.init(x:0.06,y:0.08),startRadius:0,endRadius:d*0.64)
                    RadialGradient(colors:[Color(rgb:dark ? 0x937fc5 : 0xffdaec),.clear],
                        center:.init(x:0.96,y:0.04),startRadius:0,endRadius:d*0.46)
                    RadialGradient(colors:[Color(rgb:dark ? 0x305575 : 0xffe6d9),.clear],
                        center:.init(x:0.02,y:1.02),startRadius:0,endRadius:d*0.52)
                    RadialGradient(colors:[Color(rgb:dark ? 0x454581 : 0xdbe7ff),.clear],
                        center:.init(x:0.72,y:0.89),startRadius:0,endRadius:d*0.59)
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct Reaction {
    var y: Double = 0
    var tilt: Double = 0
    var scale: Double = 1
}

/// Keep the idle loop entirely in the compositor. A repeating animation on the
/// entire SwiftUI label kept flushing the window even with no input. The
/// surrounding button still owns hover, accessibility and one-shot reactions.
private struct FloatingCompanion: NSViewRepresentable {
    let image: CGImage
    let dark: Bool

    final class Artwork: NSView {
        private let avatar = CALayer()
        private let stars = (0..<3).map { _ in CAShapeLayer() }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = false
            avatar.minificationFilter = .trilinear
            avatar.contentsGravity = .resizeAspect
            avatar.bounds = CGRect(x: 0, y: 0, width: 92, height: 92)
            avatar.shadowOpacity = 0.24
            avatar.shadowRadius = 8
            avatar.shadowOffset = CGSize(width: 0, height: -6)
            layer?.addSublayer(avatar)
            for (i,star) in stars.enumerated() {
                let side: CGFloat = [11,7,13][i]
                let path = CGMutablePath()
                let mid = CGPoint(x: side/2, y: side/2)
                let top = CGPoint(x: mid.x, y: side)
                path.move(to: top)
                for tip in [CGPoint(x: side, y: mid.y), CGPoint(x: mid.x, y: 0),
                            CGPoint(x: 0, y: mid.y), top] {
                    path.addQuadCurve(to: tip, control: mid)
                }
                path.closeSubpath()
                star.path = path
                star.bounds = CGRect(origin: .zero, size: CGSize(width: side,height: side))
                star.position = CGPoint(x: [7,16,112][i], y: [58,73,41][i])
                star.contentsScale = 3
                layer?.addSublayer(star)
            }
        }

        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func display(_ image: CGImage, dark: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let previous = avatar.contents
            if let previous, (previous as AnyObject) !== image {
                let dissolve = CATransition()
                dissolve.type = .fade
                dissolve.duration = 0.11
                avatar.add(dissolve,forKey: "expression")
            }
            avatar.contents = image
            avatar.position = CGPoint(x: dark ? 59 : 62.6, y: dark ? 49.5 : 51)
            avatar.shadowColor = (dark ? NSColor(srgbRed: 0.086, green: 0.063, blue: 0.212, alpha: 1)
                                       : NSColor(srgbRed: 0.569, green: 0.459, blue: 0.620, alpha: 1)).cgColor
            let glow = dark ? NSColor(srgbRed: 1, green: 0.92, blue: 0.675, alpha: 1) : .white
            for star in stars { star.fillColor = glow.cgColor }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for layer in [avatar] + stars { layer.removeAllAnimations() }
            guard window != nil else { return }
            func breathe(_ layer: CALayer, _ path: String, from: Double, to: Double) {
                let pulse = CABasicAnimation(keyPath: path)
                pulse.fromValue = from
                pulse.toValue = to
                pulse.duration = 2.9
                pulse.repeatCount = .infinity
                pulse.autoreverses = true
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(pulse,forKey: path)
            }
            breathe(avatar,"transform.translation.y",from: 0,to: 2.5)
            for (i,star) in stars.enumerated() {
                breathe(star,"opacity",from: i == 0 ? 1 : 0.56,to: i == 0 ? 0.56 : 1)
                breathe(star,"transform.scale",from: i == 0 ? 1 : 0.72,to: i == 0 ? 0.72 : 1)
            }
        }
    }
    func makeNSView(context: Context) -> Artwork { Artwork(frame: CGRect(x:0,y:0,width:122,height:96)) }
    func updateNSView(_ view: Artwork, context: Context) { view.display(image,dark:dark) }
}

struct CloudCompanion: View {
    let reaction: Int
    let animated: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false
    @State private var playing: CompanionReaction?
    private static func frames(_ name:String) -> [CGImage] {
        guard let file = Bundle.main.url(forResource:name,withExtension:"png"),
              let provider = CGImageSourceCreateWithURL(file as CFURL,nil),
              let image = CGImageSourceCreateImageAtIndex(provider,0,nil) else { return [] }
        return CompanionReaction.allCases.compactMap { mood in
            guard let rect = mood.rect(width:image.width,height:image.height) else { return nil }
            return image.cropping(to:rect)
        }
    }
    private static let clouds = frames("CloudReactions")
    private static let moons = frames("MoonReactions")
    private var action: CompanionReaction { .at(reaction) }
    private var pose: CompanionReaction {
        playing ?? (hover && animated ? .bright : scheme == .dark ? .sleepy : .smile)
    }

    var body: some View {
        let dark = scheme == .dark
        let frames = dark ? Self.moons : Self.clouds
        ZStack {
            Group {
                if frames.count == CompanionReaction.allCases.count, animated {
                    FloatingCompanion(image: frames[pose.rawValue], dark: dark)
                        .frame(width: 122, height: 96).allowsHitTesting(false)
                } else {
                    ZStack {
                        ForEach(0..<3,id:\.self) { i in
                            Image(systemName:"sparkle").font(.system(size:[11,7,13][i]))
                                .foregroundStyle(Color(rgb:dark ? 0xffebac : 0xffffff))
                                .offset(x:[-54,-45,51][i],y:[-10,-25,7][i])
                        }
                        if frames.count == CompanionReaction.allCases.count {
                            Image(decorative:frames[pose.rawValue],scale:3).resizable().interpolation(.high)
                                .frame(width:92,height:92)
                                .offset(x:dark ? -2 : 1.6,y:dark ? -1.5 : -3)
                                .shadow(color:Color(rgb:dark ? 0x161036 : 0x91759e).opacity(0.24),radius:8,y:6)
                        } else {
                            Image(systemName:dark ? "moon.stars.fill" : "cloud.fill").font(.system(size:51))
                        }
                    }
                }
            }
            .rotationEffect(.degrees(animated && hover ? -4 : 0))
            .keyframeAnimator(initialValue:Reaction(),trigger:animated ? reaction : 0) { content, r in
                content.scaleEffect(r.scale).rotationEffect(.degrees(r.tilt)).offset(y:r.y)
            } keyframes: { _ in
                KeyframeTrack(\.y) {
                    CubicKeyframe(action.lift,duration:0.15)
                    SpringKeyframe(0,duration:0.4,spring:.smooth)
                }
                KeyframeTrack(\.tilt) {
                    CubicKeyframe(action.tilt,duration:0.19)
                    SpringKeyframe(0,duration:0.36,spring:.snappy)
                }
                KeyframeTrack(\.scale) {
                    CubicKeyframe(1.045,duration:0.14)
                    SpringKeyframe(1,duration:0.36,spring:.smooth)
                }
            }
        }.frame(width:122,height:96).contentShape(Rectangle())
        .onHover { over in withAnimation(animated ? .smooth(duration:0.25) : nil) { hover = over } }
        .task(id:reaction) {
            guard reaction > 0 else { return }
            playing = action
            do { try await Task.sleep(for:.seconds(2.8)) } catch { return }
            playing = nil
        }
        .accessibilityHidden(true)
    }
}

struct PearlControl: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduce
    func makeBody(configuration:Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduce ? 0.955 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(reduce ? nil : .spring(response:0.2,dampingFraction:0.82),value:configuration.isPressed)
    }
}

struct PearlSwitch: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduce
    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        return Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(LinearGradient(colors:(configuration.isOn ?
                    (dark ? [0xe1cdff,0xaa99fb] : [0x91e6be,0x41b888]) :
                    (dark ? [0x44547a,0x4c5b7b] : [0xcbd1e4,0xd5d9e8])).map(Color.init(rgb:)),
                    startPoint:.top,endPoint:.bottom))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.36),lineWidth:0.8))
                .overlay {
                    Circle().fill(.white.gradient).shadow(color:.black.opacity(0.2),radius:1.7,y:1)
                        .padding(2).offset(x:configuration.isOn ? 9 : -9)
                }
                .frame(width:44,height:26)
                .animation(reduce ? nil : .spring(response:0.25,dampingFraction:0.86),value:configuration.isOn)
        }.buttonStyle(PearlControl()).opacity(enabled ? 1 : 0.54)
            .accessibilityRepresentation { Toggle(isOn:configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

struct PearlSegment: View {
    let items: [String]
    @Binding var value: String
    let available: (String) -> Bool
    @Namespace private var highlight
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        let dark = scheme == .dark
        HStack(spacing:0) {
            ForEach(items,id:\.self) { item in
                let picked = item == value
                Button { value = item } label: {
                    Text(item).font(.system(size:12.5,weight:picked ? .semibold : .regular,design:.rounded))
                        .foregroundStyle(picked ? Color(rgb:0x25304e) : SurfaceColors(scheme).ink.opacity(available(item) ? 0.87 : 0.50))
                        .frame(maxWidth:.infinity,minHeight:29).contentShape(Capsule())
                        .background {
                            if picked {
                                Capsule().fill(LinearGradient(colors:[Color(rgb:dark ? 0xf3eaff : 0xf2faff),
                                    Color(rgb:dark ? 0xc9b5ff : 0xaad5ff)],startPoint:.top,endPoint:.bottom))
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.7),lineWidth:0.8))
                                    .shadow(color:Color(rgb:0x242752).opacity(0.16),radius:3,y:2)
                                    .matchedGeometryEffect(id:"choice",in:highlight)
                            }
                        }
                }.buttonStyle(PearlControl()).disabled(!available(item))
                    .accessibilityLabel(item).accessibilityAddTraits(picked ? .isSelected : [])
                    .help(available(item) ? item : "Choose a compatible model to use " + item)
            }
        }.padding(3).background(.primary.opacity(dark ? 0.09 : 0.055),in:Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.27),lineWidth:0.8).allowsHitTesting(false))
            .animation(reduce ? nil : .spring(response:0.28,dampingFraction:0.87),value:value)
    }
}

extension SurfaceColors {
    var ink: Color { Color(rgb:dark ? 0xf7f6ff : 0x292e54) }
}

struct RowSymbol: View {
    let name: String
    let hue: Int
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let accent = Color(rgb:hue)
        Image(systemName:name).font(.system(size:19,weight:.semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(LinearGradient(colors:scheme == .dark ? [.white,accent.opacity(0.92)] : [accent,accent.opacity(0.80)],
                                            startPoint:.topLeading,endPoint:.bottomTrailing))
            .shadow(color:accent.opacity(0.22),radius:2,y:2)
            .frame(width:28,height:28).accessibilityHidden(true)
    }
}

/// A compact, scrollable list with real button hit targets, including the
/// text and trailing space. Never send an unsupported choice to the store.
struct PearlChoice: View {
    let title:String
    let items:[String]
    @Binding var selection:String
    let available:(String)->Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var open = false
    @State private var hovered = false
    @State private var over:String?
    private var colors:SurfaceColors { .init(scheme) }

    var body:some View {
        Button { open.toggle() } label: {
            HStack(spacing:8) {
                Text(selection).font(.system(size:14,weight:.medium,design:.rounded)).lineLimit(1)
                Image(systemName:"chevron.down").font(.system(size:10,weight:.semibold))
                    .rotationEffect(.degrees(open ? 180 : 0))
            }
            .padding(.horizontal,13).frame(height:31)
            .background(.white.opacity(hovered || open ? 0.24 : 0.001),in:Capsule())
            .contentShape(Capsule())
        }.buttonStyle(PearlControl())
            .accessibilityLabel(title).accessibilityValue(selection)
            .onHover { hovered = $0 }
            .animation(reduce ? nil : .easeOut(duration:0.15),value:hovered)
            .popover(isPresented:$open,arrowEdge:.bottom) {
                VStack(alignment:.leading,spacing:6) {
                    Text(title).font(.system(size:12,weight:.semibold,design:.rounded))
                        .foregroundStyle(colors.footnote).padding(.leading,12)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing:2) {
                                ForEach(items,id:\.self) { value in choice(value).id(value) }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height:min(380,CGFloat(items.count)*31-2))
                        .onAppear { proxy.scrollTo(selection,anchor:.center) }
                    }
                    if items.contains(where:{ !available($0) }) {
                        Text("Dimmed options are unavailable for this model.")
                            .font(.caption).foregroundStyle(colors.footnote)
                            .fixedSize(horizontal:false,vertical:true).padding(.horizontal,10)
                    }
                }.padding(12).frame(width:240)
                    .foregroundStyle(colors.ink).background(CloudBackdrop())
                    .environment(\.colorScheme,scheme).onExitCommand { open = false }
            }
    }

    private func choice(_ item:String) -> some View {
        let picked = selection == item
        let enabled = available(item)
        return Button {
            selection = item
            open = false
        } label: {
            HStack {
                Text(item).font(.system(size:13,weight:picked ? .semibold : .medium,design:.rounded))
                Spacer()
                if picked { Image(systemName:"checkmark").font(.system(size:12,weight:.bold)) }
                else if !enabled { Image(systemName:"minus").font(.caption) }
            }.padding(.horizontal,12).frame(height:29)
                .background(.white.opacity(over == item ? 0.32 : picked ? 0.21 : 0),in:RoundedRectangle(cornerRadius:12))
                .contentShape(Rectangle())
        }.buttonStyle(PearlControl()).disabled(!enabled).opacity(enabled ? 1 : 0.54)
            .accessibilityLabel(item).accessibilityAddTraits(picked ? .isSelected : [])
            .onHover { entered in
                if entered && enabled { over = item }
                else if over == item { over = nil }
            }
            .animation(reduce ? nil : .easeOut(duration:0.12),value:over)
    }
}
