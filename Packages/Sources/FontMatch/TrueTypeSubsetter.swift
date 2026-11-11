import CoreText
import Foundation

/// Reduces a TrueType sfnt to the glyphs a document uses. Glyph ids are kept
/// (dropped glyphs become empty), so the PDF can use `/CIDToGIDMap /Identity`
/// and the font's own metrics stay valid. Composite glyphs pull in their
/// components. Only the tables a PDF viewer needs are kept (no hinting).
public enum TrueTypeSubsetter {
    private struct Table { let tag: UInt32; let offset: Int; let length: Int }

    static func tag(_ s: String) -> UInt32 { s.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }

    /// Returns the subset sfnt, or nil if the font isn't a parsable glyf font.
    public static func subset(_ data: Data, glyphs: Set<UInt16>) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 12 else { return nil }
        func u16(_ o: Int) -> Int { o + 1 < bytes.count ? Int(bytes[o]) << 8 | Int(bytes[o + 1]) : 0 }
        func u32(_ o: Int) -> Int { o + 3 < bytes.count ? Int(bytes[o]) << 24 | Int(bytes[o + 1]) << 16 | Int(bytes[o + 2]) << 8 | Int(bytes[o + 3]) : 0 }
        func i16(_ o: Int) -> Int { let v = u16(o); return v >= 0x8000 ? v - 0x10000 : v }

        let numTables = u16(4)
        var tables: [UInt32: Table] = [:]
        for i in 0..<numTables {
            let rec = 12 + i * 16
            let t = Table(tag: UInt32(u32(rec)), offset: u32(rec + 8), length: u32(rec + 12))
            guard t.offset + t.length <= bytes.count else { continue }
            tables[t.tag] = t
        }
        guard let head = tables[tag("head")], let maxp = tables[tag("maxp")],
              let loca = tables[tag("loca")], let glyf = tables[tag("glyf")] else { return nil }

        let numGlyphs = u16(maxp.offset + 4)
        let longLoca = i16(head.offset + 50) != 0
        func locaEntry(_ i: Int) -> Int {
            longLoca ? u32(loca.offset + i * 4) : u16(loca.offset + i * 2) * 2
        }
        guard loca.length >= (numGlyphs + 1) * (longLoca ? 4 : 2) else { return nil }

        // Closure over composite components.
        var keep = Set<Int>(glyphs.map(Int.init).filter { $0 < numGlyphs })
        keep.insert(0) // .notdef
        var queue = Array(keep)
        while let g = queue.popLast() {
            let start = glyf.offset + locaEntry(g), end = glyf.offset + locaEntry(g + 1)
            guard end - start >= 10, i16(start) < 0 else { continue } // simple glyph or empty
            var p = start + 10
            while true {
                let flags = u16(p), component = u16(p + 2)
                p += 4
                p += (flags & 0x0001) != 0 ? 4 : 2          // ARG_1_AND_2_ARE_WORDS
                if flags & 0x0008 != 0 { p += 2 }           // WE_HAVE_A_SCALE
                else if flags & 0x0040 != 0 { p += 4 }      // WE_HAVE_AN_X_AND_Y_SCALE
                else if flags & 0x0080 != 0 { p += 8 }      // WE_HAVE_A_TWO_BY_TWO
                if !keep.contains(component) { keep.insert(component); queue.append(component) }
                if flags & 0x0020 == 0 { break }            // MORE_COMPONENTS
            }
        }

        // New glyf + long loca.
        var newGlyf = Data()
        var newLoca = Data()
        func append32(_ v: Int, to d: inout Data) {
            d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF)); d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }
        for g in 0..<numGlyphs {
            append32(newGlyf.count, to: &newLoca)
            guard keep.contains(g) else { continue }
            let start = glyf.offset + locaEntry(g), end = glyf.offset + locaEntry(g + 1)
            guard end > start, end <= bytes.count else { continue }
            newGlyf.append(contentsOf: bytes[start..<end])
            while newGlyf.count % 4 != 0 { newGlyf.append(0) }
        }
        append32(newGlyf.count, to: &newLoca)

        var newHead = Data(bytes[head.offset..<head.offset + head.length])
        if newHead.count > 51 {
            newHead[50] = 0; newHead[51] = 1 // indexToLocFormat = long
            for i in 8..<12 { newHead[i] = 0 } // checkSumAdjustment, recomputed by assemble callers if needed
        }

        var out: [(tag: CTFontTableTag, data: Data)] = [
            (tag("head"), newHead), (tag("loca"), newLoca), (tag("glyf"), newGlyf),
        ]
        // No cvt/fpgm/prep: PDF viewers rasterise unhinted, and the hinting
        // programs are typically most of a subset's bytes.
        for name in ["hhea", "hmtx", "maxp", "post"] {
            if let t = tables[tag(name)] { out.append((t.tag, Data(bytes[t.offset..<t.offset + t.length]))) }
        }
        out.sort { $0.tag < $1.tag }
        return SfntBuilder.assemble(tables: out)
    }
}
