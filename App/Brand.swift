import SwiftUI
import AppKit
import ImageIO

/// Shared full-resolution artwork for the app icon, Dock and compact assistant.
@MainActor enum MarkArt {
    static let cloud = image("CloudMark")
    static let moon = image("MoonMark")
    // Decode once for small sizes so eyelashes and fine highlights do not
    // alias when the GPU scales a 1254 px source to a few dozen pixels.
    static let badge = smallCloud(56)
    static let menu = smallCloud(21)
    private static func smallCloud(_ points:Int) -> NSImage? {
        guard let url = Bundle.main.url(forResource:"CloudMark",withExtension:"png"),
              let source = CGImageSourceCreateWithURL(url as CFURL,nil) else { return cloud }
        let size = NSSize(width:points,height:points)
        let image = NSImage(size:size)
        for scale in [1,2,3] {
            let options:[CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                                         kCGImageSourceThumbnailMaxPixelSize:points*scale,
                                         kCGImageSourceShouldCacheImmediately:true]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary) else { continue }
            let rep = NSBitmapImageRep(cgImage:thumb)
            rep.size = size
            image.addRepresentation(rep)
        }
        return image.representations.isEmpty ? cloud : image
    }
    private static func image(_ name:String) -> NSImage? {
        Bundle.main.url(forResource:name,withExtension:"png").flatMap(NSImage.init(contentsOf:))
    }
}

struct AssistantMark: View {
    var tile = false
    var night = false
    var artwork: NSImage? = nil
    var lift: CGFloat = 0
    var tilt: Double = 0

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width,proxy.size.height)
            let d = side * (tile ? 0.787 : 1)
            ZStack {
                if tile {
                    let shape = RoundedRectangle(cornerRadius:side*0.186,style:.continuous)
                    shape.fill(LinearGradient(colors:[
                        Color(red:0.54,green:0.73,blue:1),
                        Color(red:0.43,green:0.45,blue:0.91),
                        Color(red:0.28,green:0.24,blue:0.59)],
                        startPoint:.topLeading,endPoint:.bottomTrailing))
                        .overlay(shape.fill(RadialGradient(colors:[.white.opacity(0.4),.clear],
                                                           center:.topTrailing,startRadius:0,endRadius:side*0.67)))
                        .overlay(shape.strokeBorder(.white.opacity(0.45),lineWidth:side*0.008))
                        .frame(width:side*0.81,height:side*0.81)
                        .shadow(color:Color.black.opacity(0.24),radius:side*0.023,y:side*0.014)
                }
                Group {
                    if let image = artwork ?? (night ? MarkArt.moon : MarkArt.cloud) {
                        Image(nsImage:image).resizable().interpolation(.high).scaledToFit()
                    } else {
                        Image(systemName:night ? "moon.stars.fill" : "cloud.fill")
                            .resizable().scaledToFit().foregroundStyle(.white)
                    }
                }
                .frame(width:d,height:d)
                .rotationEffect(.degrees(tilt))
                .offset(x:night ? 0 : 0.021*d,y:lift*d - 0.012*d)
                .shadow(color:Color(red:0.12,green:0.07,blue:0.34).opacity(0.27),
                        radius:d*0.048,y:d*0.052)
            }.frame(width:side,height:side)
        }
    }
}

/// A single brief Dock gesture per launch or activity change. Restore the
/// normal app tile at rest, without a background animation timer.
@MainActor final class DockMotion {
    private var task:Task<Void,Never>?
    private var frames:[Int:NSImage] = [:]
    func play(enabled:Bool) {
        task?.cancel()
        let dock = NSApp.dockTile
        guard enabled, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let image = MarkArt.cloud else {
            dock.contentView = nil
            dock.display()
            return
        }
        let tile = NSImageView(frame:NSRect(origin:.zero,size:dock.size))
        tile.imageScaling = .scaleProportionallyUpOrDown
        func frame(_ t:Double) -> NSImage? {
            let index = Int((t*24).rounded())
            if let cached = frames[index] { return cached }
            let t = Double(index) / 24
            let render = ImageRenderer(content:AssistantMark(tile:true,artwork:image,
                lift:-0.047*sin(.pi*t),tilt:5*sin(2 * .pi*t)*sin(.pi*t)).frame(width:128,height:128))
            render.scale = 2
            frames[index] = render.nsImage
            return frames[index]
        }
        tile.image = frame(0)
        dock.contentView = tile
        dock.display()
        task = Task { @MainActor in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let phase = (ProcessInfo.processInfo.systemUptime-start)/0.8
                if phase >= 1 { break }
                tile.image = frame(phase)
                dock.display()
                do { try await Task.sleep(for:.milliseconds(33)) } catch { return }
            }
            if dock.contentView === tile { dock.contentView = nil; dock.display() }
        }
    }
}
