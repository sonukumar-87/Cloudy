import SwiftUI
import AssistantCore

/// Stays inside the launcher's own panel, with no native popup positioning
/// near the menu bar. Keyboard navigation has the same order as the buttons.
struct ComposerMenu: View {
    let session: ComposerSession
    let store: SettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var animate: Bool { !reduced && store.enabled("motionFX") }

    var body: some View {
        Group {
        if let target = session.speedTarget {
            SpeedModels(store:store,tier:target,back:{ session.speedTarget = nil },
                        finished:{ session.showOptions(false); session.focusID += 1 })
                .padding(11).transition(.opacity)
        } else {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing:0) {
                    HStack {
                        Text(session.hub?.profiles.selected == nil ? "Response speed" : session.selectedAgent)
                            .lineLimit(1).font(.system(size:12,weight:.semibold,design:.rounded))
                            .foregroundStyle(Color(rgb:0xdee2ff)).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button { session.showOptions(false) } label: {
                            Image(systemName:"xmark").font(.system(size:10,weight:.semibold))
                                .frame(width:23,height:23).background(.white.opacity(0.12),in:Circle())
                        }.accessibilityLabel("Close options").buttonStyle(PearlControl())
                    }.frame(height:ComposerOption.headerHeight).padding(.horizontal,10)
                    ForEach(ComposerOption.allCases) { item in
                        if item == .screen && session.hub?.profiles.selected == nil {
                            Rectangle().fill(.white.opacity(0.17)).frame(height:1).padding(.horizontal,10)
                                .frame(height:ComposerOption.dividerHeight)
                        }
                        if !item.speed || session.hub?.profiles.selected == nil {row(item).id(item)}
                    }
                }.padding(10)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of:session.selectedOption) { _,target in
                if let target, session.optionHeight < ComposerOption.height { proxy.scrollTo(target) }
            }
        }
        }
        }
        .animation(animate ? .easeOut(duration:0.14) : nil,value:session.speedTarget)
        .frame(width:ComposerOption.width,height:session.optionHeight)
        .background {
            RoundedRectangle(cornerRadius:23,style:.continuous)
                .fill(LinearGradient(colors:[Color(rgb:0x484d80),Color(rgb:0x30355f),Color(rgb:0x262e52)],
                                     startPoint:.topLeading,endPoint:.bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius:23,style:.continuous)
                    .strokeBorder(.white.opacity(0.32),lineWidth:0.8))
                .shadow(color:.black.opacity(0.24),radius:7,y:4)
        }
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("composer.options")
    }

    private func row(_ item:ComposerOption) -> some View {
        let available = item.enabled(store)
        let active = item.speed && item.rawValue == store.value("speed")
        let hover = session.selectedOption == item
        return Button {
            session.choose(item,store:store)
        } label: {
            HStack(spacing:10) {
                Image(systemName:item.symbol).font(.system(size:13,weight:.medium))
                    .foregroundStyle(active ? Color(rgb:0xb4f1ff) : Color(rgb:0xd1d7ff))
                    .frame(width:18).scaleEffect(hover && animate ? 1.12 : 1)
                Text(item.rawValue).font(.system(size:13.5,weight:active ? .semibold : .medium,design:.rounded))
                Spacer()
                if !available {
                    Text("Choose model ›").font(.system(size:11,weight:.medium)).foregroundStyle(.white.opacity(0.79))
                } else if active {
                    Image(systemName:"checkmark").font(.system(size:12,weight:.bold)).foregroundStyle(Color(rgb:0xb4f1ff))
                } else if item == .settings { Text("⌘,").font(.caption).foregroundStyle(.white.opacity(0.76)) }
            }
            .padding(.horizontal,10).frame(height:ComposerOption.rowHeight)
            .contentShape(Rectangle())
            .background(.white.opacity(hover ? 0.19 : active ? 0.11 : 0),in:RoundedRectangle(cornerRadius:12))
        }.buttonStyle(PearlControl())
            .onHover { entered in
                if entered { session.selectedOption = item }
                else if session.selectedOption == item { session.selectedOption = nil }
            }
            .animation(animate ? .easeOut(duration:0.13) : nil,value:hover)
            .accessibilityLabel(item.rawValue)
            .accessibilityValue(available ? (active ? "Selected" : "") : "Choose model")
            .accessibilityIdentifier("composer.option." + item.rawValue)
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct HoverLabel: View {
    let text:String
    var body: some View {
        Text(text).font(.system(size:12,weight:.medium,design:.rounded))
            .lineLimit(1).padding(.horizontal,13).frame(height:27)
            .fixedSize()
            .foregroundStyle(.white)
            .background(LinearGradient(colors:[Color(rgb:0x41486f),Color(rgb:0x2e3456)],
                startPoint:.topLeading,endPoint:.bottomTrailing),in:Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.32),lineWidth:0.75))
            .shadow(color:.black.opacity(0.24),radius:4,y:2)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
