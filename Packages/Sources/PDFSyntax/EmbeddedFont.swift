import Foundation

/// Everything needed to write a font into a PDF as a composite (Identity-H)
/// font: the (subset) program, descriptor metrics in 1/1000 em, and the glyphs
/// the text uses. Built by FontMatch from CoreText; consumed by the splicer.
public struct EmbeddedFontPackage: Sendable, Equatable {
    public var postScriptName: String
    /// TrueType sfnt (glyf) or bare CFF program.
    public var program: Data
    public var isCFF: Bool
    public var flags: Int
    public var bbox: [Int]
    public var italicAngle: Double
    public var ascent: Int
    public var descent: Int
    public var capHeight: Int
    public var stemV: Int
    /// Glyph id → advance width (1/1000 em) for every glyph the text uses.
    public var widths: [UInt16: Int]
    /// Glyph id → unicode scalars it represents (for ToUnicode).
    public var unicode: [UInt16: [UInt32]]

    public init(postScriptName: String, program: Data, isCFF: Bool, flags: Int, bbox: [Int], italicAngle: Double,
                ascent: Int, descent: Int, capHeight: Int, stemV: Int, widths: [UInt16: Int], unicode: [UInt16: [UInt32]]) {
        self.postScriptName = postScriptName
        self.program = program
        self.isCFF = isCFF
        self.flags = flags
        self.bbox = bbox
        self.italicAngle = italicAngle
        self.ascent = ascent
        self.descent = descent
        self.capHeight = capHeight
        self.stemV = stemV
        self.widths = widths
        self.unicode = unicode
    }

    /// Two-byte Identity-H codes for a glyph sequence.
    public static func codes(for glyphs: [UInt16]) -> [UInt8] {
        glyphs.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }
}

/// A font the splicer already wrote into a page: its resource name and the
/// glyphs its subset contains. Later edits that need only those glyphs reuse
/// it instead of embedding another copy.
public struct EmbeddedFontRecord: Sendable, Equatable {
    public var postScriptName: String
    public var resourceName: String
    public var glyphs: Set<UInt16>
    public init(postScriptName: String, resourceName: String, glyphs: Set<UInt16>) {
        self.postScriptName = postScriptName; self.resourceName = resourceName; self.glyphs = glyphs
    }
}

/// Glyphs a shaping engine produced for a piece of text, with where they sit.
/// Scripts such as Arabic, Hebrew, Devanagari and Thai don't draw one glyph per
/// character — letters join and change form, vowel signs move across the
/// consonant they follow, runs read right to left — so text in them can only be
/// written as positioned glyphs. The characters each glyph stands for travel
/// alongside, so the text still extracts and copies as it was typed.
public struct ShapedGlyph: Sendable, Equatable {
    public var glyph: UInt16
    /// Offset along the line from its start, in 1/1000 em.
    public var x: Double
    /// Advance to the next glyph, in 1/1000 em.
    public var advance: Double
    /// Unicode scalars this glyph stands for, in logical order; empty when an
    /// earlier glyph already accounts for them.
    public var characters: [UInt32]
    /// Which of the run's faces draws this glyph (an index into
    /// `ShapedRun.faces`). A run set in one face has every glyph at 0.
    public var face: Int

    public init(glyph: UInt16, x: Double, advance: Double, characters: [UInt32], face: Int = 0) {
        self.glyph = glyph; self.x = x; self.advance = advance; self.characters = characters; self.face = face
    }
}

/// A shaped run together with the font subsets that can draw it. Most runs are
/// set in one face; a line that opens with a bold word and continues in regular
/// has two, and each glyph says which one it belongs to.
public struct ShapedRun: Sendable, Equatable {
    /// The faces in use, in the order glyphs refer to them by index.
    public var faces: [Face]
    /// The first face, for the common single-face run.
    public var package: EmbeddedFontPackage { faces[0].package }

    public struct Face: Sendable, Equatable {
        public var package: EmbeddedFontPackage
        /// Point size relative to the run's nominal size: 1 for the main text,
        /// smaller for a superscript, larger for a lead-in.
        public var sizeScale: Double
        public init(package: EmbeddedFontPackage, sizeScale: Double = 1) {
            self.package = package; self.sizeScale = sizeScale
        }
    }
    /// Glyphs in visual order, left to right.
    public var glyphs: [ShapedGlyph]
    /// Total advance in 1/1000 em.
    public var width: Double
    /// Whether shaping changed the order or the count of what was typed.
    public var reordered: Bool
    /// Whether the run reads right to left.
    public var rightToLeft: Bool
    /// The text the run says, in the order it was typed.
    public var text: String

