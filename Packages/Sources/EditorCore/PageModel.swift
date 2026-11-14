import Foundation
import PDFiumKit

public enum TextAlignment: Sendable, Equatable {
    case left, center, right, justify
}

/// Unambiguous name for apps that also import SwiftUI (which has its own
/// `TextAlignment`).
public typealias UnitTextAlignment = TextAlignment

/// A maximal run of characters sharing font, size and colour within a segment.
public struct Run: Sendable, Equatable {
    public var text: String
    public var fontName: String
    public var fontSize: Double
    public var color: RawColor
    public var fontWeight: Int
    public var italic: Bool
    public var isEmbedded: Bool
    public var fontID: Int
    /// Index of the owning text object of the run's first character.
    public var textObjectIndex: Int
    /// Every text object the run's characters come from. Producers often split a
    /// run across several objects (e.g. CoreGraphics at ligatures).
    public var objectIndices: [Int]
    /// Baseline offset from the segment's dominant baseline (superscripts > 0).
    public var baselineOffset: Double
    public var minX: Double
    public var maxX: Double
}

/// One visual line of text on a single baseline (a paragraph line or table cell).
public struct LineSegment: Sendable, Equatable {
    public var runs: [Run]
    public var baselineY: Double
    public var bounds: EdgeRect
    /// Dominant (most common) font size on the line.
    public var fontSize: Double

    public var text: String { runs.map(\.text).joined() }
    public var minX: Double { bounds.minX }
    public var maxX: Double { bounds.maxX }
}

public enum UnitKind: Sendable, Equatable {
    case paragraph, heading, tableCell, line
}

/// An editable (or explained-not-editable) unit the user can click.
public struct TextUnit: Sendable, Identifiable, Equatable {
    public var id: Int
    public var kind: UnitKind
    public var lines: [LineSegment]
    public var alignment: TextAlignment
    public var bounds: EdgeRect
    public var editable: Bool
    public var notEditableReason: String?
    /// The single owning text object when all runs share one; nil for multi-object
    /// units (paragraphs, kerned multi-run lines) that need the full planner.
    public var primaryObjectIndex: Int?
    /// The script this unit is written in when its characters aren't its glyphs —
    /// Arabic, Hebrew, Devanagari, Thai and the rest. Editing these goes through
    /// a shaper, and the whole line is rewritten rather than patched.
    public var shapedScript: String?

    public var text: String { lines.map(\.text).joined(separator: "\n") }

    /// The font most of the unit's characters are set in. A paragraph that
    /// opens with a bold heading is still a regular paragraph, and taking the
    /// style from whichever run happens to come first would set all of it bold.
    public var dominantFontName: String? {
        var weightByName: [String: Int] = [:]
        for run in lines.flatMap(\.runs) { weightByName[run.fontName, default: 0] += run.text.count }
        return weightByName.max { $0.value < $1.value }?.key
    }

    /// Whether the unit is set in more than one face. Rewriting it as shaped
    /// text uses one face throughout, so this is worth telling the reader.
    public var hasMixedFonts: Bool {
        Set(lines.flatMap { $0.runs.map(\.fontName) }).count > 1
    }

    /// The text as edited: lines are soft-wrapped, so they're joined with spaces.
    public var flowingText: String { lines.map(\.text).joined(separator: " ") }

    /// Every text object holding the unit's characters.
    public var objectIndices: [Int] {
        Array(Set(lines.flatMap { $0.runs.flatMap(\.objectIndices) })).filter { $0 >= 0 }.sorted()
    }

    /// Whether the single-object fast path applies: one object, one line. Shaped
    /// scripts never take it: their glyphs are chosen for the whole run at once.
    public var supportsSimpleEdit: Bool {
        editable && primaryObjectIndex != nil && lines.count == 1 && shapedScript == nil
    }
}

public struct DetectedImage: Sendable, Identifiable, Equatable {
    public var id: Int
    public var bounds: EdgeRect
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Index in the page's object list (for editing).
    public var objectIndex: Int = -1
}

/// One path object inside a detected shape.
public struct ShapePart: Sendable, Equatable {
    public var objectIndex: Int
    public var bounds: EdgeRect
    public var hasStroke: Bool
    public var hasFill: Bool
    public var lineWidth: Double
    public var fillColor: RawColor?
    public var strokeColor: RawColor?
}

/// A group of touching path objects (a table's rules, a drawn figure).
public struct DetectedShape: Sendable, Identifiable, Equatable {
    public var id: Int
    public var bounds: EdgeRect
    public var hasStroke: Bool
    public var hasFill: Bool
    public var parts: [ShapePart] = []

    public var objectIndices: [Int] { parts.map(\.objectIndex) }
}

/// A form XObject placed on the page (reusable drawing, logo, chart…).
public struct DetectedForm: Sendable, Identifiable, Equatable {
    public var id: Int
    public var bounds: EdgeRect
    public var objectIndex: Int
}

public struct DetectedAnnotation: Sendable, Identifiable, Equatable {
    public var id: Int
    public var subtype: Int
    public var bounds: EdgeRect
}

public struct PageModel: Sendable {
    public var index: Int
    public var width: Double
    public var height: Double
    public var rotation: Int
    public var units: [TextUnit]
    public var images: [DetectedImage]
    public var shapes: [DetectedShape]
    public var annotations: [DetectedAnnotation]
    public var rules: [HorizontalRule]
    public var forms: [DetectedForm] = []
}
