import CoreText
import Foundation
import PDFSyntax

/// Lays text out with CoreText and reports the glyphs a font actually draws, in
/// the order and at the offsets they appear on the page. This is what makes
/// shaped and reordered scripts — Arabic, Hebrew, the Indic family, Thai —
/// editable at all: the characters a person types are not the glyphs that get
/// written, and the order differs too.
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

    /// Core shaping. Offsets are in whatever units the font's point size implies,
    /// so a font made at size 1000 yields 1/1000 em directly.
    /// Call with `CoreTextLock` held.
    static func shape(_ text: String, font: CTFont) -> Shaping? {
        guard !text.isEmpty else { return Shaping(glyphs: [], width: 0, reordered: false, complete: true, rightToLeft: false) }
        // Ligatures on: the point is to get the forms the script requires.
        let attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTLigatureAttributeName: 1]
        guard let attributed = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary) else { return nil }
        let line = CTLineCreateWithAttributedString(attributed)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return nil }

        let utf16 = Array(text.utf16)
        var entries: [(glyph: UInt16, x: Double, advance: Double, stringIndex: Int)] = []
        var usedFallback = false

        for run in runs {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            // A run whose font isn't the one we asked for means CoreText had to
            // substitute: the face can't draw this text and the caller must pick
            // another, or the glyph ids would belong to a font we don't embed.
            if let attrs = CTRunGetAttributes(run) as? [CFString: Any],
               let runFont = attrs[kCTFontAttributeName] {
                let a = CTFontCopyPostScriptName(font) as String
                let b = CTFontCopyPostScriptName(runFont as! CTFont) as String
                if a != b { usedFallback = true }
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
                entries.append((UInt16(ids[i]), Double(positions[i].x), Double(advances[i].width), indices[i]))
            }
        }
        guard !entries.isEmpty else { return nil }
        if usedFallback { return nil }

        // Which characters each glyph stands for. Glyphs are assigned the run of
        // code units from their own string index up to the next one used, in
        // logical order — so a ligature covers both its letters, and extra
        // glyphs sharing an index (a detached mark) cover nothing.
        let starts = Array(Set(entries.map(\.stringIndex))).sorted()
        var spanEnd: [Int: Int] = [:]
        for (i, start) in starts.enumerated() {
            spanEnd[start] = i + 1 < starts.count ? starts[i + 1] : utf16.count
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
                let slice = Array(utf16[min(entry.stringIndex, utf16.count)..<min(end, utf16.count)])
                characters = Array(String(decoding: slice, as: UTF16.self).unicodeScalars).map(\.value)
            }
            glyphs.append(ShapedGlyph(glyph: entry.glyph, x: entry.x, advance: entry.advance, characters: characters))
        }

        let width = Double(CTLineGetTypographicBounds(line, nil, nil, nil))
        let covered = glyphs.reduce(0) { $0 + $1.characters.count }
        let scalars = text.unicodeScalars.count
        let inOrder = ordered.map(\.offset) == Array(ordered.indices)
        let reordered = !inOrder || glyphs.count != scalars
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
