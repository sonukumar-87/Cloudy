#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct SolidInkTests {
    @Test func cubeHasTwelveVisibleEdges() {
        let marks = SolidInk.cube()
        #expect(marks.count == 12)
        var colors = Set<String>()
        var corners: [CGPoint] = []
        for mark in marks {
            guard case let .line(points, color, width) = mark else {
                Issue.record("Expected a wireframe line")
                return
            }
            #expect(width > 0 && width.isFinite)
            #expect(points.count == 2 && points.first != points.last)
            #expect(color.count == 7 && color.first == "#" && color.dropFirst().allSatisfy { $0.isHexDigit })
            colors.insert(color)
            for p in points {
                #expect((0...1000).contains(p.x) && (0...1000).contains(p.y))
                if !corners.contains(p) { corners.append(p) }
            }
        }
        #expect(corners.count == 8)
        #expect(colors.count > 1)
    }

    @Test func perspectiveAndPainterOrder() throws {
        let vertices: [[Double]] = [[-1,0,1], [1,0,1], [-1,0,-1], [1,0,-1]]
        let marks = try #require(SolidInk.project(vertices: vertices, edges: [[0,1],[2,3]], yaw: 0))
        try #require(marks.count == 2)
        guard case let .line(far, back, _) = marks[0], case let .line(near, front, _) = marks[1] else {
            Issue.record("Expected two lines")
            return
        }
        try #require(far.count == 2 && near.count == 2)
        #expect(back != front)
        #expect(far[0].y < 500 && near[0].y > 500)
        #expect(near[1].x - near[0].x > far[1].x - far[0].x)
    }

    @Test func yawUsesRadiansAndScreenYPointsDown() throws {
        let vertices: [[Double]] = [[0,1,0], [0,0,1]]
        let marks = try #require(SolidInk.project(vertices: vertices, edges: [[0,1]], yaw: .pi / 2))
        guard case let .line(points, _, _)? = marks.first else {
            Issue.record("Missing rotated edge")
            return
        }
        try #require(points.count == 2)
        #expect(points[0].y < 500)
        #expect(abs(points[1].x - 700) < 0.001)
        #expect(abs(points[1].y - 500) < 0.001)
    }

    @Test func rejectsMalformedAndDegenerateGeometry() {
        let vertices: [[Double]] = [[0,0,0], [1,0,0]]
        let invalid: [[[Int]]] = [[], [[]], [[0]], [[0,1,0]], [[-1,0]], [[0,2]], [[0,Int.max]],
                                  [[0,0]], [[0,1],[1,0]], [[0,1],[1,2]]]
        for edges in invalid {
            #expect(SolidInk.project(vertices: vertices, edges: edges) == nil)
        }
        let bad: [[Double]] = [[], [1,0], [1,0,0,0], [.nan,0,0], [0,.infinity,0],
                               [0,0,-1.01], [1.01,0,0], [0,0,0], [0.000001,0,0]]
        for point in bad {
            #expect(SolidInk.project(vertices: [[0,0,0], point], edges: [[0,1]]) == nil)
        }
        #expect(SolidInk.project(vertices: [], edges: [[0,1]]) == nil)
        #expect(SolidInk.project(vertices: vertices, edges: [[0,1]], yaw: .nan) == nil)
        #expect(SolidInk.project(vertices: vertices, edges: [[0,1]], yaw: .infinity) == nil)
    }

    @Test func boundsWorkBeforeProjection() {
        let vertices = (0...256).map { [Double($0) / 128 - 1, 0.0, 0.0] }
        #expect(SolidInk.project(vertices: vertices, edges: [[0,1]]) == nil)
        let edges = (0..<513).map { [$0 / 32, 32 + $0 % 32] }
        #expect(SolidInk.project(vertices: Array(vertices.prefix(64)), edges: edges) == nil)
    }
}
#endif
