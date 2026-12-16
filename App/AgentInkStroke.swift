import AppKit
import AssistantControl

struct AgentInkClip {
    let image: CGImage
    let bounds: CGRect
}

@MainActor struct AgentInkStroke {
    static let colors = ["pen":"#247BEE", "pen2":"#F33C52", "pen3":"#16B674", "pen4":"#9954EF",
                         "pen5":"#FF8625", "pen6":"#1B2030", "pen7":"#FFFFFF"]
    var owner: AgentInkWindow?
    let tool: String
    let color: NSColor
    let width: CGFloat
    let id: String?
    let smoothing: CGFloat
    var points: [CGPoint]

    init(_ command: DesktopCommand, points: [CGPoint], smoothing: CGFloat) throws {
        tool = command.name
        var style = command
        if style.options["color"] == nil { style.options["color"] = Self.colors[command.name] }
        let base = try style.inkColor() ?? .systemYellow
        color = tool == "bg" ? base.withAlphaComponent(base.alphaComponent * 0.28) : base
        width = try command.brushWidth(default: tool == "bg" ? 18 : tool == "eraser" ? 20 : 2)
        id = command.options["id"]
        self.smoothing = tool == "selection" ? 0 : min(1, max(0,smoothing))
        self.points = points
    }

    var path: CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        let weight = smoothing/4
        for i in points.indices.dropFirst() {
            var p = points[i]
            if i+1 < points.count {
                p.x += weight * (points[i-1].x - 2*p.x + points[i+1].x)
                p.y += weight * (points[i-1].y - 2*p.y + points[i+1].y)
            }
            path.addLine(to: p)
        }
        if points.count == 1 { path.addLine(to: first) }
        return path
    }

    var mark: AgentInkMark {
        let line = path
        let payload: AgentInkMark.Content = tool == "eraser" ? .erase(line, width: width)
            : .path(line, fill: nil, stroke: color, width: width)
        return AgentInkMark(content: payload, bounds: line.boundingBoxOfPath.insetBy(dx: -width/2, dy: -width/2), id: id)
    }
}

extension AgentInkBoard {
    mutating func ink(_ command: DesktopCommand, clipboard: inout AgentInkClip?, smoothing: CGFloat,
                      byteLimit: Int, pointScale: CGSize) throws -> String {
        let tool = command.name, gesture = command.options["gesture"] ?? "stroke", points = command.points
        guard pending == nil || pending?.tool == tool,
              command.numbers.count <= 1, command.numbers.allSatisfy({ (1...10_000).contains($0) }),
              tool == "text1" || command.text.isEmpty else { throw AgentInkError.phase }

        if tool == "text1" {
            guard ["stroke","single","text"].contains(gesture), command.numbers.isEmpty else { throw AgentInkError.phase }
            let mark = try AgentInkMark.label(command, in: size, background: textBackground)
            try put(mark)
            return AgentInkScene.feedback(mark)
        }
        if tool == "bg", gesture == "on" || gesture == "off" {
            guard pending == nil, points.isEmpty, command.numbers.isEmpty,
                  command.options["width"] == nil, command.options["size"] == nil,
                  gesture == "on" || command.options["color"] == nil else { throw AgentInkError.phase }
            textBackground = gesture == "on" ? try command.inkColor() ?? .windowBackgroundColor : nil
            return "Text background \(gesture)."
        }
        if tool == "selection" {
            guard command.numbers.isEmpty, command.options["color"] == nil, command.options["width"] == nil,
                  command.options["size"] == nil else { throw AgentInkError.selection }
            if ["copy","cut","paste"].contains(gesture) {
                guard pending == nil else { throw AgentInkError.phase }
                return try edit(gesture, at: points, clipboard: &clipboard, byteLimit: byteLimit)
            }
        }

        switch gesture {
        case "move":
            guard let end = points.last else { throw AgentInkError.phase }
            if pending != nil { pending?.points += points }
            positions[tool] = end
        case "down","lower","hold":
            guard pending == nil, let start = points.first ?? positions[tool],
                  tool != "bg" || points.isEmpty else { throw AgentInkError.phase }
            pending = try AgentInkStroke(command, points: points.isEmpty ? [start] : points, smoothing: smoothing)
            positions[tool] = points.last ?? start
            selection = nil
        case "up","lift":
            guard pending != nil, points.count <= 1, tool != "bg" || points.isEmpty else { throw AgentInkError.phase }
            pending?.points += points
            positions[tool] = pending?.points.last
        case "stroke","single":
            guard pending == nil, let end = points.last else { throw AgentInkError.phase }
            pending = try AgentInkStroke(command, points: points, smoothing: smoothing)
            positions[tool] = end
            selection = nil
        default: throw AgentInkError.phase
        }
        guard let stroke = pending else { return "Tool positioned." }
        guard stroke.points.count <= 16_384 else { throw AgentInkError.capacity }
        guard ["up","lift","stroke","single"].contains(gesture) else { return "Stroke in progress." }

        if tool == "selection" {
            guard stroke.points.count >= 4, let a = stroke.points.first, let b = stroke.points.last,
                  hypot((a.x-b.x)*pointScale.width, (a.y-b.y)*pointScale.height) <= 3,
                  let outline = stroke.path.mutableCopy(), !outline.boundingBoxOfPath.isEmpty
            else { throw AgentInkError.selection }
            outline.closeSubpath()
            selection = outline
        } else {
            try put(stroke.mark)
        }
        pending = nil
        return tool == "selection" ? "Outline closed." : "Stroke complete."
    }

    private mutating func edit(_ operation: String, at points: [CGPoint], clipboard: inout AgentInkClip?,
                               byteLimit: Int) throws -> String {
        if operation == "paste" {
            guard let clip = clipboard, points.count <= 1 else { throw AgentInkError.selection }
            let origin = points.first ?? CGPoint(x: clip.bounds.minX+12, y: clip.bounds.minY+12)
            let rect = CGRect(x: min(max(0,origin.x), size.width-clip.bounds.width),
                              y: min(max(0,origin.y), size.height-clip.bounds.height), width: clip.bounds.width,
                              height: clip.bounds.height)
            try put(AgentInkMark(content: .bitmap(clip.image), bounds: rect))
            selection = CGPath(rect: rect, transform: nil)
            return "Pasted on this display."
        }
        guard let selection, points.isEmpty else { throw AgentInkError.selection }
        let bounds = selection.boundingBoxOfPath.integral.intersection(CGRect(origin: .zero, size: size))
        guard !bounds.isEmpty, bounds.width*bounds.height*4 <= CGFloat(byteLimit) else { throw AgentInkError.selection }
        // Complete allocation, masking and readback before publishing a destructive edit.
        let image = try AgentInkRenderer.copy(self, mask: selection, bounds: bounds)
        if operation == "cut" {
            try put(AgentInkMark(content: .cut(selection), bounds: bounds))
            self.selection = nil
        }
        clipboard = AgentInkClip(image: image, bounds: bounds)
        return operation == "cut" ? "Cut on this display." : "Copied on this display."
    }
}
