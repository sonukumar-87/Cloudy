import AppKit
import AssistantControl

/// A window snapshot needs geometry and ownership only. No titles or screen pixels.
struct AgentInkWindow: Equatable {
    let id: UInt32
    let pid: Int32
    let frame: CGRect
    let visible: Bool
}

@MainActor struct AgentInkBoard {
    let size: CGSize
    var marks: [AgentInkMark] = []
    var positions: [String: CGPoint] = [:]
    var pending: AgentInkStroke?
    var selection: CGPath?
    var tip: CGPoint?
    var textBackground: NSColor?
    var isVisible: Bool {
        pending != nil || selection != nil || marks.contains { !$0.hidden }
    }

    mutating func put(_ mark: AgentInkMark) throws {
        if let id = mark.id, let index = marks.firstIndex(where: { $0.id == id }) {
            marks.remove(at: index)
        }
        guard marks.count < 4096 else { throw AgentInkError.capacity }
        marks.append(mark)
    }

    mutating func interrupt() {
        pending = nil
        positions.removeAll()
    }

    mutating func follow(_ windows: [UInt32: AgentInkWindow], in space: PictureSpace) -> Bool {
        var changed = false
        if let owner = pending?.owner, owner != windows[owner.id] { changed = true }
        for index in marks.indices.reversed() {
            guard let owner = marks[index].owner else { continue }
            guard let current = windows[owner.id], current.pid == owner.pid else {
                marks.remove(at: index)
                changed = true
                continue
            }
            let offset = CGPoint(x: (current.frame.minX-owner.frame.minX)*size.width/space.bounds.width,
                                 y: (current.frame.minY-owner.frame.minY)*size.height/space.bounds.height)
            if marks[index].offset != offset || marks[index].hidden == current.visible {
                marks[index].offset = offset
                marks[index].hidden = !current.visible
                changed = true
            }
        }
        if changed {
            selection = nil
            interrupt()
        }
        return changed
    }
}

/// A transient projection of committed shapes in the current picture coordinates.
/// No mark IDs, layer names, strings from the drawing, paths or pixels cross this boundary.
struct AgentInkGeometry: Equatable, Sendable {
    static let maxBytes = 384
    static let maxBoxes = 8
    let bounds: CGRect
    let count: Int
    let boxes: [CGRect]
    let canvas: Bool

    var prompt: String {
        func box(_ r: CGRect) -> String {
            "[\(Int(r.minX)),\(Int(r.minY)),\(Int(r.maxX)),\(Int(r.maxY))]"
        }
        let kind = canvas ? "canvas" : "desktop"
        let line = "Visible Cloudy ink (\(kind), x1,y1,x2,y2) count \(count), bounds \(box(bounds)), newest first "
            + boxes.map(box).joined(separator: " ")
        return line.utf8.count <= Self.maxBytes ? line : ""
    }
}

/// Value snapshots let a cancelled animation discard its entire proposed edit.
@MainActor struct AgentInkScene {
    @MainActor struct Display {
        let space: PictureSpace
        var active = "desktop"
        var boards: [String: AgentInkBoard]
        var clipboard: AgentInkClip?
        var current: AgentInkBoard { boards[active]! }
        init(_ space: PictureSpace) {
            self.space = space
            boards = ["desktop": AgentInkBoard(size: space.size)]
        }
    }
    private(set) var displays: [UInt32: Display] = [:]
    var smoothing: CGFloat = 1
    static let defaultTools = Set(AgentInkStroke.colors.keys).union(["selection","eraser","bg","text1"])
    var enabledTools = defaultTools
    var isTracking: Bool {
        displays.values.contains {
            guard let board = $0.boards["desktop"] else { return false }
            return board.pending?.owner != nil || board.marks.contains { $0.owner != nil }
        }
    }
    var selectionByteLimit = 64 * 1024 * 1024
    var canvasCount: Int { displays.values.reduce(0) { $0 + $1.boards.count - 1 } }

    mutating func clear() { displays.removeAll() }

    func geometry(in space: PictureSpace, ownersCurrent: Bool = true) -> AgentInkGeometry? {
        guard let display = displays[space.displayID], display.space == space else { return nil }
        let board = display.current
        guard board.size == space.size, board.pending == nil,
              ownersCurrent || !board.marks.contains(where: { $0.owner != nil }) else { return nil }
        let area = CGRect(origin: .zero, size: space.size)
        var bounds = CGRect.null
        var count = 0
        var boxes: [CGRect] = []
        var masks: [CGRect] = []
        func mask(_ rect: CGRect) {
            // Bound both storage and work per mark. Merging can hide extra
            // shapes, but an older erased shape can never reappear on overflow.
            if masks.count < AgentInkGeometry.maxBoxes { masks.append(rect) }
            else { masks[masks.count - 1] = masks[masks.count - 1].union(rect) }
        }
        // The renderer paints in insertion order. Walk backwards so a later
        // eraser or cut cannot revive an earlier mark in the prompt. Prefer
        // omitting a partially masked path to reporting stale coordinates.
        for mark in board.marks.reversed() where !mark.hidden {
            guard mark.offset.x.isFinite, mark.offset.y.isFinite else { return nil }
            let frame = mark.frame.intersection(area)
            guard !frame.isNull, !frame.isEmpty else { continue }
            let covers: Bool
            switch mark.content {
            case .erase, .cut, .bitmap, .text:
                mask(frame)
                continue
            case let .path(_, fill, stroke, width):
                guard (fill?.alphaComponent ?? 0) > 0 ||
                        (width > 0 && (stroke?.alphaComponent ?? 0) > 0) else { continue }
                covers = fill?.alphaComponent == 1
            case .platter:
                covers = true
            }
            let obscured = masks.contains(where: { $0.intersects(frame) })
            if covers { mask(frame) }
            guard !obscured else { continue }
            let box = frame.integral
            count += 1
            bounds = bounds.union(box)
            if boxes.count < AgentInkGeometry.maxBoxes { boxes.append(box) }
        }
        guard count > 0 else { return nil }
        return AgentInkGeometry(bounds: bounds, count: count, boxes: boxes, canvas: display.active != "desktop")
    }

