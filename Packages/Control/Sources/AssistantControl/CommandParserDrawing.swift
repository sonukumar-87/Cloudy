import Foundation
import CoreGraphics

/// Only facts established within this batch are known here. Existing boards,
/// installed fonts and enabled tools must also be checked by the renderer.
struct CommandDrawing {
    static let tools: Set<String> = ["pen", "pen2", "pen3", "pen4", "pen5", "pen6", "pen7",
                                     "eraser", "selection", "bg", "text1"]
    private var board = "desktop"
    private var canvases: Set<String> = []
    // Until the first clear, canvases may have been opened in an earlier batch.
    private var canvasInventoryKnown = false
    private var closed: Set<String> = []
    private var owners: [String: String] = [:]
    private var tool = ""
    private var position: CGPoint?
    private var stroke: [CGPoint] = []

    mutating func parse(_ command: inout DesktopCommand, _ args: inout CommandArguments) throws {
        switch command.kind {
        case .clearAnnotations:
            self = Self()
            canvasInventoryKnown = true
        case .canvasList:
            break
        case .canvas:
            guard stroke.isEmpty else { throw args.error("Lift the tool before switching boards.") }
            let operation = try args.take("open, select or close")
            let id = try args.identifier(args.take("a canvas name"))
            guard id != "desktop" || operation == "select" else {
                throw args.error("The desktop can only be selected.")
            }
            if canvasInventoryKnown, id != "desktop", operation == "select" || operation == "close",
               !canvases.contains(id) {
                throw args.error("That canvas is not open.")
            }
            switch operation {
            case "open":
                guard canvases.insert(id).inserted else { throw args.error("That canvas is already open.") }
                closed.remove(id)
                board = id
            case "select":
                guard !closed.contains(id) else { throw args.error("That canvas is closed.") }
                if id != "desktop" { canvases.insert(id) }
                board = id
            case "close":
                guard closed.insert(id).inserted else { throw args.error("That canvas is already closed.") }
                canvases.remove(id)
                owners = owners.filter { $0.value != id }
                if board == id { board = "desktop" }
            default:
                throw args.error("Expected canvas open, select or close.")
            }
            guard canvases.count <= 32 else { throw args.error("At most 32 canvases may be open.") }
            command.name = operation
            command.options["id"] = id
            position = nil
        case .ink:
            try ink(&command, &args)
        default:
            try args.shape(&command)
            if let id = command.options["id"] {
                if let owner = owners[id], owner != board {
                    throw args.error("Drawing ID belongs to another board.")
                }
                owners[id] = board
            }
        }
    }

    private mutating func ink(_ command: inout DesktopCommand, _ args: inout CommandArguments) throws {
        command.name = try args.take("an ink tool")
        guard Self.tools.contains(command.name) else { throw args.error("Unknown ink tool.") }
        if command.name != tool {
            guard stroke.isEmpty else { throw args.error("Lift before changing tools.") }
            tool = command.name
            position = nil
        }
        if tool == "text1" {
            command.options["gesture"] = "text"
            command.text = try args.textBody()
            if args.isColor(args.peek) { command.options["color"] = try args.color() }
            if !args.peek.contains(",") { command.options["size"] = try args.dimension("size") }
            command.points = [try args.takePoint()]
            return
        }
        let gesture = args.peek.contains(",") || args.peek.first == "@" ? "stroke" : try args.take("an ink gesture")
        command.options["gesture"] = gesture
        switch gesture {
        case "on", "off":
            guard tool == "bg", stroke.isEmpty else { throw args.error("Expected an idle background tool.") }
            if gesture == "on" && !args.peek.isEmpty { command.options["color"] = try args.color() }
        case "copy", "cut", "paste":
            guard tool == "selection", stroke.isEmpty else { throw args.error("Lift the selection tool first.") }
            if gesture == "paste" && !args.peek.isEmpty { command.points = [try args.takePoint()] }
        case "down":
            guard stroke.isEmpty, let position else { throw args.error("Move to a starting point before lowering.") }
            if tool == "bg" && !args.peek.isEmpty {
                command.options["color"] = try args.color()
                _ = args.consume("width")
                command.options["width"] = try args.dimension("width")
            }
            stroke = [position]
        case "up":
            guard !stroke.isEmpty else { throw args.error("Cannot lift an idle tool.") }
            if tool != "bg" && !args.peek.isEmpty {
                let end = try args.takePoint(from: position)
                command.points = [end]
                position = end
                stroke.append(end)
            }
            if tool == "selection" { try args.checkLasso(stroke) }
            stroke.removeAll()
        case "move", "stroke":
            if args.peek.first == "@" {
                guard tool != "selection" else { throw args.error("Selection takes no speed.") }
                let speed = try args.take("speed").dropFirst()
                command.numbers = [Double(try args.integer(speed, "ink speed", 1...10_000))]
            }
            if gesture == "move" {
                let next = try args.takePoint(from: position)
                command.points = [next]
                position = next
                if !stroke.isEmpty { stroke.append(next) }
            } else {
                guard tool != "bg", stroke.isEmpty else { throw args.error("Expected an idle pen, eraser or selection.") }
                command.points = try args.path(ink: true)
                if tool == "selection" { try args.checkLasso(command.points) }
                position = command.points.last
            }
        default:
            throw args.error("Unknown gesture for this tool.")
        }
    }
}

