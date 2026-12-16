#if SWIFT_PACKAGE
import AppKit
import AssistantControl
import Testing
@testable import DesktopAssistant

@MainActor struct AgentInkTests {
    private let space = PictureSpace(displayID: 7, bounds: CGRect(x: -640, y: 42, width: 640, height: 360),
                                     size: CGSize(width: 320, height: 240))
    private func command(_ kind: DesktopCommand.Kind, _ points: [(CGFloat,CGFloat)] = [], _ numbers: [Double] = [],
                         _ options: [String:String] = [:], name: String = "", text: String = "") -> DesktopCommand {
        var command = DesktopCommand(kind, line: 1)
        command.points = points.map { CGPoint(x: $0.0, y: $0.1) }
        command.numbers = numbers
        command.options = options
        command.name = name
        command.text = text
        return command
    }

    private func ink(_ name: String, _ gesture: String, _ points: [(CGFloat,CGFloat)] = []) -> DesktopCommand {
        command(.ink, points, [], ["gesture":gesture], name: name)
    }

    /// Read raw RGBA from a flipped, in-memory bitmap. Never instantiate an NSWindow or look up a display.
    private func raster(_ board: AgentInkBoard, scale: Int = 1, overlays: Bool = false) throws -> CGContext {
        let width = Int(board.size.width)*scale, height = Int(board.size.height)*scale
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        AgentInkRenderer.draw(board, in: context, opaque: true, overlays: overlays)
        return context
    }

    private func pixel(_ c: CGContext, _ x: Int, _ y: Int, channel: Int = 3) -> UInt8 {
        let index = y*c.bytesPerRow + 4*x + channel
        return c.data!.assumingMemoryBound(to: UInt8.self)[index]
    }

    @Test func primitivesUsePicturePixels() throws {
        var scene = AgentInkScene()
        let commands = [
            command(.rect, [(10,10),(60,40)], [], ["fill":"#00FF0080","stroke":"red","width":"4"]),
            command(.fill, [(80,10),(140,40)], [], ["color":"#EEA034"]),
            command(.box, [(160,10),(200,40)]),
            command(.line, [(210,10),(270,10)]),
            command(.circle, [(40,100)], [20], ["fill":"purple"]),
            command(.arc, [(100,100)], [20,0,90], ["width":"5"]),
            command(.platter, [(150,75),(250,125)], [], ["tint":"blue","radius":"90"]),
            command(.polyline, [(110,135),(122,166),(157,166),(129,186),(140,221),(110,200),
                                (80,221),(91,186),(63,166),(98,166),(110,135)], [], ["width":"4","id":"outline"])
        ]
        for item in commands { try scene.apply(item, space: space) }
        let board = try #require(scene.displays[7]?.current)
        #expect(board.marks.count == commands.count)
        for scale in [1,2] {
            let c = try raster(board, scale: scale)
            func alpha(_ x: Int, _ y: Int) -> UInt8 { pixel(c, x*scale, y*scale) }
            #expect(alpha(2,2) == 0)
            #expect(alpha(25,25) == 128)
            #expect(alpha(10,20) == 255)
            #expect(alpha(100,20) == 255)
            #expect(alpha(160,20) == 255 && alpha(180,20) == 0)
            #expect(alpha(240,10) == 255)
            #expect(alpha(40,100) == 255)
            #expect(alpha(114,114) > 200 && alpha(114,86) == 0)
            #expect(alpha(200,100) == 255 && alpha(150,75) < 20)
            #expect(alpha(110,135) > 0 && alpha(110,180) == 0 && alpha(80,221) > 0)
        }
        let flight = try #require(AgentInkMotion(commands[7], previous: nil, display: scene.displays[7]!, multiplier: 4))
        let half = try flight.preview(0.5, scene: AgentInkScene(), space: space)
        #expect(half.marks.count == 1)
        #expect(try pixel(raster(half), 80, 221) == 0)
    }

    @Test func labelAndInlineSymbolsStayLiteralAndMeasured() throws {
        var scene = AgentInkScene()
        let text = "Bring [[sf:star.fill]] [[sf:no.such.symbol.220493]]"
        let reply = try scene.apply(command(.label, [(275,220)], [], ["style":"headline","emphasized":"true"],
                                            text: text), space: space)
        #expect(!reply.contains("Bring"))
        let board = try #require(scene.displays[7]?.current)
        let mark = try #require(board.marks.first)
        guard case let .text(attributed, _, _) = mark.content else { Issue.record("Missing text"); return }
        #expect(attributed.string.contains("\u{fffc}"))
        #expect(attributed.string.contains("[[sf:no.such.symbol.220493]]"))
        #expect(CGRect(origin: .zero, size: space.size).contains(mark.bounds))
        let c = try raster(board)
        #expect(pixel(c, Int(mark.bounds.midX), Int(mark.bounds.midY)) > 0)
        try scene.apply(command(.ink, [(5,5)], [], ["size":"24","color":"red","gesture":"text"],
                                name: "text1", text: "Hello"), space: space)
        let withText = try raster(scene.displays[7]!.current)
        let rows = (5..<40).filter { y in (5..<100).contains { x in pixel(withText,x,y) > 0 } }
        #expect(rows.count > 8)
    }

