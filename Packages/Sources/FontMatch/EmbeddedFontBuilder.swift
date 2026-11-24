import CoreText
import Foundation
import PDFSyntax

/// Turns an installed face into an `EmbeddedFontPackage` for a piece of text:
/// glyph ids and advances from CoreText, descriptor metrics in 1/1000 em, and a
/// TrueType program subset to the glyphs used (CFF programs are embedded whole).
public enum EmbeddedFontBuilder {

    /// Glyph ids for `text` in `face`'s program, one per unicode scalar, or nil
    /// when the face lacks a glyph (fallback must be chosen elsewhere).
    public static func glyphs(for text: String, face: EmbeddableFont) -> [UInt16]? {
        return CoreTextLock.withLock {
            let font = CTFontCreateWithName(face.postScriptName as CFString, 1000, nil)
            return glyphs(for: text, font: font)
        }
    }

    static func glyphs(for text: String, font: CTFont) -> [UInt16]? {
        var result: [UInt16] = []
        for scalar in text.unicodeScalars {
            let units = Array(String(Character(scalar)).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            guard CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count), let g = glyphs.first, g != 0 else {
                return nil
            }
            result.append(g)
        }
        return result
    }

    /// Printable ASCII, included in every subset so a later edit that adds a
    /// letter or digit reuses the font already in the file instead of embedding
    /// another copy. A Latin subset costs a few kilobytes; a second copy of the
    /// font costs more, and every further edit would add another.
    private static let commonText = String(String.UnicodeScalarView((0x20...0x7E).compactMap(UnicodeScalar.init)))

    public typealias ShapedRun = PDFSyntax.ShapedRun

    /// Shapes `text` with `face` and builds a font subset containing exactly the
    /// glyphs the shaping produced. This is the path for scripts where a
    /// character is not a glyph: the subset is keyed by glyph id, and the
    /// ToUnicode map runs the other way so the text still extracts and copies.
    ///
    /// Returns nil when the face can't draw the text — CoreText would silently
    /// substitute another font, whose glyph ids would mean nothing in this one.
    public static func shapedRun(for face: EmbeddableFont, text: String) -> ShapedRun? {
        return CoreTextLock.withLock {
            // At size 1000, CoreText's offsets are already 1/1000 em.
            let font = CTFontCreateWithName(face.postScriptName as CFString, 1000, nil)
            guard let shaping = TextShaper.shape(text, font: font), shaping.complete,
                  !shaping.glyphs.isEmpty, !shaping.glyphs.contains(where: { $0.glyph == 0 }) else { return nil }

            var unicode: [UInt16: [UInt32]] = [:]
            for glyph in shaping.glyphs where !glyph.characters.isEmpty && unicode[glyph.glyph] == nil {
                unicode[glyph.glyph] = glyph.characters
            }
            var used = shaping.glyphs.map(\.glyph)
            // Pad with printable ASCII so a later edit can reuse this font.
            for scalar in commonText.unicodeScalars {
                guard unicode.values.allSatisfy({ !$0.contains(scalar.value) }) else { continue }
                guard let extra = glyphs(for: String(Character(scalar)), font: font), let gid = extra.first else { continue }
                if unicode[gid] == nil { unicode[gid] = [scalar.value]; used.append(gid) }
            }
            guard let package = assemble(face: face, font: font, glyphs: used, unicode: unicode) else { return nil }
            return ShapedRun(package: package, glyphs: shaping.glyphs, width: shaping.width,
                             reordered: shaping.reordered, rightToLeft: shaping.rightToLeft, text: text)
        }
    }

