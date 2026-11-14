import Foundation

/// RGBA colour with components in 0...1.
public struct RawColor: Sendable, Equatable, Hashable {
    public var r: Double, g: Double, b: Double, a: Double
    public init(r: Double, g: Double, b: Double, a: Double) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }
    public static let black = RawColor(r: 0, g: 0, b: 0, a: 1)
}

/// A single extracted glyph in PDF user space (origin bottom-left, y up).
///
/// All PDFium handles have been resolved to `Sendable` values on the actor:
/// `textObjectID` / `fontID` are the owning handles' pointer identities, which
/// EditorCore uses only for grouping — never for dereferencing.
public struct RawChar: Sendable {
    public var text: String          // visible character(s); ligatures expanded
    public var unicode: UInt32
    /// Loose character box in page space.
    public var left: Double, top: Double, right: Double, bottom: Double
    public var originX: Double, originY: Double   // baseline origin
    public var fontSize: Double
    public var angle: Double          // radians; nonzero == rotated glyph
    public var fill: RawColor
    public var isGenerated: Bool      // PDFium-inferred space/newline
    public var isInvisible: Bool      // render mode 3 (e.g. OCR layer)
    public var textObjectID: Int
    public var textObjectIndex: Int   // index in the page's object list (-1 if unknown)
    public var fontID: Int
    public var fontName: String       // base font name, e.g. "ABCDE+Calibri-Bold"
    public var fontWeight: Int
    public var fontFlags: Int
    public var italicAngle: Double
    public var isEmbedded: Bool

    public init(
        text: String, unicode: UInt32,
        left: Double, top: Double, right: Double, bottom: Double,
        originX: Double, originY: Double, fontSize: Double, angle: Double,
        fill: RawColor, isGenerated: Bool, isInvisible: Bool,
        textObjectID: Int, textObjectIndex: Int, fontID: Int, fontName: String,
        fontWeight: Int, fontFlags: Int, italicAngle: Double, isEmbedded: Bool
    ) {
        self.text = text; self.unicode = unicode
        self.left = left; self.top = top; self.right = right; self.bottom = bottom
        self.originX = originX; self.originY = originY
        self.fontSize = fontSize; self.angle = angle; self.fill = fill
        self.isGenerated = isGenerated; self.isInvisible = isInvisible
        self.textObjectID = textObjectID; self.textObjectIndex = textObjectIndex
        self.fontID = fontID; self.fontName = fontName
        self.fontWeight = fontWeight; self.fontFlags = fontFlags
        self.italicAngle = italicAngle; self.isEmbedded = isEmbedded
    }
}

public struct RawImage: Sendable {
    public var left: Double, bottom: Double, right: Double, top: Double
    public var pixelWidth: Int, pixelHeight: Int
    /// Index in the page's object list.
    public var objectIndex: Int = -1
}

public struct RawPath: Sendable {
    public var left: Double, bottom: Double, right: Double, top: Double
    public var hasStroke: Bool
    public var hasFill: Bool
    /// Axis-aligned horizontal line segments in page space (y positions), derived
    /// from the path's own segments plus the top/bottom edges of stroked rects.
    public var horizontalRules: [HorizontalRule]
    /// Index in the page's object list.
    public var objectIndex: Int = -1
    /// Stroke width in page units (0 when not stroked).
    public var lineWidth: Double = 0
    public var fillColor: RawColor? = nil
    public var strokeColor: RawColor? = nil
}

/// A horizontal rule: a y position spanning [x0, x1].
public struct HorizontalRule: Sendable {
    public var y: Double
    public var x0: Double
    public var x1: Double
    /// Height of the path this edge belongs to. A rule is a line and so is
    /// thin; a tall value means this is the top or bottom of a box, which looks
    /// nothing like a separator to a reader even though the geometry matches.
    public var pathHeight: Double
    /// Whether that path is stroked. A stroked rectangle's edges are drawn
    /// lines; a filled box's edges are just where the fill stops.
    public var stroked: Bool

    public init(y: Double, x0: Double, x1: Double, pathHeight: Double = 0, stroked: Bool = true) {
        self.y = y; self.x0 = x0; self.x1 = x1; self.pathHeight = pathHeight; self.stroked = stroked
    }

