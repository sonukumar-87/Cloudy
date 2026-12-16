import SwiftUI
import AssistantCore

/// Shared, system-appearance-aware surfaces. The painted sky is confined to
/// illustrations so that text fields, lists and focus rings keep their contrast.
struct SurfaceColors {
    let dark: Bool
    init(_ scheme: ColorScheme) { dark = scheme == .dark }
    var canvas: Color { dark ? Color(rgb:0x202b54) : Color(rgb:0xf1effb) }
    var side: Color { dark ? Color(rgb:0x191a1d) : Color(rgb:0xf1f1f0) }
    var panel: Color { dark ? Color(rgb:0x354574) : .white }
    var selection: Color { dark ? Color(rgb:0x33353a) : Color(rgb:0xe2e4e8) }
    var rule: Color { Color.primary.opacity(dark ? 0.105 : 0.085) }
    var accent: Color { dark ? Color(rgb:0xb6caff) : Color(rgb:0x43568a) }
    var footnote: Color { dark ? Color(rgb:0xd3d9f1) : Color(rgb:0x646684) }
}

extension Color {
    init(rgb: Int) {
        self.init(red:Double((rgb >> 16) & 255) / 255, green:Double((rgb >> 8) & 255) / 255,
                  blue:Double(rgb & 255) / 255)
    }
}

struct SoftCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        let colors = SurfaceColors(scheme)
        let outline = RoundedRectangle(cornerRadius:29,style:.continuous)
        let fill = colors.dark ? Color(rgb:0x889de6).opacity(0.19) : Color.white.opacity(0.52)
        content.padding(.horizontal,21).padding(.vertical,7)
            .frame(maxWidth:.infinity,alignment:.leading)
            .background(opaque ? colors.panel : fill,in:outline)
            .overlay(outline.strokeBorder(LinearGradient(colors:[.white.opacity(colors.dark ? 0.32 : 0.94),
                .white.opacity(colors.dark ? 0.10 : 0.44)],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:0.95)
                .allowsHitTesting(false))
            .background(outline.fill(.black.opacity(0.001))
                .shadow(color:Color(rgb:0x293260).opacity(0.12),radius:12,y:6))
    }
}

struct SoftButton: ButtonStyle {
    var primary = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduced
    func makeBody(configuration: Configuration) -> some View {
        let ink: Color = scheme == .dark ? .white : Color(rgb:0x1d1e21)
        let paper: Color = scheme == .dark ? Color(rgb:0x1d1e21) : .white
        configuration.label.font(.system(size:12.5,weight:.medium))
            .foregroundStyle(primary ? paper : ink)
            .padding(.horizontal,14).frame(minHeight:30)
            .background(primary ? ink : ink.opacity(configuration.isPressed ? 0.16 : 0.08),in:Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.46)
            .scaleEffect(!reduced && configuration.isPressed ? 0.965 : 1)
            .animation(reduced ? nil : .spring(response:0.19,dampingFraction:0.88),value:configuration.isPressed)
    }
}

private struct Bank: Shape {
    let far: Bool
    func path(in frame: CGRect) -> Path {
        var p = Path()
        p.move(to:CGPoint(x:0,y:1))
        p.addLine(to:CGPoint(x:0,y:far ? 0.90 : 0.79))
        if far {
            p.addCurve(to:CGPoint(x:0.63,y:0.78),control1:CGPoint(x:0.21,y:0.53),control2:CGPoint(x:0.46,y:1.04))
            p.addCurve(to:CGPoint(x:1,y:0.49),control1:CGPoint(x:0.82,y:0.44),control2:CGPoint(x:0.90,y:0.68))
        } else {
            p.addCurve(to:CGPoint(x:0.46,y:0.95),control1:CGPoint(x:0.17,y:0.74),control2:CGPoint(x:0.31,y:0.96))
            p.addCurve(to:CGPoint(x:1,y:0.72),control1:CGPoint(x:0.69,y:0.94),control2:CGPoint(x:0.80,y:0.60))
        }
        p.addLine(to:CGPoint(x:1,y:1))
        p.closeSubpath()
        return p.applying(.init(scaleX:frame.width,y:frame.height))
    }
}

