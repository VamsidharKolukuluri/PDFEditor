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