    /// Where the pen ends after drawing the run, in 1/1000 em. This is the
    /// width that matters to a PDF: glyphs advance by the rounded widths in the
    /// font dictionary, not by the fractional ones the shaper measured, so
    /// anything positioned after the run has to be placed from this number.
    public var penAdvance: Double {
        guard let last = glyphs.last else { return 0 }
        return last.x + advance(of: last)
    }

    /// A glyph's advance in 1/1000 of the run's nominal em: its face's width,
    /// scaled by that face's size.
    public func advance(of glyph: ShapedGlyph) -> Double {
        let face = faces[min(max(glyph.face, 0), faces.count - 1)]
        return Double(face.package.widths[glyph.glyph] ?? 1000) * face.sizeScale
    }

    public init(package: EmbeddedFontPackage, glyphs: [ShapedGlyph], width: Double,
                reordered: Bool, rightToLeft: Bool, text: String) {
        self.faces = [Face(package: package)]; self.glyphs = glyphs; self.width = width
        self.reordered = reordered; self.rightToLeft = rightToLeft; self.text = text
    }

    public init(faces: [Face], glyphs: [ShapedGlyph], width: Double,
                reordered: Bool, rightToLeft: Bool, text: String) {
        precondition(!faces.isEmpty, "a shaped run needs at least one face")
        self.faces = faces; self.glyphs = glyphs; self.width = width
        self.reordered = reordered; self.rightToLeft = rightToLeft; self.text = text
    }
}

/// A font program lifted out of a PDF, with what the splicer needs to know to
/// write codes for it.
public struct ExtractedFont: Sendable {
    public enum Codes: Sendable, Equatable {
        /// Two-byte codes that are glyph ids: anything shaped can be written.
        case identityGlyphIDs
        /// One byte per code through the font's own encoding.
        case simpleEncoding
        /// A CMap we don't model.
        case unsupported
    }
    public var program: Data
    public var codes: Codes
    public var baseFont: String
    public init(program: Data, codes: Codes, baseFont: String) {
        self.program = program; self.codes = codes; self.baseFont = baseFont
    }
}

extension PDFFile {
    /// The embedded font program behind a font resource, if it has one.
    public func extractedFont(_ fontObject: PDFObject) -> ExtractedFont? {
        guard let dict = resolve(fontObject).dictValue else { return nil }
        let baseFont = resolve(dict["BaseFont"] ?? .null).nameValue ?? ""
        var codes: ExtractedFont.Codes = .simpleEncoding
        var descriptorHolder = dict
        if resolve(dict["Subtype"] ?? .null).nameValue == "Type0" {
            codes = resolve(dict["Encoding"] ?? .null).nameValue == "Identity-H" ? .identityGlyphIDs : .unsupported
            guard let descendant = resolve(dict["DescendantFonts"] ?? .null).arrayValue?.first,
                  let d = resolve(descendant).dictValue else { return nil }
            descriptorHolder = d
        }
        guard let descriptor = resolve(descriptorHolder["FontDescriptor"] ?? .null).dictValue else { return nil }
        for key in ["FontFile2", "FontFile3", "FontFile"] {
            guard let stream = descriptor[key], case .stream = resolve(stream), let data = try? decoded(resolve(stream)),
                  !data.isEmpty else { continue }
            return ExtractedFont(program: data, codes: codes, baseFont: baseFont)
        }
        return nil
    }
}

