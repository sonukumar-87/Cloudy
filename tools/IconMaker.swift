import SwiftUI
import AppKit

@main struct IconMaker {
    @MainActor static func main() throws {
        let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let cloud = NSImage(contentsOfFile:"App/Resources/CloudMark.png") else { throw CocoaError(.fileReadNoSuchFile) }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let renderer = ImageRenderer(content: AssistantMark(tile: true, artwork:cloud).frame(width: 512, height: 512))
                renderer.scale = CGFloat(size * scale) / 512
                guard let cg = renderer.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
                    else { throw CocoaError(.fileWriteUnknown) }
                let suffix = scale == 2 ? "@2x" : ""
                try png.write(to: target.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
            }
        }
    }
}
