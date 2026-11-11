import CoreText
import Foundation

/// Assembles a standalone TrueType `sfnt` (font file `Data`) from an installed
/// font, so it can be embedded into a PDF with PDFium's `FPDFText_LoadFont`.
///
/// Building from `CTFontCopyAvailableTables` / `CTFontCopyTable` works for a face
/// inside a `.ttc` collection (we emit a single-font sfnt), per the brief. Only
/// TrueType-outline fonts (with a `glyf` table) are produced; CFF/OpenType and
/// variable fonts are rejected so PDFium always gets something it can embed.
public enum SfntBuilder {
    private static func tag(_ s: String) -> CTFontTableTag {
        CTFontTableTag(s.utf8.reduce(0) { ($0 << 8) | UInt32($1) })
    }
    private static let glyfTag = tag("glyf")
    private static let cffTag = tag("CFF ")
    /// Variation tables: dropped when embedding a variable font's default instance.
    private static let variationTags: Set<CTFontTableTag> = Set(
        ["fvar", "gvar", "avar", "HVAR", "VVAR", "MVAR", "STAT", "cvar"].map(tag))

    /// Why a face can't be turned into a font program.
    public enum Problem: Error, Equatable, Sendable {
        /// A variable font at a non-default instance (viewers draw the default).
        case variableInstance
        /// Neither TrueType nor CFF outlines (bitmap or unknown).
        case unsupportedOutlines
        case unreadable
    }

    /// Embeddable font program for a PostScript name: a standalone TrueType
    /// `sfnt` for glyf fonts, or the bare `CFF ` table for PostScript-outline
    /// fonts (a valid Type1C / CIDFontType0C program).
    public static func fontProgram(postScriptName: String) -> Result<Data, Problem> {
        return CoreTextLock.withLock {
            let font = CTFontCreateWithName(postScriptName as CFString, 12, nil)

            // CTFontCopyAvailableTables returns a CFArray whose elements are the tag
            // values stored directly as pointers (not CFNumbers), so read them raw.
            guard let tableArray = CTFontCopyAvailableTables(font, CTFontTableOptions(rawValue: 0)) else {
                return .failure(.unreadable)
            }
            var tags: [CTFontTableTag] = []
            for i in 0..<CFArrayGetCount(tableArray) {
                if let raw = CFArrayGetValueAtIndex(tableArray, i) {
                    tags.append(CTFontTableTag(UInt32(truncatingIfNeeded: UInt(bitPattern: raw))))
                }
            }

            if tags.contains(cffTag), !tags.contains(glyfTag) {
                guard let cff = CTFontCopyTable(font, cffTag, CTFontTableOptions(rawValue: 0)) as Data?, cff.count > 4 else {
                    return .failure(.unreadable)
                }
                return .success(cff)
            }
            guard tags.contains(glyfTag) else { return .failure(.unsupportedOutlines) }

            // A variable font draws its default instance in a PDF, so only that
            // instance can be embedded; the variation tables are then dead weight.
            let isVariable = tags.contains(tag("fvar"))
            if isVariable, !isDefaultInstance(font) { return .failure(.variableInstance) }

            var tables: [(tag: CTFontTableTag, data: Data)] = []
            for t in tags where !(isVariable && variationTags.contains(t)) {
                guard let cfData = CTFontCopyTable(font, t, CTFontTableOptions(rawValue: 0)) as Data? else { continue }
                tables.append((t, cfData))
            }
            guard !tables.isEmpty else { return .failure(.unreadable) }
            tables.sort { $0.tag < $1.tag }
            return .success(assemble(tables: tables))
        }
    }

    /// Returns embeddable font bytes for a PostScript name, or nil. See `fontProgram`.
    public static func trueTypeData(postScriptName: String) -> Data? {
        try? fontProgram(postScriptName: postScriptName).get()
    }

    /// Whether a font program is bare CFF (PostScript outlines) rather than an sfnt.
    public static func isCFF(_ data: Data) -> Bool {
        // CFF header: major 1, minor 0, hdrSize (usually 4), offSize 1...4.
        data.count > 4 && data[data.startIndex] == 1 && data[data.startIndex + 1] == 0
            && (1...4).contains(data[data.startIndex + 3])
    }

    /// Whether every variation axis sits at its default value.
    static func isDefaultInstance(_ font: CTFont) -> Bool {
        guard let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]], !axes.isEmpty else { return true }
        let current = (CTFontCopyVariation(font) as? [CFNumber: Any]) ?? [:]
        let opticalSize: UInt32 = 0x6F70_737A // 'opsz': CoreText sets this automatically from the point size
        for axis in axes {
            guard let id = axis[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                  let def = axis[kCTFontVariationAxisDefaultValueKey] as? NSNumber,
                  id.uint32Value != opticalSize else { continue }
            if let value = current[id as CFNumber] as? NSNumber, abs(value.doubleValue - def.doubleValue) > 0.01 {
                return false
            }
        }
        return true
    }

    static func assemble(tables: [(tag: CTFontTableTag, data: Data)]) -> Data {
        let numTables = tables.count
        var output = Data()

        func append32(_ v: UInt32, to data: inout Data) {
            data.append(UInt8((v >> 24) & 0xFF))
            data.append(UInt8((v >> 16) & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
            data.append(UInt8(v & 0xFF))
        }
        func append16(_ v: UInt16, to data: inout Data) {
            data.append(UInt8((v >> 8) & 0xFF))
            data.append(UInt8(v & 0xFF))
        }

        // Offset table.
        let maxPow2 = Int(pow(2.0, floor(log2(Double(numTables)))))
        let searchRange = UInt16(maxPow2 * 16)
        let entrySelector = UInt16(floor(log2(Double(numTables))))
        let rangeShift = UInt16(numTables * 16) &- searchRange

        append32(0x0001_0000, to: &output) // TrueType sfnt version
        append16(UInt16(numTables), to: &output)
        append16(searchRange, to: &output)
        append16(entrySelector, to: &output)
        append16(rangeShift, to: &output)

        let directoryStart = output.count
        let directorySize = numTables * 16
        let tableDataStart = directoryStart + directorySize

        // Compute padded offsets/lengths, build the table-data blob.
        var blob = Data()
        var records: [(tag: CTFontTableTag, checksum: UInt32, offset: UInt32, length: UInt32)] = []
        for table in tables {
            let offset = UInt32(tableDataStart + blob.count)
            let length = UInt32(table.data.count)
            var padded = table.data
            while padded.count % 4 != 0 { padded.append(0) }
            let checksum = tableChecksum(padded)
            records.append((table.tag, checksum, offset, length))
            blob.append(padded)
        }

        // Write the directory.
        for record in records {
            append32(record.tag, to: &output)
            append32(record.checksum, to: &output)
            append32(record.offset, to: &output)
            append32(record.length, to: &output)
        }
        output.append(blob)
        return output
    }

    private static func tableChecksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        var i = data.startIndex
        while i < data.endIndex {
            let b0 = UInt32(data[i])
            let b1 = i + 1 < data.endIndex ? UInt32(data[i + 1]) : 0
            let b2 = i + 2 < data.endIndex ? UInt32(data[i + 2]) : 0
            let b3 = i + 3 < data.endIndex ? UInt32(data[i + 3]) : 0
            let word = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            sum = sum &+ word
            i += 4
        }
        return sum
    }
}