    @Test func validationAndReplacementAreAtomic() throws {
        var scene = AgentInkScene()
        try scene.apply(command(.box, [(10,10),(50,50)], [], ["id":"A"]), space: space)
        try scene.apply(command(.line, [(10,10),(50,50)], [], ["id":"A"]), space: space)
        let board = try #require(scene.displays[7]?.current)
        #expect(board.marks.count == 1)
        for bad in [command(.fill, [(70,60),(10,20)]), command(.polyline, [(2,2),(2,2)]),
                    command(.line, [(0,0),(.nan,0)]), command(.line, [(0,0),(320,240)]),
                    command(.circle, [(4,4)], [10]), command(.arc, [(20,20)], [10,0,.infinity]),
                    command(.box, [(1,1),(10,10)], [], ["width":"0"]),
                    command(.line, [(5,1),(10,10)], [], ["color":"#DEAD"]),
                    command(.label, [(1,1)], text: String(repeating: "A", count: 2049)),
                    command(.click)] {
            #expect(throws: AgentInkError.self) { try scene.apply(bad, space: space) }
        }
        #expect(scene.displays[7]?.current.marks.first?.revision == board.marks.first?.revision)
    }

    @Test func canvasOwnershipCapacityAndClear() throws {
        var scene = AgentInkScene()
        func canvas(_ op: String, _ id: String) -> DesktopCommand { command(.canvas, [], [], ["id":id], name: op) }
        let mark = command(.box, [(1,1),(24,32)], [], ["id":"target"])
        try scene.apply(mark, space: space)
        for i in 1...32 { try scene.apply(canvas("open","c\(i)"), space: space) }
        #expect(throws: AgentInkError.self) { try scene.apply(canvas("open","c33"), space: space) }
        #expect(throws: AgentInkError.self) { try scene.apply(mark, space: space) }
        #expect(scene.canvasCount == 32 && scene.displays[7]?.current.marks.isEmpty == true)
        let list = try scene.apply(command(.canvasList), space: space)
        #expect(list.contains("c32") && list.contains("320,240"))
        try scene.apply(canvas("select","desktop"), space: space)
        #expect(scene.displays[7]?.current.marks.count == 1)
        try scene.apply(canvas("close","c4"), space: space)
        #expect(scene.canvasCount == 31)
        try scene.apply(command(.clearAnnotations), space: space)
        #expect(scene.displays.isEmpty)
        let overlay = AgentInk()
        overlay.clear()
        #expect(!overlay.visible)
    }

    @Test func phasesInterruptionMarkerAndEraser() throws {
        var scene = AgentInkScene()
        #expect(throws: AgentInkError.self) { try scene.apply(ink("pen","down"), space: space) }
        try scene.apply(ink("pen3","move",[(30,50)]), space: space)
        try scene.apply(ink("pen3","down"), space: space)
        try scene.apply(ink("pen3","move",[(90,50)]), space: space)
        #expect(throws: AgentInkError.self) { try scene.apply(ink("pen2","move",[(50,50)]), space: space) }
        let pending = try #require(scene.displays[7]?.current)
        #expect(try pixel(raster(pending, overlays: true), 60, 50) > 0)
        scene.interrupt(7)
        #expect(try pixel(raster(scene.displays[7]!.current, overlays: true), 60, 50) == 0)
        #expect(throws: AgentInkError.self) { try scene.apply(ink("pen3","down"), space: space) }
        try scene.apply(ink("bg","on"), space: space)
        try scene.apply(ink("bg","move",[(20,50)]), space: space)
        try scene.apply(ink("bg","down"), space: space)
        try scene.apply(ink("bg","move",[(110,50)]), space: space)
        try scene.apply(ink("bg","up"), space: space)
        try scene.apply(ink("bg","off"), space: space)
        try scene.apply(ink("eraser","stroke",[(60,30),(60,70)]), space: space)
        let board = try #require(scene.displays[7]?.current)
        #expect(board.textBackground == nil)
        let c = try raster(board)
        #expect((70...72).contains(pixel(c, 30, 50)) && pixel(c, 60, 50) == 0)
    }