    mutating func interrupt(_ id: UInt32) {
        guard let key = displays[id]?.active else { return }
        displays[id]?.boards[key]?.interrupt()
    }

    mutating func follow(_ windows: [AgentInkWindow], only target: UInt32? = nil) -> Set<UInt32> {
        let byID = Dictionary(windows.map { ($0.id,$0) }, uniquingKeysWith: { first, _ in first })
        var changed = Set<UInt32>()
        for (id, display) in displays where target == nil || id == target {
            if displays[id]?.boards["desktop"]?.follow(byID, in: display.space) == true { changed.insert(id) }
        }
        return changed
    }

    @discardableResult
    mutating func apply(_ command: DesktopCommand, space: PictureSpace,
                        windows: [AgentInkWindow] = []) throws -> String {
        guard command.drawing else { throw AgentInkError.unsupported }
        if command.kind == .clearAnnotations {
            clear()
            return "Drawings cleared. Start with absolute coordinates."
        }
        guard [space.size.width, space.size.height, space.bounds.width, space.bounds.height]
                .allSatisfy({ $0.isFinite && (1...65_536).contains($0) }),
              space.bounds.origin.x.isFinite, space.bounds.origin.y.isFinite,
              command.points.count <= 16_384, command.numbers.allSatisfy(\.isFinite),
              command.points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && space.contains($0) })
        else { throw AgentInkError.geometry }

        let id = space.displayID
        var display = displays[id] ?? Display(space)
        if space.size != display.space.size || space.bounds != display.space.bounds {
            display = Display(space)
        }

        if command.kind == .canvasList { return inventory(display) }
        if command.kind == .canvas {
            guard display.current.pending == nil else { throw AgentInkError.phase }
            let name = command.options["id"] ?? command.text
            switch command.name.lowercased() {
            case "open":
                guard canvasCount < 32 else { throw AgentInkError.capacity }
                guard Self.validID(name), name != "desktop", !displays.values.contains(where: { $0.boards[name] != nil })
                else { throw AgentInkError.identifier }
                display.boards[name] = AgentInkBoard(size: space.size)
                display.active = name
            case "select":
                guard display.boards[name] != nil else { throw AgentInkError.canvas }
                display.active = name
            case "desktop": display.active = "desktop"
            case "close":
                guard name != "desktop", display.boards.removeValue(forKey: name) != nil else { throw AgentInkError.canvas }
                if display.active == name { display.active = "desktop" }
            default: throw AgentInkError.canvas
            }
            displays[id] = display
            return inventory(display, list: false)
        }

        if let name = command.options["id"] {
            guard Self.validID(name) else { throw AgentInkError.identifier }
            for (otherID, other) in displays {
                for (key, board) in other.boards where otherID != id || key != display.active {
                    guard !board.marks.contains(where: { $0.id == name }), board.pending?.id != name
                    else { throw AgentInkError.identifier }
                }
            }
        }
        var board = display.current
        let response: String
        if command.kind == .ink {
            guard enabledTools.contains(command.name) else { throw AgentInkError.tool }
            response = try board.ink(command, clipboard: &display.clipboard, smoothing: smoothing,
                                     byteLimit: selectionByteLimit,
                                     pointScale: CGSize(width: space.bounds.width/space.size.width,
                                                        height: space.bounds.height/space.size.height))
        } else {
            guard board.pending == nil else { throw AgentInkError.phase }
            let mark = try command.kind == .label
                ? AgentInkMark.label(command, in: space.size, background: .windowBackgroundColor)
                : AgentInkMark.shape(command, in: space.size)
            try board.put(mark)
            response = Self.feedback(mark)
        }
        if display.active == "desktop", !windows.isEmpty {
            func target(at point: CGPoint) -> AgentInkWindow? {
                let center = space.global(point)
                return windows.first { $0.visible && $0.frame.contains(center) }
            }
            if display.current.pending == nil, let start = board.pending?.points.first {
                board.pending?.owner = target(at: start)
            }
            if let index = board.marks.indices.last, board.marks[index].revision != display.current.marks.last?.revision {
                let rect = board.marks[index].bounds
                board.marks[index].owner = display.current.pending?.owner ?? target(at: CGPoint(x: rect.midX, y: rect.midY))
            }
        }
        display.boards[display.active] = board
        displays[id] = display
        return response
    }

    private static func validID(_ id: String) -> Bool {
        guard let first = id.first, first.isLetter || first.isNumber else { return false }
        return id.utf8.count <= 128 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    static func feedback(_ mark: AgentInkMark) -> String {
        let rect = mark.bounds.integral
        let name = mark.id.map { " \($0)" } ?? ""
        return "Drawn\(name) [\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))]."
    }

    private func inventory(_ display: Display, list: Bool = true) -> String {
        let space = display.space
        let names = display.boards.keys.filter { $0 != "desktop" }.sorted().joined(separator: ",")
        let scale = display.active == "desktop" ? 1.0 : Self.canvasScale
        let x = scale * space.bounds.width/space.size.width
        let y = scale * space.bounds.height/space.size.height
        return "Active \(display.active). Bounds 0,0,\(Int(space.size.width)),\(Int(space.size.height)). " +
            String(format: "Scale %.3f,%.3f.", x, y) + (list ? " Canvases " + (names.isEmpty ? "none" : names) : "")
    }

    static let canvasScale = 0.72
}
