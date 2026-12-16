import Foundation

enum SolidInk {
    static func project(vertices: [[Double]], edges: [[Int]], yaw: Double = 0.52) -> [InkMark]? {
        guard (2...256).contains(vertices.count), (1...512).contains(edges.count),
              yaw.isFinite else { return nil }

        // Positive depth is closer. A slight elevation keeps the top of the cube visible.
        let c = cos(yaw), s = sin(yaw)
        let tilt = 0.32
        let up = cos(tilt), forward = sin(tilt)
        var points: [(point: CGPoint, depth: Double)] = []
        var unique = Set<[Double]>()
        for v in vertices {
            guard v.count == 3, v.allSatisfy({ $0.isFinite && abs($0) <= 1 }),
                  unique.insert(v).inserted else { return nil }
            let x = c * v[0] + s * v[2]
            let z = c * v[2] - s * v[0]
            let y = up * v[1] - forward * z
            let depth = forward * v[1] + up * z
            // Rotation preserves radius <= sqrt(3), safely inside the camera at z = 4.
            let scale = 800 / (4 - depth)
            let point = CGPoint(x: 500 + x * scale, y: 500 - y * scale)
            guard (0...1000).contains(point.x), (0...1000).contains(point.y) else { return nil }
            points.append((point, depth))
        }

        var seen = Set<Int>()
        var strokes: [(depth: Double, mark: InkMark)] = []
        for edge in edges {
            guard edge.count == 2, points.indices.contains(edge[0]), points.indices.contains(edge[1])
            else { return nil }
            let i = min(edge[0], edge[1]), j = max(edge[0], edge[1])
            guard i != j, seen.insert(i * points.count + j).inserted else { return nil }
            let a = points[i], b = points[j]
            guard hypot(a.point.x - b.point.x, a.point.y - b.point.y) >= 0.5 else { return nil }
            let depth = (a.depth + b.depth) / 2
            let color = depth < -0.15 ? "#647ACB" : depth > 0.15 ? "#61F4DE" : "#62BFFF"
            strokes.append((depth, .line([a.point, b.point], color, 2)))
        }
        return strokes.sorted { $0.depth < $1.depth }.map(\.mark)
    }

    static func cube() -> [InkMark] {
        let corners: [[Double]] = [
            [-1,-1,-1], [1,-1,-1], [1,1,-1], [-1,1,-1],
            [-1,-1,1], [1,-1,1], [1,1,1], [-1,1,1]
        ]
        return project(vertices: corners, edges: [
            [0,1], [1,2], [2,3], [3,0], [4,5], [5,6], [6,7], [7,4],
            [0,4], [1,5], [2,6], [3,7]
        ]) ?? []
    }
}
