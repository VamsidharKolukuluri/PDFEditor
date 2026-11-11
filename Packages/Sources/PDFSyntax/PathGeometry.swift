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

    /// Removes a grab point. A rectangle corner removal turns the `re` into a
    /// polygon first. Removing a `m` makes the following segment the new start;
    /// removing a curve's anchor drops that curve. Control points can't be removed.
    public func removing(_ index: Int) -> PathGeometry? {
        let pts = points
        guard index < pts.count, pts[index].role == .anchor else { return nil }
        var g = self
        let p = pts[index]
        if g.segments[p.segment].op == "re" {
            // Polygon with that corner dropped.
            let s = g.segments[p.segment]
            let x = s.coords[0], y = s.coords[1], w = s.coords[2], h = s.coords[3]
            var corners = [(x, y), (x + w, y), (x + w, y + h), (x, y + h)]
            corners.remove(at: p.offset)
            var replacement = [Segment(op: "m", coords: [corners[0].0, corners[0].1])]
            for c in corners.dropFirst() { replacement.append(Segment(op: "l", coords: [c.0, c.1])) }
            replacement.append(Segment(op: "h", coords: []))
            g.segments.replaceSubrange(p.segment...p.segment, with: replacement)
            return g
        }
        switch g.segments[p.segment].op {
        case "m":
            // The next drawing segment starts the subpath instead.
            let next = p.segment + 1
            guard next < g.segments.count, g.segments[next].op != "h", g.segments[next].op != "m" else { return nil }
            let n = g.segments[next]
            g.segments[next] = Segment(op: "m", coords: Array(n.coords.suffix(2)))
            g.segments.remove(at: p.segment)
        default:
            g.segments.remove(at: p.segment)
        }
        // Drop a subpath left with only a move (and its close).
        return g.segments.contains(where: { ["l", "c", "v", "y", "re"].contains($0.op) }) ? g : nil
    }

    /// Inserts a vertex after grab point `index` (an anchor) at user-space (x, y):
    /// a new line segment, or a split of the following curve. Rectangles become
    /// polygons first.
    public func inserting(after index: Int, x: Double, y: Double) -> PathGeometry? {
        let pts = points
        guard index < pts.count, pts[index].role == .anchor else { return nil }
        var g = self
        let p = pts[index]
        if g.segments[p.segment].op == "re" {
            let s = g.segments[p.segment]
            let rx = s.coords[0], ry = s.coords[1], w = s.coords[2], h = s.coords[3]
            var corners = [(rx, ry), (rx + w, ry), (rx + w, ry + h), (rx, ry + h)]
            corners.insert((x, y), at: p.offset + 1)
            var replacement = [Segment(op: "m", coords: [corners[0].0, corners[0].1])]
            for c in corners.dropFirst() { replacement.append(Segment(op: "l", coords: [c.0, c.1])) }
            replacement.append(Segment(op: "h", coords: []))
            g.segments.replaceSubrange(p.segment...p.segment, with: replacement)
            return g
        }
        let next = p.segment + 1
        if next < g.segments.count, g.segments[next].op == "c" {
            // Split the Bézier at its midpoint, then move the new anchor to (x, y).
            let c = g.segments[next].coords
            let p0 = (pts[index].x, pts[index].y), p1 = (c[0], c[1]), p2 = (c[2], c[3]), p3 = (c[4], c[5])
            func mid(_ a: (Double, Double), _ b: (Double, Double)) -> (Double, Double) { ((a.0 + b.0) / 2, (a.1 + b.1) / 2) }
            let p01 = mid(p0, p1), p12 = mid(p1, p2), p23 = mid(p2, p3)
            let p012 = mid(p01, p12), p123 = mid(p12, p23)
            let first = Segment(op: "c", coords: [p01.0, p01.1, p012.0, p012.1, x, y])
            let second = Segment(op: "c", coords: [p123.0, p123.1, p23.0, p23.1, p3.0, p3.1])
            g.segments.replaceSubrange(next...next, with: [first, second])
            return g
        }
        g.segments.insert(Segment(op: "l", coords: [x, y]), at: next)
        return g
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