private extension CommandArguments {
    static let colors: Set<String> = ["black", "white", "red", "green", "blue", "yellow", "orange", "purple"]
    static let styles: Set<String> = ["largetitle", "title1", "title2", "title3", "headline", "body",
                                      "callout", "subheadline", "footnote", "caption1", "caption2"]

    func isColor(_ token: Substring) -> Bool {
        if token.first != "#" { return Self.colors.contains(String(token)) }
        return (token.utf8.count == 7 || token.utf8.count == 9) && token.dropFirst().allSatisfy(\.isHexDigit)
    }

    mutating func color() throws -> String {
        guard isColor(peek) else { throw error("Expected a named colour, #RRGGBB or #RRGGBBAA.") }
        return try take("a colour")
    }

    mutating func dimension(_ field: String) throws -> String {
        let token = try take(field)
        let limit = field == "size" ? min(32_768, max(size.width, size.height)) : 32_768
        let n = try number(token, field, 0...limit)
        guard n > 0 else { throw error("Expected a positive \(field).") }
        return token
    }

    mutating func textBody() throws -> String {
        guard let separator = rest.firstIndex(of: ":") else { throw error("Missing colon before drawing text.") }
        var body = rest[rest.index(after: separator)...]
        if body.first == " " { body = body.dropFirst() }
        guard body.contains(where: { !$0.isWhitespace }), body.count <= 2048 else {
            throw error("Drawing text must contain 1–2048 characters.")
        }
        rest = rest[..<separator]
        return String(body)
    }

    mutating func path(ink: Bool) throws -> [CGPoint] {
        var points: [CGPoint] = []
        while peek.contains(",") {
            guard points.count < 1024 else { throw error("A path may contain at most 1024 points.") }
            points.append(try takePoint(from: ink ? points.last : nil))
        }
        guard let start = points.first else { throw error("Expected a starting point.") }
        if !ink && !points.contains(where: { $0 != start }) {
            throw error("Expected at least two distinct points.")
        }
        return points
    }

    func checkLasso(_ points: [CGPoint]) throws {
        guard points.count >= 4, let start = points.first, let end = points.last,
              hypot(end.x - start.x, end.y - start.y) <= 3 else {
            throw error("Close a selection within 3 pixels of its start.")
        }
        guard let second = points.first(where: { $0 != start }), points.contains(where: {
            ($0.x - start.x) * (second.y - start.y) != ($0.y - start.y) * (second.x - start.x)
        }) else { throw error("A selection must enclose an area.") }
    }