    @Test func sevenPensRespectSpeedSmoothingAndToolAvailability() throws {
        var scene = AgentInkScene()
        let names = ["pen","pen2","pen3","pen4","pen5","pen6","pen7"]
        for (index, name) in names.enumerated() {
            let y = CGFloat(20+index*30)
            try scene.apply(ink(name,"move",[(10,y)]), space: space)
            try scene.apply(ink(name,"down"), space: space)
            let before = scene
            let move = command(.ink, [(110,y)], [200], ["gesture":"move"], name: name)
            try scene.apply(move, space: space)
            let motion = try #require(AgentInkMotion(move, previous: before.displays[7],
                                                    display: scene.displays[7]!, multiplier: 4))
            #expect(motion.duration == 1)
            let half = try motion.preview(0.5, scene: before, space: space)
            #expect(half.pending?.points.last == CGPoint(x: 60, y: y))
            #expect(before.displays[7]?.current.pending?.points.count == 1)
            try scene.apply(ink(name,"up",[(210,y+20)]), space: space)
        }
        let board = try #require(scene.displays[7]?.current)
        #expect(board.marks.count == 7 && board.pending == nil)
        let c = try raster(board)
        for y in stride(from: 20, through: 200, by: 30) {
            #expect(pixel(c,10,y) > 0 && pixel(c,210,y+20) > 0)
            #expect(pixel(c,110,y+5) > 0 && pixel(c,110,y) == 0)
        }
        scene.enabledTools.remove("pen3")
        #expect(throws: AgentInkError.self) { try scene.apply(ink("pen3","move",[(7,8)]), space: space) }
        let tooFast = command(.ink, [(10,20)], [10_001], ["gesture":"move"], name: "pen")
        #expect(throws: AgentInkError.self) { try scene.apply(tooFast, space: space) }
    }

    @Test func closingAWindowDropsItsPendingStrokeOnly() throws {
        var scene = AgentInkScene()
        let owner = AgentInkWindow(id: 3, pid: 42, frame: space.bounds, visible: true)
        try scene.apply(command(.circle, [(60,60)], [10]), space: space)
        try scene.apply(ink("pen","move",[(10,10)]), space: space, windows: [owner])
        try scene.apply(ink("pen","down"), space: space, windows: [owner])
        try scene.apply(ink("pen","move",[(30,10)]), space: space, windows: [owner])
        #expect(scene.isTracking)
        #expect(scene.follow([]) == [7])
        let board = try #require(scene.displays[7]?.current)
        #expect(board.pending == nil && board.positions.isEmpty)
        #expect(board.marks.count == 1 && !scene.isTracking)
        #expect(throws: AgentInkError.self) { try scene.apply(ink("pen","up"), space: space) }
    }

    @Test func privateLassoCutPasteAndFailedAllocation() throws {
        var scene = AgentInkScene()
        try scene.apply(command(.fill, [(10,10),(50,50)]), space: space)
        try scene.apply(ink("selection","stroke",[(5,5),(60,5),(5,60),(5,5)]), space: space)
        try scene.apply(ink("selection","copy"), space: space)
        scene.selectionByteLimit = 1
        #expect(throws: AgentInkError.self) { try scene.apply(ink("selection","cut"), space: space) }
        #expect(try pixel(raster(scene.displays[7]!.current), 20, 20) == 255)
        scene.selectionByteLimit = 64 * 1024 * 1024
        try scene.apply(ink("selection","cut"), space: space)
        let other = PictureSpace(displayID: 9, bounds: space.bounds, size: space.size)
        let paste = ink("selection","paste",[(100,100)])
        #expect(throws: AgentInkError.self) { try scene.apply(paste, space: other) }
        try scene.apply(paste, space: space)
        let c = try raster(scene.displays[7]!.current)
        #expect(pixel(c,20,20) == 0 && pixel(c,45,45) == 255)
        #expect(pixel(c,115,115) == 255 && pixel(c,140,140) == 0)
    }

    @Test func followsOwnerAndDropsReusedWindow() throws {
        var scene = AgentInkScene()
        func target(_ x: CGFloat, _ visible: Bool, pid: Int32 = 8) -> AgentInkWindow {
            AgentInkWindow(id: 1, pid: pid, frame: CGRect(x: x,y: 42,width: 400,height: 240), visible: visible)
        }
        try scene.apply(command(.fill, [(20,20),(40,40)]), space: space, windows: [target(-640,true)])
        #expect(scene.follow([target(-540,true)]) == [7])
        #expect(scene.displays[7]?.current.marks.first?.frame.minX == 70)
        _ = scene.follow([target(-540,false)])
        #expect(scene.displays[7]?.current.isVisible == false)
        _ = scene.follow([target(-540,true)])
        #expect(scene.displays[7]?.current.isVisible == true)
        _ = scene.follow([target(-540,true,pid: 11)])
        #expect(scene.displays[7]?.current.marks.isEmpty == true)
    }
}
#endif