/// A soft illustrated horizon, in day or twilight. No screen contents are sampled.
struct PaintedSky: View {
    var night: Bool
    var hills = true
    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            let sun = min(h * 0.52,w * 0.145)
            ZStack(alignment:.topLeading) {
                LinearGradient(colors:(night ? [0x273054,0x737ab6,0xefaba0] :
                    [0xb4d9ff,0xdfe6fc,0xffd0bc]).map(Color.init(rgb:)),startPoint:.top,endPoint:.bottom)
                RadialGradient(colors:[Color(rgb:0xffddad).opacity(0.93),Color(rgb:0xffb69d).opacity(0.45),.clear],
                               center:.init(x:0.75,y:0.82),startRadius:0,endRadius:w*0.38)
                Circle().fill(Color(rgb:0xfff3d3))
                    .shadow(color:Color(rgb:0xffe0b4).opacity(0.9),radius:sun*0.46)
                    .frame(width:sun,height:sun).position(x:w*0.743,y:h*0.69)
                if hills {
                    Bank(far:true).fill(LinearGradient(colors:(night ? [0x7277ad,0x967eaa,0x525d97] :
                        [0xb3c8ef,0xe7bdd4,0x97b1e8]).map(Color.init(rgb:)),startPoint:.leading,endPoint:.trailing))
                    Bank(far:false).fill(LinearGradient(colors:(night ? [0x424e86,0x6f70a1,0x394775] :
                        [0x9fc0eb,0xb5b7e3,0x849ed9]).map(Color.init(rgb:)),startPoint:.leading,endPoint:.trailing))
                }
                Canvas { context, size in
                    for (x,y,r) in [(0.54,0.31,2.3),(0.64,0.19,1.1),(0.91,0.23,3.3),
                                    (0.93,0.42,1.3),(0.59,0.50,1.2),(0.715,0.23,1.6),(0.43,0.64,1.8)] {
                        let center = CGPoint(x:w*x,y:h*y)
                        let radius = r * min(2.3,max(0.6,h/95))
                        var star = Path()
                        star.move(to: CGPoint(x:center.x-radius,y:center.y))
                        for (dx,dy) in [(0.0,-1.4),(1.0,0.0),(0.0,1.4),(-1.0,0.0)] {
                            star.addQuadCurve(to:.init(x:center.x+dx*radius,y:center.y+dy*radius),control:center)
                        }
                        context.fill(star,with:.color(.white.opacity(0.9)))
                    }
                }
            }
        }.clipped().accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct ThemeChoices: View {
    @Environment(\.skyScale) private var scale
    @Binding var choice: String
    let offset: Double
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced
    var body: some View {
        HStack(spacing:14) {
            ForEach(["System","Light","Dark"],id:\.self) { name in
                let selected = choice == name
                let night = name == "Dark"
                let shape = RoundedRectangle(cornerRadius:11,style:.continuous)
                Button {
                    choice = name
                } label: {
                    VStack(spacing:9) {
                        ZStack(alignment:.top) {
                            CloudBackdrop().environment(\.colorScheme,night ? .dark : .light)
                            if name == "System" {
                                CloudBackdrop().environment(\.colorScheme,.dark).mask {
                                    HStack(spacing:0) { Color.clear; Color.black }
                                }
                            }
                            HStack(spacing:5) {
                                Circle().fill(.white.opacity(0.92)).frame(width:4)
                                Capsule().fill(.white.opacity(0.62)).frame(width:24,height:2)
                                Spacer()
                                Image(systemName:"mic.fill").font(.system(size:7)).foregroundStyle(.white)
                            }.padding(.horizontal,6).frame(width:79,height:15)
                                .background(Color(rgb:0x41496e).opacity(0.55),in:Capsule())
                                .overlay(Capsule().strokeBorder(.white.opacity(0.75),lineWidth:0.65))
                                .shadow(color:.black.opacity(0.14),radius:3,y:2).padding(.top,6+offset*0.22)
                        }.frame(height:83 * scale).clipShape(shape)
                            .padding(3).overlay(RoundedRectangle(cornerRadius:14).strokeBorder(
                                selected ? SurfaceColors(scheme).accent : .clear,lineWidth:2))
                        Text(name == "System" ? "System" : night ? "Dark · Lullaby" : "Light · Cloud").font(.system(size:13,weight:selected ? .semibold : .regular,design:.rounded))
                    }.contentShape(Rectangle())
                }.buttonStyle(PearlControl()).accessibilityLabel(name).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }.padding(.vertical,13).animation(reduced ? nil : .easeOut(duration:0.16),value:choice)
    }
}
