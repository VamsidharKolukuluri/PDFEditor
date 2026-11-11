import Foundation

/// The construction operators of one path (`m l c v y h re`), parsed to
/// editable coordinates and written back as operators. Coordinates are kept
/// in the path's own user space; callers convert through the CTM.
public struct PathGeometry: Equatable, Sendable {
    public struct Segment: Equatable, Sendable {
        public var op: String
        /// Operands in user space: pairs for m/l/c/v/y, `x y w h` for re, none for h.
        public var coords: [Double]
    }
    public var segments: [Segment]

    /// A point the user can grab: a vertex (anchor) or a Bézier control point.
    public struct Point: Equatable, Sendable {
        public enum Role: Equatable, Sendable { case anchor, control }
        public var segment: Int
        /// Index of the x coordinate within the segment's operands.
        public var offset: Int
        public var role: Role
        public var x: Double
        public var y: Double
    }

    public init(segments: [Segment]) { self.segments = segments }

    /// Parses the operations from `start` up to (not including) `end`.
    public static func parse(_ operations: ArraySlice<ContentOperation>) -> PathGeometry? {
        var segments: [Segment] = []
        for op in operations {
            let nums = op.operands.compactMap(\.doubleValue)
            switch op.name {
            case "m", "l": guard nums.count >= 2 else { return nil }; segments.append(Segment(op: op.name, coords: Array(nums.suffix(2))))
            case "c": guard nums.count >= 6 else { return nil }; segments.append(Segment(op: "c", coords: Array(nums.suffix(6))))
            case "v", "y": guard nums.count >= 4 else { return nil }; segments.append(Segment(op: op.name, coords: Array(nums.suffix(4))))
            case "re": guard nums.count >= 4 else { return nil }; segments.append(Segment(op: "re", coords: Array(nums.suffix(4))))
            case "h": segments.append(Segment(op: "h", coords: []))
            case "W", "W*": return nil // clipping paths are not edited
            default: return nil        // anything else means this isn't a plain path
            }
        }
        return segments.isEmpty ? nil : PathGeometry(segments: segments)
    }

    /// Grab points in user space. A `re` exposes its four corners.
    public var points: [Point] {
        var out: [Point] = []
        for (i, s) in segments.enumerated() {
            switch s.op {
            case "m", "l":
                out.append(Point(segment: i, offset: 0, role: .anchor, x: s.coords[0], y: s.coords[1]))
            case "c":
                out.append(Point(segment: i, offset: 0, role: .control, x: s.coords[0], y: s.coords[1]))
                out.append(Point(segment: i, offset: 2, role: .control, x: s.coords[2], y: s.coords[3]))
                out.append(Point(segment: i, offset: 4, role: .anchor, x: s.coords[4], y: s.coords[5]))
            case "v", "y":
                out.append(Point(segment: i, offset: 0, role: .control, x: s.coords[0], y: s.coords[1]))
                out.append(Point(segment: i, offset: 2, role: .anchor, x: s.coords[2], y: s.coords[3]))
            case "re":
                let x = s.coords[0], y = s.coords[1], w = s.coords[2], h = s.coords[3]
                out.append(Point(segment: i, offset: 0, role: .anchor, x: x, y: y))
                out.append(Point(segment: i, offset: 1, role: .anchor, x: x + w, y: y))
                out.append(Point(segment: i, offset: 2, role: .anchor, x: x + w, y: y + h))
                out.append(Point(segment: i, offset: 3, role: .anchor, x: x, y: y + h))
            default: break
            }
        }
        return out
    }

    /// Moves points (indices into `points`) to new user-space positions. A
    /// rectangle whose corners no longer form a rectangle becomes `m l l l h`.
    public func moving(_ moves: [Int: (x: Double, y: Double)]) -> PathGeometry {
        var result = self
        let pts = points
        var rectCorners: [Int: [Int: (Double, Double)]] = [:] // segment → corner → new
        for (index, target) in moves {
            guard index < pts.count else { continue }
            let p = pts[index]
            if result.segments[p.segment].op == "re" {
                rectCorners[p.segment, default: [:]][p.offset] = target
            } else {
                result.segments[p.segment].coords[p.offset] = target.x
                result.segments[p.segment].coords[p.offset + 1] = target.y
            }
        }
        // Rebuild edited rectangles from their four (possibly moved) corners.
        for (segIndex, moved) in rectCorners.sorted(by: { $0.key > $1.key }) {
            let s = result.segments[segIndex]
            let x = s.coords[0], y = s.coords[1], w = s.coords[2], h = s.coords[3]
            var corners = [(x, y), (x + w, y), (x + w, y + h), (x, y + h)]
            for (c, p) in moved { corners[c] = p }
            let isRect = abs(corners[0].1 - corners[1].1) < 1e-6 && abs(corners[1].0 - corners[2].0) < 1e-6
                && abs(corners[2].1 - corners[3].1) < 1e-6 && abs(corners[3].0 - corners[0].0) < 1e-6
            if isRect {
                result.segments[segIndex] = Segment(op: "re", coords: [corners[0].0, corners[0].1, corners[1].0 - corners[0].0, corners[3].1 - corners[0].1])
            } else {
                let replacement = [Segment(op: "m", coords: [corners[0].0, corners[0].1]),
                                   Segment(op: "l", coords: [corners[1].0, corners[1].1]),
                                   Segment(op: "l", coords: [corners[2].0, corners[2].1]),
                                   Segment(op: "l", coords: [corners[3].0, corners[3].1]),
                                   Segment(op: "h", coords: [])]
                result.segments.replaceSubrange(segIndex...segIndex, with: replacement)
            }
        }
        return result
    }

    /// The operators, ready to splice back in front of the painting operator.
    public var operatorText: String {
        segments.map { s in
            (s.coords.map(Serializer.formatReal) + [s.op]).joined(separator: " ")
        }.joined(separator: " ") + " "
    }

    /// Bounding box of all points (user space).
    public var bounds: (minX: Double, minY: Double, maxX: Double, maxY: Double)? {
        let pts = points
        guard let first = pts.first else { return nil }
        var r = (minX: first.x, minY: first.y, maxX: first.x, maxY: first.y)
        for p in pts { r.minX = min(r.minX, p.x); r.minY = min(r.minY, p.y); r.maxX = max(r.maxX, p.x); r.maxY = max(r.maxY, p.y) }
        return r
    }
}