    /// Whether this is something a reader would take as a line between blocks.
    public var looksLikeASeparator: Bool { stroked || pathHeight <= 1.5 }
}

public struct RawFormObject: Sendable {
    public var left: Double, bottom: Double, right: Double, top: Double
    /// Index in the page's object list.
    public var objectIndex: Int = -1
}

public struct RawAnnotation: Sendable {
    public var subtype: Int
    public var left: Double, bottom: Double, right: Double, top: Double
}

/// Everything extracted from one page, as pure `Sendable` values. This is the
/// hand-off from the PDFium actor to EditorCore.
public struct RawPageData: Sendable {
    public var index: Int
    public var width: Double
    public var height: Double
    public var rotation: Int          // 0,1,2,3 == 0/90/180/270°
    public var chars: [RawChar]
    public var images: [RawImage]
    public var paths: [RawPath]
    public var forms: [RawFormObject]
    public var annotations: [RawAnnotation]

    public var isRotated: Bool { rotation % 4 != 0 }
}


/// Maps between a page's unrotated user space (what the content stream and the
/// splicers use) and its displayed space (what PDFium renders and the model
/// reports, honouring /Rotate). Both are PDF-style, y up.
public struct PageSpace: Sendable, Equatable {
    /// 0, 1, 2, 3 = 0°, 90°, 180°, 270° clockwise.
    public let rotation: Int
    /// Unrotated (user space) page size.
    public let userWidth: Double, userHeight: Double

    public init(rotation: Int, userWidth: Double, userHeight: Double) {
        self.rotation = ((rotation % 4) + 4) % 4
        self.userWidth = userWidth
        self.userHeight = userHeight
    }

    /// From the displayed size (as PDFium reports it) and the rotation.
    public init(rotation: Int, displayWidth: Double, displayHeight: Double) {
        let r = ((rotation % 4) + 4) % 4
        self.rotation = r
        if r % 2 == 1 { userWidth = displayHeight; userHeight = displayWidth } else { userWidth = displayWidth; userHeight = displayHeight }
    }

    public var isIdentity: Bool { rotation == 0 }

    public func toDisplay(x: Double, y: Double) -> (x: Double, y: Double) {
        switch rotation {
        case 1: return (y, userWidth - x)
        case 2: return (userWidth - x, userHeight - y)
        case 3: return (userHeight - y, x)
        default: return (x, y)
        }
    }

    public func toUser(x: Double, y: Double) -> (x: Double, y: Double) {
        switch rotation {
        case 1: return (userWidth - y, x)
        case 2: return (userWidth - x, userHeight - y)
        case 3: return (y, userHeight - x)
        default: return (x, y)
        }
    }

    public func toDisplay(minX: Double, minY: Double, maxX: Double, maxY: Double) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        let a = toDisplay(x: minX, y: minY), b = toDisplay(x: maxX, y: maxY)
        return (min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
    }

    public func toUser(minX: Double, minY: Double, maxX: Double, maxY: Double) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        let a = toUser(x: minX, y: minY), b = toUser(x: maxX, y: maxY)
        return (min(a.x, b.x), min(a.y, b.y), max(a.x, b.x), max(a.y, b.y))
    }

    /// A displayed-space affine transform `(a b c d e f)` expressed in user space:
    /// R⁻¹ · T · R.
    public func toUser(a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) -> (a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        func apply(_ m: (Double, Double, Double, Double, Double, Double), _ x: Double, _ y: Double) -> (Double, Double) {
            (m.0 * x + m.2 * y + m.4, m.1 * x + m.3 * y + m.5)
        }
        // Build T_user by mapping three points: user → display → T → user.
        func through(_ x: Double, _ y: Double) -> (Double, Double) {
            let d0 = toDisplay(x: x, y: y)
            let t = apply((a, b, c, d, e, f), d0.x, d0.y)
            let u = toUser(x: t.0, y: t.1)
            return (u.x, u.y)
        }
        let o = through(0, 0), px = through(1, 0), py = through(0, 1)
        return (px.0 - o.0, px.1 - o.1, py.0 - o.0, py.1 - o.1, o.0, o.1)
    }
}