    /// Shapes `text` as a paragraph wrapped to `width` (in 1/1000 em) and
    /// builds one font subset covering every line. Returns the lines in reading
    /// order, each ready to be drawn on its own baseline.
    public static func shapedParagraph(for face: EmbeddableFont, text: String, width: Double) -> [ShapedRun]? {
        return CoreTextLock.withLock {
            let font = CTFontCreateWithName(face.postScriptName as CFString, 1000, nil)
            guard let broken = TextShaper.shapeParagraph(text, font: font, width: width) else { return nil }
            guard broken.allSatisfy({ $0.shaping.complete && !$0.shaping.glyphs.contains { g in g.glyph == 0 } }) else { return nil }

            var unicode: [UInt16: [UInt32]] = [:]
            var used: [UInt16] = []
            for line in broken {
                for glyph in line.shaping.glyphs {
                    used.append(glyph.glyph)
                    if !glyph.characters.isEmpty && unicode[glyph.glyph] == nil { unicode[glyph.glyph] = glyph.characters }
                }
            }
            guard !used.isEmpty else { return nil }
            for scalar in commonText.unicodeScalars {
                guard unicode.values.allSatisfy({ !$0.contains(scalar.value) }) else { continue }
                guard let extra = glyphs(for: String(Character(scalar)), font: font), let gid = extra.first else { continue }
                if unicode[gid] == nil { unicode[gid] = [scalar.value]; used.append(gid) }
            }
            guard let package = assemble(face: face, font: font, glyphs: used, unicode: unicode) else { return nil }
            return broken.map { line in
                ShapedRun(package: package, glyphs: line.shaping.glyphs, width: line.shaping.width,
                          reordered: line.shaping.reordered, rightToLeft: line.shaping.rightToLeft, text: line.text)
            }
        }
    }

    /// A face to set part of a run in, and its size relative to the run's.
    public struct StyledFace: Sendable {
        public var face: EmbeddableFont
        public var sizeScale: Double
        public init(face: EmbeddableFont, sizeScale: Double = 1) { self.face = face; self.sizeScale = sizeScale }
    }

    /// Shapes text in which each unicode scalar names one of `faces`, and
    /// builds one font subset per face. With `width` the text is broken into
    /// lines at that many 1/1000 em of the nominal size; without it, it is one
    /// line however long. Every returned line carries the same `faces` list,
    /// in the same order, so the splicer can register each font once.
    ///
    /// Returns nil when a face can't draw its part of the text — CoreText
    /// would substitute another font, whose glyph ids mean nothing in this one.
    public static func shapedLines(faces: [StyledFace], text: String, faceOfScalar: [Int],
                                   width: Double?) -> [ShapedRun]? {
        guard !faces.isEmpty, faceOfScalar.count == text.unicodeScalars.count else { return nil }
        return CoreTextLock.withLock {
            // At size 1000, CoreText's offsets are already 1/1000 em of the
            // nominal size; a face's own size scales its font accordingly.
            let fonts = faces.map { TextShaper.FaceFont(font: CTFontCreateWithName($0.face.postScriptName as CFString, 1000 * $0.sizeScale, nil),
                                                       postScriptName: $0.face.postScriptName) }
            let lines: [(shaping: TextShaper.Shaping, text: String)]
            if let width {
                guard let broken = TextShaper.shapeParagraph(text, faceOfScalar: faceOfScalar, faces: fonts, width: width) else { return nil }
                lines = broken
            } else {
                guard let one = TextShaper.shape(text, faceOfScalar: faceOfScalar, faces: fonts) else { return nil }
                lines = [(one, text)]
            }
            guard lines.allSatisfy({ $0.shaping.complete && !$0.shaping.glyphs.contains { g in g.glyph == 0 } }),
                  !lines.isEmpty else { return nil }

            // One subset per face, covering what that face draws across every
            // line, with its ToUnicode built from the glyphs' own characters.
            var usedByFace = Array(repeating: [UInt16](), count: faces.count)
            var unicodeByFace = Array(repeating: [UInt16: [UInt32]](), count: faces.count)
            for line in lines {
                for glyph in line.shaping.glyphs {
                    let f = min(max(glyph.face, 0), faces.count - 1)
                    usedByFace[f].append(glyph.glyph)
                    if !glyph.characters.isEmpty && unicodeByFace[f][glyph.glyph] == nil { unicodeByFace[f][glyph.glyph] = glyph.characters }
                }
            }
            var packages: [EmbeddedFontPackage] = []
            for (i, styled) in faces.enumerated() {
                // Widths and the subset are built at the face's own 1000 em.
                let font = CTFontCreateWithName(styled.face.postScriptName as CFString, 1000, nil)
                var used = usedByFace[i]
                var unicode = unicodeByFace[i]
                if used.isEmpty {
                    // A face no glyph ended up in still needs a valid package;
                    // give it the space so the font dictionary is well formed.
                    if let space = glyphs(for: " ", font: font)?.first { used = [space]; unicode[space] = [0x20] }
                }
                // Printable ASCII in the main face only, so later edits reuse it.
                if i == 0 {
                    for scalar in commonText.unicodeScalars {
                        guard unicode.values.allSatisfy({ !$0.contains(scalar.value) }) else { continue }
                        guard let extra = glyphs(for: String(Character(scalar)), font: font), let gid = extra.first else { continue }
                        if unicode[gid] == nil { unicode[gid] = [scalar.value]; used.append(gid) }
                    }
                }
                guard let package = assemble(face: styled.face, font: font, glyphs: used, unicode: unicode) else { return nil }
                packages.append(package)
            }
            let runFaces = zip(packages, faces).map { ShapedRun.Face(package: $0, sizeScale: $1.sizeScale) }
            return lines.map { line in
                ShapedRun(faces: runFaces, glyphs: line.shaping.glyphs, width: line.shaping.width,
                          reordered: line.shaping.reordered, rightToLeft: line.shaping.rightToLeft, text: line.text)
            }
        }
    }