/// Writes font objects into an incremental update.
public enum PDFFontWriter {
    /// Adds a Type0 font (with CIDFont, descriptor, font file and ToUnicode) and
    /// returns the Type0 dictionary's reference. `tag` is the six-letter subset tag.
    public static func addFont(_ font: EmbeddedFontPackage, to update: inout IncrementalUpdate, tag: String) -> ObjectRef {
        let baseFont = "\(tag)+\(font.postScriptName)"

        // Font program.
        var fileDict: [String: PDFObject] = ["Filter": .name("FlateDecode")]
        if font.isCFF {
            fileDict["Subtype"] = .name("CIDFontType0C")
        } else {
            fileDict["Length1"] = .integer(font.program.count)
        }
        let fileRef = update.add(.stream(dict: fileDict, data: Filters.flateEncode(font.program)))

        let descriptor: [String: PDFObject] = [
            "Type": .name("FontDescriptor"),
            "FontName": .name(baseFont),
            "Flags": .integer(font.flags),
            "FontBBox": .array(font.bbox.map { .integer($0) }),
            "ItalicAngle": .real(font.italicAngle),
            "Ascent": .integer(font.ascent),
            "Descent": .integer(font.descent),
            "CapHeight": .integer(font.capHeight),
            "StemV": .integer(font.stemV),
            font.isCFF ? "FontFile3" : "FontFile2": .reference(fileRef),
        ]
        let descriptorRef = update.add(.dictionary(descriptor))

        // W array: [gid [w]] runs for consecutive glyph ids.
        var w: [PDFObject] = []
        let gids = font.widths.keys.sorted()
        var i = 0
        while i < gids.count {
            var j = i
            while j + 1 < gids.count, gids[j + 1] == gids[j] + 1 { j += 1 }
            w.append(.integer(Int(gids[i])))
            w.append(.array(gids[i...j].map { .integer(font.widths[$0] ?? 1000) }))
            i = j + 1
        }
        var cidFont: [String: PDFObject] = [
            "Type": .name("Font"),
            "Subtype": .name(font.isCFF ? "CIDFontType0" : "CIDFontType2"),
            "BaseFont": .name(baseFont),
            "CIDSystemInfo": .dictionary(["Registry": .string(Data("Adobe".utf8)), "Ordering": .string(Data("Identity".utf8)), "Supplement": .integer(0)]),
            "FontDescriptor": .reference(descriptorRef),
            "DW": .integer(1000),
            "W": .array(w),
        ]
        if !font.isCFF { cidFont["CIDToGIDMap"] = .name("Identity") }
        let cidRef = update.add(.dictionary(cidFont))

        let toUnicodeRef = update.add(.stream(dict: ["Filter": .name("FlateDecode")],
                                              data: Filters.flateEncode(Data(toUnicodeCMap(font.unicode).utf8))))
        return update.add(.dictionary([
            "Type": .name("Font"),
            "Subtype": .name("Type0"),
            "BaseFont": .name(baseFont),
            "Encoding": .name("Identity-H"),
            "DescendantFonts": .array([.reference(cidRef)]),
            "ToUnicode": .reference(toUnicodeRef),
        ]))
    }

    /// A ToUnicode CMap mapping 2-byte glyph codes to their text (§9.10.3).
    static func toUnicodeCMap(_ unicode: [UInt16: [UInt32]]) -> String {
        var s = """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <0000> <FFFF>
        endcodespacerange

        """
        let entries = unicode.keys.sorted()
        for chunk in stride(from: 0, to: entries.count, by: 100) {
            let slice = entries[chunk..<min(chunk + 100, entries.count)]
            s += "\(slice.count) beginbfchar\n"
            for gid in slice {
                let utf16 = (unicode[gid] ?? []).flatMap { scalar -> [UInt16] in
                    guard let u = UnicodeScalar(scalar) else { return [] }
                    return Array(String(Character(u)).utf16)
                }
                s += String(format: "<%04X> <", gid) + utf16.map { String(format: "%04X", $0) }.joined() + ">\n"
            }
            s += "endbfchar\n"
        }
        s += "endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
        return s
    }

    /// A deterministic six-letter subset tag derived from the program bytes.
    public static func subsetTag(for data: Data) -> String {
        var h: UInt32 = 2166136261
        for b in data.prefix(4096) { h = (h ^ UInt32(b)) &* 16777619 }
        for b in data.suffix(4096) { h = (h ^ UInt32(b)) &* 16777619 }
        h ^= UInt32(truncatingIfNeeded: data.count)
        var tag = ""
        for _ in 0..<6 { tag.append(Character(UnicodeScalar(65 + UInt8(h % 26)))); h /= 26; if h == 0 { h = 7 } }
        return tag
    }
}
