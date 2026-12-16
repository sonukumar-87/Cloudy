import AppKit
import AssistantControl
import CoreText

enum AgentInkError: LocalizedError {
    case geometry, style, tool, phase, selection, capacity, canvas, identifier, unsupported

    var errorDescription: String? {
        switch self {
        case .geometry: "Check the drawing coordinates and sizes against the current picture."
        case .style: "Check the colour, text style and installed font."
        case .tool: "This drawing tool is unavailable."
        case .phase: "Move to a starting point, then lower and lift the same tool."
        case .selection: "Close a smaller outline around visible ink on this display."
        case .capacity: "Drawing limit reached. Clear some drawings or close a canvas."
        case .canvas: "Choose an open canvas or select desktop."
        case .identifier: "Choose a unique drawing ID on this board."
        case .unsupported: "Expected a drawing command."
        }
    }
}

extension DesktopCommand {
    fileprivate func dimension(_ key: String, default value: CGFloat, allowZero: Bool = false) throws -> CGFloat {
        guard let string = options[key] else { return value }
        guard let number = Double(string), number.isFinite, number <= 32_768,
              allowZero ? number >= 0 : number > 0 else { throw AgentInkError.geometry }
        return number
    }

    func inkColor(_ key: String = "color") throws -> NSColor? {
        guard let value = options[key]?.lowercased() else { return nil }
        let named = ["black":"16181e", "white":"ffffff", "red":"f03349", "green":"19b96d",
                     "blue":"247bee", "yellow":"ffda28", "orange":"ff8329", "purple":"9555ef",
                     "pink":"ff4382", "cyan":"00cceb", "gray":"80838c", "grey":"80838c"]
        let hex = value.hasPrefix("#") ? String(value.dropFirst()) : named[value] ?? ""
        guard [6,8].contains(hex.count), hex.allSatisfy(\.isHexDigit),
              let n = UInt32(hex, radix: 16) else { throw AgentInkError.style }
        let rgb = hex.count == 8 ? n >> 8 : n
        return NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8) & 255)/255,
                       blue: CGFloat(rgb & 255)/255, alpha: hex.count == 8 ? CGFloat(n & 255)/255 : 1)
    }

    func brushWidth(default value: CGFloat) throws -> CGFloat {
        try dimension("width", default: dimension("size", default: value))
    }
}

/// All stored geometry, including text metrics, stays in top-left picture pixels.
@MainActor struct AgentInkMark {
    enum Content {
        case path(CGPath, fill: NSColor?, stroke: NSColor?, width: CGFloat)
        case platter(radius: CGFloat, tint: NSColor?)
        case text(NSAttributedString, background: NSColor?, padding: CGFloat)
        case erase(CGPath, width: CGFloat)
        case cut(CGPath)
        case bitmap(CGImage)
    }
    let revision = UUID()
    let content: Content
    let bounds: CGRect
    var id: String?
    var owner: AgentInkWindow?
    var offset: CGPoint = .zero
    var hidden = false
    var frame: CGRect { bounds.offsetBy(dx: offset.x, dy: offset.y) }

    static func shape(_ command: DesktopCommand, in size: CGSize) throws -> Self {
        let p = command.points, n = command.numbers
        guard let first = p.first else { throw AgentInkError.geometry }
        let width = try command.dimension("width", default: 2)
        let color = try command.inkColor() ?? NSColor(srgbRed: 36/255, green: 123/255, blue: 238/255, alpha: 1)
        let fill = try command.inkColor("fill") ?? (command.kind == .fill ? color : nil)
        let stroke = try command.inkColor("stroke") ?? (command.kind == .fill ? nil : color)
        let path = CGMutablePath()
        switch command.kind {
        case .rect, .box, .fill, .platter:
            guard p.count == 2, p[1].x > first.x, p[1].y > first.y else { throw AgentInkError.geometry }
            let rect = CGRect(x: first.x, y: first.y, width: p[1].x - first.x, height: p[1].y - first.y)
            if command.kind == .platter {
                let radius = try command.dimension("radius", default: 16, allowZero: true)
                let tint = try command.inkColor("tint") ?? command.inkColor()
                return Self(content: .platter(radius: min(radius, rect.width/2, rect.height/2), tint: tint),
                            bounds: rect, id: command.options["id"])
            }
            path.addRect(rect)
        case .line, .polyline:
            guard (command.kind == .polyline || p.count == 2), p.contains(where: { $0 != first })
            else { throw AgentInkError.geometry }
            path.addLines(between: p)
            if p.last == first { path.closeSubpath() }
        case .circle, .arc:
            guard p.count == 1, n.count == (command.kind == .arc ? 3 : 1), n[0] > 0,
                  first.x >= n[0], first.y >= n[0], first.x + n[0] <= size.width, first.y + n[0] <= size.height
            else { throw AgentInkError.geometry }
            let r = n[0]
            if command.kind == .circle {
                path.addEllipse(in: CGRect(x: first.x-r, y: first.y-r, width: 2*r, height: 2*r))
            } else {
                let degrees = (n[2] - n[1]).truncatingRemainder(dividingBy: 360)
                guard degrees.isFinite, n[1] != n[2] else { throw AgentInkError.geometry }
                // The view's downward y axis makes a positive sweep clockwise.
                path.addRelativeArc(center: first, radius: r,
                                    startAngle: n[1].truncatingRemainder(dividingBy: 360) * .pi/180,
                                    delta: (degrees > 0 ? degrees : degrees+360) * .pi/180)
            }
        default: throw AgentInkError.unsupported
        }
        let edge = stroke == nil ? 0 : width/2
        return Self(content: .path(path, fill: fill, stroke: stroke, width: width),
                    bounds: path.boundingBoxOfPath.insetBy(dx: -edge, dy: -edge), id: command.options["id"])
    }