    mutating func shape(_ command: inout DesktopCommand) throws {
        let kind = command.kind
        var allowed: Set<String> = ["id", "stroke", "width"]
        switch kind {
        case .label:
            command.text = try textBody()
            command.points = [try takePoint()]
            allowed = ["id", "style", "size", "font", "emphasized"]
        case .polyline:
            if consume("radial") {
                let center = try takePoint()
                let count = try integer(take("vertex count"),"vertex count",3...64)
                let outer = try number(take("outer radius"),"outer radius",1...4096)
                let inner = try number(take("inner radius"),"inner radius",1...outer)
                let total = inner == outer ? count : count*2
                for i in 0..<total {
                    let angle = Double(i)*2*Double.pi/Double(total)-Double.pi/2
                    let r = i.isMultiple(of:2) ? outer : inner
                    let point = CGPoint(x:center.x+cos(angle)*r,y:center.y+sin(angle)*r)
                    guard CGRect(origin:.zero,size:size).contains(point) else {throw error("Polygon extends outside the image.")}
                    command.points.append(point)
                }
                command.points.append(command.points[0])
            } else { command.points = try path(ink: false) }
        case .circle, .arc:
            let fields = try components(take("centre and radius"), count: kind == .arc ? 5 : 3)
            let centre = try point(fields[0], fields[1])
            let r = try number(fields[2], "radius", 0...min(size.width, size.height))
            guard r > 0, centre.x >= r, centre.y >= r,
                  centre.x + r <= size.width, centre.y + r <= size.height else {
                throw error("Expected a positive radius fitting inside the picture.")
            }
            command.points = [centre]
            command.numbers = [r]
            if kind == .arc {
                command.numbers += try fields.dropFirst(3).map { try number($0, "arc angle", -360...360) }
                guard command.numbers[1] != command.numbers[2] else { throw error("Arc angles must differ.") }
            } else {
                allowed.insert("fill")
            }
        case .rect, .box, .fill, .line, .platter:
            let fields = try components(take("two endpoints"), count: 4)
            let start = try point(fields[0], fields[1])
            let end = try point(fields[2], fields[3])
            if kind == .line {
                guard start != end else { throw error("Line endpoints must differ.") }
            } else {
                guard end.x > start.x, end.y > start.y else { throw error("Expected a positive width and height.") }
                if kind == .platter { allowed = ["id", "radius", "tint"] }
                else { allowed.insert("fill") }
            }
            command.points = [start, end]
        default:
            throw error("Expected a shape.")
        }
        if kind != .platter && isColor(peek) { command.options["color"] = try color() }
        while !peek.isEmpty {
            let key = try take("a style option").lowercased()
            guard allowed.remove(key) != nil else { throw error("Unsupported or repeated drawing option.") }
            let value: String
            switch key {
            case "id":
                value = try identifier(take("a drawing ID"))
                try end()
            case "fill", "stroke", "tint":
                value = try color()
            case "width", "size":
                allowed.remove("style")
                value = try dimension(key)
            case "radius":
                let token = try take("corner radius")
                let radius = try number(token, "corner radius", 0...Double(Int32.max))
                let a = command.points[0], b = command.points[1]
                let limit = min(b.x - a.x, b.y - a.y) / 2
                value = radius > limit ? String(Double(limit)) : token
            case "emphasized":
                value = "true"
            case "style":
                allowed.remove("size")
                value = try take("a text style")
                guard Self.styles.contains(value) else { throw error("Unknown text style.") }
            case "font":
                let text = rest.drop(while: { $0 == " " })
                guard text.first == "\"", let quote = text.dropFirst().firstIndex(of: "\"") else {
                    throw error("Expected a font family in double quotes.")
                }
                value = String(text.dropFirst()[..<quote])
                rest = text[text.index(after: quote)...]
                guard value.utf8.count <= 128, value.contains(where: { !$0.isWhitespace }),
                      rest.isEmpty || rest.first == " " else { throw error("Invalid font family.") }
            default:
                throw error("Unknown drawing option.")
            }
            command.options[key] = value
        }
    }
}
