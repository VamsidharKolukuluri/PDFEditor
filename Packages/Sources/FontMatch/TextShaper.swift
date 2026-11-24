import CoreText
import Foundation
import PDFSyntax

/// Lays text out with CoreText and reports the glyphs a font actually draws, in
/// the order and at the offsets they appear on the page. This is what makes
/// shaped and reordered scripts — Arabic, Hebrew, the Indic family, Thai —
/// editable at all: the characters a person types are not the glyphs that get
/// written, and the order differs too.
///
/// Text may be set in several faces at once — a bold lead-in, an italic
/// phrase — by giving each character a face index. CoreText lays the mixed
/// run out as one line, so a face change inside a word still joins correctly,
/// and every glyph comes back saying which face drew it.
public enum TextShaper {

    public typealias ShapedGlyph = PDFSyntax.ShapedGlyph

    public struct Shaping: Sendable, Equatable {
        public var glyphs: [ShapedGlyph]
        /// Total advance of the line, in the shaping font's units.
        public var width: Double
        /// Whether shaping changed the text: fewer glyphs than characters, a
        /// different order, or substituted forms. True for every complex script.
        public var reordered: Bool
        /// Whether every character in the input is accounted for by some glyph.
        public var complete: Bool
        /// Whether the line reads right to left, taken from how CoreText itself
        /// laid the characters out rather than from guessing at the script.
        public var rightToLeft: Bool
    }

    /// A face to shape with: the font, and which index glyphs report for it.
    struct FaceFont {
        var font: CTFont
        var postScriptName: String
    }

    /// The attribute carrying a character's face index through CoreText.
    private static let faceAttributeName = "PDFEditorFace"
    private static var faceAttribute: CFString { faceAttributeName as CFString }

    // MARK: Single face

    /// Shapes `text` with a font program — an sfnt or bare CFF lifted out of a
    /// PDF, or an installed face. Returns nil when the data isn't a usable font.
    /// Offsets come back in text-space units at size 1.
    public static func shape(_ text: String, programData: Data) -> Shaping? {
        CoreTextLock.withLock {
            guard let descriptor = CTFontManagerCreateFontDescriptorFromData(programData as CFData) else { return nil }
            return shape(text, font: CTFontCreateWithFontDescriptor(descriptor, 1, nil))
        }
    }

    /// Shapes with an installed face, at size 1.
    public static func shape(_ text: String, postScriptName: String) -> Shaping? {
        CoreTextLock.withLock { shape(text, font: CTFontCreateWithName(postScriptName as CFString, 1, nil)) }
    }

    /// Core single-face shaping. Offsets are in whatever units the font's point
    /// size implies, so a font made at size 1000 yields 1/1000 em directly.
    /// Call with `CoreTextLock` held.
    static func shape(_ text: String, font: CTFont) -> Shaping? {
        let faces = [FaceFont(font: font, postScriptName: CTFontCopyPostScriptName(font) as String)]
        return shape(text, faceOfScalar: Array(repeating: 0, count: text.unicodeScalars.count), faces: faces)
    }

    /// Breaks `text` into lines no wider than `width` and shapes each one.
    /// Call with `CoreTextLock` held.
    static func shapeParagraph(_ text: String, font: CTFont, width: Double) -> [(shaping: Shaping, text: String)]? {
        let faces = [FaceFont(font: font, postScriptName: CTFontCopyPostScriptName(font) as String)]
        return shapeParagraph(text, faceOfScalar: Array(repeating: 0, count: text.unicodeScalars.count), faces: faces, width: width)
    }

    // MARK: Several faces

    /// Shapes one line of text in which each unicode scalar names its face.
    /// Call with `CoreTextLock` held.
    static func shape(_ text: String, faceOfScalar: [Int], faces: [FaceFont]) -> Shaping? {
        guard !text.isEmpty else { return Shaping(glyphs: [], width: 0, reordered: false, complete: true, rightToLeft: false) }
        guard let attributed = attributedString(text, faceOfScalar: faceOfScalar, faces: faces) else { return nil }
        let line = CTLineCreateWithAttributedString(attributed)
        let utf16 = Array(text.utf16)
        return shape(line: line, utf16: utf16, range: 0..<utf16.count, faces: faces)
    }