    static func label(_ command: DesktopCommand, in size: CGSize, background: NSColor?) throws -> Self {
        let styles: [String: CGFloat] = ["largetitle":34, "title1":28, "title2":22, "title3":20,
                                        "headline":17, "body":17, "callout":16, "subheadline":15,
                                        "footnote":13, "caption1":12, "caption2":11]
        let style = command.options["style"]?.lowercased() ?? "body"
        guard let standard = styles[style], command.options["style"] == nil || command.options["size"] == nil,
              !command.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              command.text.count <= 2048, command.text.utf8.count <= 32_768 else { throw AgentInkError.style }
        guard command.points.count == 1 else { throw AgentInkError.geometry }
        let anchor = command.points[0]
        let pixels = try command.dimension("size", default: standard)
        guard pixels <= max(size.width, size.height) else { throw AgentInkError.geometry }
        let bold = style == "headline" || !["0","false","no"].contains(command.options["emphasized"] ?? "0")
        let weight: NSFont.Weight = bold ? .semibold : .regular
        var font = NSFont.systemFont(ofSize: pixels, weight: weight)
        if let family = command.options["font"] {
            guard let installed = NSFontManager.shared.font(withFamily: family, traits: bold ? .boldFontMask : [],
                                                            weight: bold ? 8 : 5, size: pixels)
                    ?? NSFont(name: family, size: pixels) else { throw AgentInkError.style }
            font = installed
        }
        let color = try command.inkColor() ?? .labelColor
        let text = attributed(command.text, font: font, color: color, weight: weight)
        let padding: CGFloat = background == nil ? 0 : 12
        let available = size.width - 2*padding
        guard available > 0 else { throw AgentInkError.geometry }
        let line = CTLineCreateWithAttributedString(text)
        let natural = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let measured = text.boundingRect(with: CGSize(width: available, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading])
        let unwrapped = !text.string.contains("\n") && natural <= available
        let width = ceil(min(available, max(measured.width, unwrapped ? natural : 0))) + 2*padding
        let height = ceil(measured.height) + 2*padding
        guard height <= size.height, width <= size.width else { throw AgentInkError.geometry }
        let rect = CGRect(x: min(anchor.x, size.width-width), y: min(anchor.y, size.height-height),
                          width: width, height: height)
        return Self(content: .text(text, background: background, padding: padding), bounds: rect, id: command.options["id"])
    }

    private static func attributed(_ source: String, font: NSFont, color: NSColor,
                                   weight: NSFont.Weight) -> NSAttributedString {
        let result = NSMutableAttributedString()
        func append(_ value: Substring) {
            result.append(NSAttributedString(string: String(value), attributes: [.font:font, .foregroundColor:color]))
        }
        var rest = source[...]
        while let start = rest.range(of: "[[sf:"), let end = rest[start.upperBound...].range(of: "]]") {
            append(rest[..<start.lowerBound])
            let name = rest[start.upperBound..<end.lowerBound]
            let config = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: weight)
                .applying(.init(paletteColors: [color]))
            if (1...96).contains(name.count), name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }),
               let image = NSImage(systemSymbolName: String(name), accessibilityDescription: nil)?
                    .withSymbolConfiguration(config) {
                let item = NSTextAttachment()
                item.image = image
                let height = font.capHeight * 1.24
                item.bounds = CGRect(x: 0, y: (font.capHeight-height)/2,
                                     width: height*image.size.width/max(1,image.size.height), height: height)
                result.append(NSAttributedString(attachment: item))
            } else {
                append(rest[start.lowerBound..<end.upperBound])
            }
            rest = rest[end.upperBound...]
        }
        append(rest)
        return result
    }
}