    /// Builds the package. `text` is everything the font must draw.
    public static func package(for face: EmbeddableFont, text: String) -> EmbeddedFontPackage? {
        return CoreTextLock.withLock {
            let font = CTFontCreateWithName(face.postScriptName as CFString, 1000, nil)
            guard let gids = glyphs(for: text, font: font) else { return nil }

            var unicode: [UInt16: [UInt32]] = [:]
            for (gid, scalar) in zip(gids, text.unicodeScalars) where unicode[gid] == nil { unicode[gid] = [scalar.value] }
            // Pad with whatever of printable ASCII the face has.
            var padded = gids
            for scalar in commonText.unicodeScalars {
                guard unicode.values.allSatisfy({ !$0.contains(scalar.value) }) else { continue }
                guard let extra = glyphs(for: String(Character(scalar)), font: font), let gid = extra.first else { continue }
                if unicode[gid] == nil { unicode[gid] = [scalar.value]; padded.append(gid) }
            }
            return assemble(face: face, font: font, glyphs: padded, unicode: unicode)
        }
    }

    /// Shared tail of both builders: subset the program to `glyphs` and gather
    /// the descriptor metrics the PDF font dictionary needs.
    /// Call with `CoreTextLock` held.
    static func assemble(face: EmbeddableFont, font: CTFont,
                         glyphs used: [UInt16], unicode: [UInt16: [UInt32]]) -> EmbeddedFontPackage? {
        let unique = Array(Set(used))
        var advances = [CGSize](repeating: .zero, count: unique.count)
        _ = CTFontGetAdvancesForGlyphs(font, .horizontal, unique.map { CGGlyph($0) }, &advances, unique.count)
        var widths: [UInt16: Int] = [:]
        for (gid, adv) in zip(unique, advances) { widths[gid] = Int(adv.width.rounded()) } // size 1000 → 1/1000 em

        let program: Data
        if face.isCFF {
            // Sparse subset (glyph ids kept); the whole program if the CFF is unusual.
            program = CFFSubsetter.subset(face.data, glyphs: Set(used)) ?? face.data
        } else {
            guard let subset = TrueTypeSubsetter.subset(face.data, glyphs: Set(used)) else { return nil }
            program = subset
        }

        let traits = CTFontGetSymbolicTraits(font)
        var flags = 4 // Symbolic: the font's own encoding (Identity) is used
        if traits.contains(.traitMonoSpace) { flags |= 1 }
        if traits.contains(.traitItalic) { flags |= 1 << 6 }
        let box = CTFontGetBoundingBox(font)
        let weight = (CTFontCopyTraits(font) as? [CFString: Any])?[kCTFontWeightTrait] as? Double ?? 0
        let stemV = Int(80 + max(0, weight) * 120) // rough; only hinting aids use it

        return EmbeddedFontPackage(
            postScriptName: face.postScriptName,
            program: program,
            isCFF: face.isCFF,
            flags: flags,
            bbox: [Int(box.minX.rounded()), Int(box.minY.rounded()), Int(box.maxX.rounded()), Int(box.maxY.rounded())],
            italicAngle: CTFontGetSlantAngle(font),
            ascent: Int(CTFontGetAscent(font).rounded()),
            descent: -Int(CTFontGetDescent(font).rounded()),
            capHeight: Int(CTFontGetCapHeight(font).rounded()),
            stemV: stemV,
            widths: widths,
            unicode: unicode)
    }
}
