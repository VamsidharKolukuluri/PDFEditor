import Foundation

/// A rectangle in PDF page space (y up) defined by its edges.
///
/// Unlike `CGRect`, this treats zero-height and zero-width rectangles as real:
/// a ruled table line has zero height, and `CGRect` would consider it empty so
/// it would never intersect or union. The brief calls this out explicitly.
public struct EdgeRect: Sendable, Equatable {
    public var minX: Double
    public var minY: Double
    public var maxX: Double
    public var maxY: Double

    public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = min(minX, maxX)
        self.minY = min(minY, maxY)
        self.maxX = max(minX, maxX)
        self.maxY = max(minY, maxY)
    }

    public var width: Double { maxX - minX }
    public var height: Double { maxY - minY }
    public var midX: Double { (minX + maxX) / 2 }
    public var midY: Double { (minY + maxY) / 2 }

    /// Horizontal overlap, inclusive, tolerant of zero width.
    public func overlapsHorizontally(_ other: EdgeRect, slop: Double = 0) -> Bool {
        minX - slop <= other.maxX && other.minX - slop <= maxX
    }

    /// Length of the horizontal overlap (0 if none).
    public func horizontalOverlapLength(_ other: EdgeRect) -> Double {
        max(0, min(maxX, other.maxX) - max(minX, other.minX))
    }

    public func contains(x: Double, y: Double) -> Bool {
        x >= minX && x <= maxX && y >= minY && y <= maxY
    }

    public func unioned(_ other: EdgeRect) -> EdgeRect {
        EdgeRect(minX: Swift.min(minX, other.minX),
                 minY: Swift.min(minY, other.minY),
                 maxX: Swift.max(maxX, other.maxX),
                 maxY: Swift.max(maxY, other.maxY))
    }

    /// Whether two rects touch or overlap in both axes, treating zero-thickness
    /// rects (lines) as touching anything they coincide with.
    public func touches(_ other: EdgeRect, slop: Double) -> Bool {
        let xTouch = minX - slop <= other.maxX && other.minX - slop <= maxX
        let yTouch = minY - slop <= other.maxY && other.minY - slop <= maxY
        return xTouch && yTouch
    }

    public static func bounding(_ rects: [EdgeRect]) -> EdgeRect? {
        guard var r = rects.first else { return nil }
        for other in rects.dropFirst() { r = r.unioned(other) }
        return r
    }
}