    /// Breaks the text into lines no wider than `width` and shapes each one.
    ///
    /// The breaking is CoreText's, not ours, because knowing where a line may
    /// break is a property of the language: Thai and Khmer are written without
    /// spaces and need a dictionary to break at all, Arabic has its own rules
    /// about which letters may be parted, and a wrong break is a visible error
    /// rather than a small infelicity.
    ///
    /// `width` is in the same units as the fonts' point sizes. Call with
    /// `CoreTextLock` held.
    static func shapeParagraph(_ text: String, faceOfScalar: [Int], faces: [FaceFont],
                               width: Double) -> [(shaping: Shaping, text: String)]? {
        guard !text.isEmpty, width > 0 else { return nil }
        guard let attributed = attributedString(text, faceOfScalar: faceOfScalar, faces: faces) else { return nil }
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let utf16 = Array(text.utf16)
        var lines: [(Shaping, String)] = []
        var start = 0
        while start < utf16.count {
            var count = CTTypesetterSuggestLineBreak(typesetter, start, width)
            // A single word wider than the column still has to go somewhere.
            if count <= 0 { count = utf16.count - start }
            let end = min(start + count, utf16.count)
            // Trailing spaces and the break character itself belong to the
            // break, not to the line's glyphs.
            var trimmedEnd = end
            while trimmedEnd > start, let scalar = UnicodeScalar(utf16[trimmedEnd - 1]),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) { trimmedEnd -= 1 }
            if trimmedEnd > start {
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: trimmedEnd - start))
                guard let shaping = shape(line: line, utf16: utf16, range: start..<trimmedEnd, faces: faces) else { return nil }
                lines.append((shaping, String(decoding: utf16[start..<trimmedEnd], as: UTF16.self)))
            }
            start = end
            if lines.count > 4096 { return nil }   // runaway guard
        }
        return lines.isEmpty ? nil : lines
    }

    // MARK: Internals

    /// The attributed string CoreText shapes: one font attribute per face run,
    /// plus the face index so each glyph can say where it came from.
    private static func attributedString(_ text: String, faceOfScalar: [Int], faces: [FaceFont]) -> CFAttributedString? {
        let scalars = Array(text.unicodeScalars)
        guard faceOfScalar.count == scalars.count, !faces.isEmpty else { return nil }
        guard let result = CFAttributedStringCreateMutable(nil, 0) else { return nil }
        CFAttributedStringReplaceString(result, CFRange(location: 0, length: 0), text as CFString)
        CFAttributedStringBeginEditing(result)
        var unitStart = 0
        var runStart = 0
        var runFace = faceOfScalar.first ?? 0
        var unitOfScalarStart = 0
        func apply(_ face: Int, from: Int, to: Int) {
            let clamped = min(max(face, 0), faces.count - 1)
            let range = CFRange(location: from, length: to - from)
            CFAttributedStringSetAttribute(result, range, kCTFontAttributeName, faces[clamped].font)
            CFAttributedStringSetAttribute(result, range, kCTLigatureAttributeName, 1 as CFNumber)
            CFAttributedStringSetAttribute(result, range, faceAttribute, clamped as CFNumber)
        }
        for (i, scalar) in scalars.enumerated() {
            if faceOfScalar[i] != runFace {
                apply(runFace, from: runStart, to: unitStart)
                runStart = unitStart
                runFace = faceOfScalar[i]
            }
            unitStart += scalar.utf16.count
            unitOfScalarStart = unitStart
        }
        apply(runFace, from: runStart, to: unitOfScalarStart)
        CFAttributedStringEndEditing(result)
        return result
    }

    /// Reads the glyphs off a laid-out line. `range` is the line's slice of
    /// `utf16`; string indices CoreText reports are absolute.
    private static func shape(line: CTLine, utf16: [UInt16], range: Range<Int>, faces: [FaceFont]) -> Shaping? {
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return nil }
        var entries: [(glyph: UInt16, x: Double, advance: Double, stringIndex: Int, face: Int)] = []

        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attrs = CTRunGetAttributes(run) as? [CFString: Any] ?? [:]
            let face = (attrs[faceAttribute] as? NSNumber)?.intValue ?? 0
            // A run whose font isn't the one asked for means CoreText had to
            // substitute: the face can't draw this text and the caller must
            // pick another, or the glyph ids would belong to a font not embedded.
            if let runFont = attrs[kCTFontAttributeName] {
                let name = CTFontCopyPostScriptName(runFont as! CTFont) as String
                let wanted = faces[min(max(face, 0), faces.count - 1)].postScriptName
                if name != wanted { return nil }
            }
            var ids = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            let whole = CFRange(location: 0, length: count)
            CTRunGetGlyphs(run, whole, &ids)
            CTRunGetPositions(run, whole, &positions)
            CTRunGetAdvances(run, whole, &advances)
            CTRunGetStringIndices(run, whole, &indices)
            for i in 0..<count {
                entries.append((UInt16(ids[i]), Double(positions[i].x), Double(advances[i].width), indices[i], face))
            }
        }
        guard !entries.isEmpty else { return nil }

        // Which characters each glyph stands for. Glyphs are assigned the run of
        // code units from their own string index up to the next one used, in
        // logical order — so a ligature covers both its letters, and extra
        // glyphs sharing an index (a detached mark) cover nothing.
        let starts = Array(Set(entries.map(\.stringIndex))).sorted()
        var spanEnd: [Int: Int] = [:]
        for (i, start) in starts.enumerated() {
            spanEnd[start] = i + 1 < starts.count ? starts[i + 1] : range.upperBound
        }
        var claimed = Set<Int>()

        // Visual order, left to right, is the order the operators must be in.
        let ordered = entries.enumerated().sorted {
            $0.element.x != $1.element.x ? $0.element.x < $1.element.x : $0.offset < $1.offset
        }
        var glyphs: [ShapedGlyph] = []
        glyphs.reserveCapacity(ordered.count)
        for (_, entry) in ordered {
            var characters: [UInt32] = []
            if !claimed.contains(entry.stringIndex), let end = spanEnd[entry.stringIndex] {
                claimed.insert(entry.stringIndex)
                let lo = min(max(entry.stringIndex, range.lowerBound), range.upperBound)
                let hi = min(max(end, lo), range.upperBound)
                characters = Array(String(decoding: utf16[lo..<hi], as: UTF16.self).unicodeScalars).map(\.value)
            }
            glyphs.append(ShapedGlyph(glyph: entry.glyph, x: entry.x, advance: entry.advance,
                                      characters: characters, face: entry.face))
        }

        let width = Double(CTLineGetTypographicBounds(line, nil, nil, nil))
        let covered = glyphs.reduce(0) { $0 + $1.characters.count }
        let scalars = String(decoding: utf16[range], as: UTF16.self).unicodeScalars.count
        // Reordering means the glyphs don't sit in the order the characters
        // were typed. The test is the string indices read along the line, not
        // the order CoreText happened to hand the glyphs back in: a shaper may
        // emit them already arranged, and the Devanagari short-i still moved.
        let indices = ordered.map(\.element.stringIndex)
        let monotonic = zip(indices, indices.dropFirst()).allSatisfy { $0 <= $1 }
        let reordered = !monotonic || glyphs.count != scalars
        // Direction: walk the glyphs left to right and see which way the string
        // indices run. CoreText has already done the bidi work; read it off.
        var forwards = 0, backwards = 0
        for (a, b) in zip(ordered, ordered.dropFirst()) {
            if b.element.stringIndex > a.element.stringIndex { forwards += 1 }
            else if b.element.stringIndex < a.element.stringIndex { backwards += 1 }
        }
        return Shaping(glyphs: glyphs, width: width, reordered: reordered,
                       complete: covered == scalars, rightToLeft: backwards > forwards)
    }
}
