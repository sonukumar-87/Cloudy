import AppKit

/// Draw into a flipped context. The panel, private selection buffer and tests
/// all use this same path. The underlying desktop is never sampled.
@MainActor enum AgentInkRenderer {
    static func draw(_ board: AgentInkBoard, in context: CGContext, dirty: CGRect? = nil,
                     opaque: Bool = false, nativeGlass: Bool = false, overlays: Bool = true) {
        let area = CGRect(origin: .zero, size: board.size)
        let clip = dirty?.intersection(area) ?? area
        guard !clip.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: clip)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for mark in board.marks where !mark.hidden && mark.frame.insetBy(dx: -10, dy: -10).intersects(clip) {
            paint(mark, context, opaque: opaque, nativeGlass: nativeGlass)
        }
        guard overlays else { return }
        if let stroke = board.pending {
            if stroke.tool == "selection" { outline(stroke.path, context, closed: false) }
            else { paint(stroke.mark, context, opaque: opaque, nativeGlass: false) }
        }
        if let path = board.selection { outline(path, context, closed: true) }
        if let tip = board.tip {
            let dot = CGRect(x: tip.x-4, y: tip.y-4, width: 8, height: 8)
            context.setShadow(offset: .zero, blur: 5, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            context.setFillColor(NSColor.white.cgColor)
            context.fillEllipse(in: dot)
            context.setFillColor(NSColor.systemBlue.cgColor)
            context.fillEllipse(in: dot.insetBy(dx: 1.5, dy: 1.5))
        }
    }

    private static func paint(_ mark: AgentInkMark, _ c: CGContext, opaque: Bool, nativeGlass: Bool) {
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: mark.offset.x, y: mark.offset.y)
        let rect = mark.bounds
        switch mark.content {
        case let .path(path, fill, stroke, width):
            if let fill {
                c.setFillColor(fill.cgColor)
                c.addPath(path)
                c.fillPath()
            }
            if let stroke {
                c.setStrokeColor(stroke.cgColor)
                c.setLineWidth(width)
                c.addPath(path)
                c.strokePath()
            }
        case let .platter(radius, tint):
            guard !nativeGlass || opaque else { return }
            plate(rect, radius: radius, color: tint ?? .windowBackgroundColor, opaque: opaque, context: c)
        case let .text(text, background, padding):
            if let background {
                plate(rect, radius: min(16, rect.height/2), color: background, opaque: opaque, context: c)
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
            text.draw(with: rect.insetBy(dx: padding, dy: padding),
                      options: [.usesLineFragmentOrigin, .usesFontLeading])
            NSGraphicsContext.restoreGraphicsState()
        case let .erase(path, width):
            c.setBlendMode(.clear)
            c.setLineWidth(width)
            c.addPath(path)
            c.strokePath()
        case let .cut(path):
            c.setBlendMode(.clear)
            c.addPath(path)
            c.fillPath(using: .evenOdd)
        case let .bitmap(image):
            c.translateBy(x: rect.minX, y: rect.maxY)
            c.scaleBy(x: 1, y: -1)
            c.draw(image, in: CGRect(origin: .zero, size: rect.size))
        }
    }

    private static func plate(_ rect: CGRect, radius: CGFloat, color: NSColor, opaque: Bool, context c: CGContext) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -2), blur: 6, color: NSColor.black.withAlphaComponent(0.17).cgColor)
        c.setFillColor(color.withAlphaComponent(opaque ? 1 : 0.93*color.alphaComponent).cgColor)
        c.addPath(path)
        c.fillPath()
        c.restoreGState()
        c.addPath(path)
        c.clip()
        if !opaque, let gloss = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                           colors: [NSColor.white.withAlphaComponent(0.17).cgColor,
                                                    NSColor.white.withAlphaComponent(0).cgColor] as CFArray,
                                           locations: [0, 1]) {
            c.drawLinearGradient(gloss, start: rect.origin, end: CGPoint(x: rect.minX,y: rect.maxY), options: [])
        }
        c.setStrokeColor(NSColor.white.withAlphaComponent(0.58).cgColor)
        c.setLineWidth(2)
        c.addPath(path)
        c.strokePath()
    }

    private static func outline(_ path: CGPath, _ c: CGContext, closed: Bool) {
        c.saveGState()
        defer { c.restoreGState() }
        let blue = NSColor.systemBlue
        if closed {
            c.setFillColor(blue.withAlphaComponent(0.08).cgColor)
            c.addPath(path)
            c.fillPath(using: .evenOdd)
        }
        c.addPath(path)
        c.setStrokeColor(NSColor.white.cgColor)
        c.setLineWidth(3)
        c.strokePath()
        c.setLineDash(phase: 0, lengths: [5,4])
        c.addPath(path)
        c.setLineWidth(1.5)
        c.setStrokeColor(blue.cgColor)
        c.strokePath()
    }

    static func copy(_ board: AgentInkBoard, mask: CGPath, bounds: CGRect) throws -> CGImage {
        let width = Int(bounds.width), height = Int(bounds.height)
        guard let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 4*width,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = c.data?.assumingMemoryBound(to: UInt8.self) else { throw AgentInkError.selection }
        c.translateBy(x: -bounds.minX, y: bounds.maxY)
        c.scaleBy(x: 1, y: -1)
        c.addPath(mask)
        c.clip(using: .evenOdd)
        draw(board, in: c, dirty: bounds, overlays: false)
        guard stride(from: 3, to: 4*width*height, by: 4).contains(where: { pixels[$0] != 0 }),
              let image = c.makeImage() else { throw AgentInkError.selection }
        return image
    }
}
