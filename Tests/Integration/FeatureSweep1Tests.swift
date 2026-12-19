#if SWIFT_PACKAGE
import CoreGraphics
import Foundation
import Testing
@testable import AssistantControl
import AssistantScreenText
@testable import DesktopAssistant

@MainActor struct FeatureSweep1Tests {
    private let space = PictureSpace(displayID: 42,
                                     bounds: CGRect(x: -800, y: 100, width: 800, height: 600),
                                     size: CGSize(width: 1600, height: 900))

    @Test func delayedDeliveryExpiresAtTheTokenWindowBoundary() throws {
        let gate = DesktopEventGate {}
        let tokens = try (0..<1025).map { _ in try gate.token(release: false) }
        gate.observe(tokens[1])
        #expect(!gate.interrupted)
        gate.observe(tokens[0])
        #expect(gate.interrupted)
        #expect(throws: DesktopInputFailure.self) { try gate.token(release: false) }
        _ = try gate.token(release: true)
        #expect(gate.interrupted)
    }

    @Test func relativeDragSurvivesSplitCoordinatesAndLineEndings() throws {
        var stream = CommandStream()
        var delivered: [DesktopCommand] = []
        for (chunk, lines) in [("move 10,20\r", []), ("\ndrag +5,", [1]), ("+7\r", []), ("\n", [2])] {
            try stream.append(chunk)
            let ready = try stream.takeReady(size: space.size, pointer: .zero)
            #expect(ready.map(\.line) == lines)
            delivered += ready
        }
        #expect(delivered.last?.points == [CGPoint(x: 15, y: 27)])
        let complete = try stream.finish(size: space.size, pointer: .zero)
        #expect(complete == delivered)
    }

    @Test func adjacentDisplaySeamIsOutsideTheCapturedPicture() throws {
        let screens = [space.bounds, CGRect(x: 0, y: 0, width: 800, height: 600)]
        let seam = CGPoint(x: 0, y: 130)
        #expect(AgentFrame.activeDisplay(screens, window: nil, mouse: seam, keeping: 0) == 1)
        #expect(!space.contains(space.picture(seam)))
        let last = CGPoint(x: -0.5, y: 130)
        let pixel = space.picture(last)
        #expect(pixel == CGPoint(x: 1599, y: 45))
        #expect(space.global(pixel) == last)
        #expect(throws: CommandError.self) {
            try CommandParser.parse("move +1,+0", size: space.size, pointer: pixel)
        }
    }

    @Test func partialSnapshotClipsAtSeamAndBudgetsCompleteUTF8Rows() {
        let lease = FocusLease(pid: 42, window: 2, bounds: nil, focus: 1)
        let snapshot = WindowText(lease: lease, nodes: [
            .init(path: "a", role: "AXButton", label: "Outside", state: "AXPress",
                  bounds: CGRect(x: 5, y: 110, width: 20, height: 20)),
            .init(path: "b", role: "AXButton", label: "保存", state: "AXPress",
                  bounds: CGRect(x: -20, y: 110, width: 40, height: 20))
        ], partial: true)
        let header = "Partial AX tree\n"
        let expected = header + "#2 AXButton \"保存\" AXPress [1560,15,1600,45]\n"
        func render(_ limit: Int) -> String {
            snapshot.render(bounds: space.bounds, pixels: space.size, limit: limit, compact: true)
        }
        #expect(render(expected.utf8.count) == expected)
        #expect(render(expected.utf8.count - 1) == header)
    }

    @Test func partialSnapshotOnlyEmitsACompleteHeaderWithinBudget() {
        let lease = FocusLease(pid: 42, window: 2, bounds: nil, focus: 1)
        let snapshot = WindowText(lease: lease, nodes: [], partial: true)
        let header = "Partial AX tree\n"
        for compact in [false, true] {
            for limit in [0, 8, header.utf8.count - 1, header.utf8.count] {
                let output = snapshot.render(bounds: space.bounds, pixels: space.size, limit: limit, compact: compact)
                #expect(output == (limit < header.utf8.count ? "" : header))
            }
        }
    }

    @Test(arguments: ["clear", "clearAnnotations"])
    func clearAllowsReopeningTheSameCanvasInOneBatch(_ clear: String) throws {
        let batch = "canvas open draft\n\(clear)\ncanvas open draft"
        let commands = try CommandParser.parse(batch, size: space.size, pointer: .zero)
        #expect(commands.map(\.kind) == [.canvas, .clearAnnotations, .canvas])
        var scene = AgentInkScene()
        for command in commands {
            try scene.apply(command, space: space)
        }
        #expect(scene.canvasCount == 1)
        #expect(scene.displays[space.displayID]?.active == "draft")
    }

    @Test(arguments: ["clear", "clearAnnotations"])
    func clearDiscardsInheritedCanvasesAndPendingInk(_ clear: String) throws {
        let prefix = "canvas select existing\npen move 10,20\npen down\n\(clear)\n"
        let fresh = prefix + "canvas select desktop\ncanvas open existing\npen move 20,30"
        let commands = try CommandParser.parse(fresh, size: space.size, pointer: .zero)
        #expect(commands.last?.points == [CGPoint(x: 20, y: 30)])
        for invalid in ["canvas select existing", "canvas close existing", "pen up", "pen move +1,+2"] {
            #expect(throws: CommandError.self) {
                try CommandParser.parse(prefix + invalid, size: space.size, pointer: .zero)
            }
        }
    }

    @Test func clearReleasesCanvasAndShapeNamesAndRestoresDesktop() throws {
        var scene = AgentInkScene()
        let batch = """
        canvas open draft
        fill 10,20,40,60 red id item
        clear
        fill 50,60,80,90 blue id item
        """
        for command in try CommandParser.parse(batch, size: space.size, pointer: .zero) {
            try scene.apply(command, space: space)
        }
        #expect(scene.canvasCount == 0)
        let desktop = try #require(scene.geometry(in: space))
        #expect(!desktop.canvas)
        #expect(desktop.count == 1)
        #expect(desktop.bounds == CGRect(x: 50, y: 60, width: 30, height: 30))

        for command in try CommandParser.parse("canvas open draft", size: space.size, pointer: .zero) {
            try scene.apply(command, space: space)
        }
        #expect(scene.canvasCount == 1)
        #expect(scene.geometry(in: space) == nil)
    }
}
#endif
