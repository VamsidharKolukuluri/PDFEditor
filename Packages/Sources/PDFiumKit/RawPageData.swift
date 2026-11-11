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
    public init(y: Double, x0: Double, x1: Double) { self.y = y; self.x0 = x0; self.x1 = x1 }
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
