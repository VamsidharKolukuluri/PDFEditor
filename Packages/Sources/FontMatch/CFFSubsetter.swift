import Foundation

/// Reduces a bare CFF font program to the glyphs a document uses. Glyph ids,
/// charset, encoding, subroutines and Private DICTs are all kept, so the PDF
/// can keep using CID = GID; unused charstrings become a bare `endchar`. Only
/// the CharStrings INDEX shrinks and the DICT offsets that point past it move.
/// Anything unusual (Subrs placed before their Private DICT, CharstringType 1)
/// returns nil and the caller embeds the whole program.
public enum CFFSubsetter {
    private struct Index { var items: [Range<Int>]; var range: Range<Int> }
    private struct DictEntry { var op: Int; var operands: [Double] }

    public static func subset(_ data: Data, glyphs: Set<UInt16>) -> Data? {
        let b = [UInt8](data)
        guard b.count > 4, b[0] == 1 else { return nil }
        let hdrSize = Int(b[2])
        guard let nameIndex = readIndex(b, at: hdrSize),
              let topIndex = readIndex(b, at: nameIndex.range.upperBound), topIndex.items.count == 1,
              let stringIndex = readIndex(b, at: topIndex.range.upperBound),
              let gsubrIndex = readIndex(b, at: stringIndex.range.upperBound) else { return nil }
        var top = parseDict(b, topIndex.items[0])
        guard let charStringsOffset = top.first(where: { $0.op == 17 })?.operands.first.map(Int.init),
              let charStrings = readIndex(b, at: charStringsOffset) else { return nil }
        if let type = top.first(where: { $0.op == 1206 })?.operands.first, type != 2 { return nil }
        let isCID = top.contains { $0.op == 1230 }

        // Blocks to carry over verbatim, keyed by the operator that points at them.
        func block(_ start: Int, _ end: Int) -> [UInt8]? { start >= 0 && end <= b.count && start <= end ? Array(b[start..<end]) : nil }
        var charsetBlock: [UInt8]? = nil, encodingBlock: [UInt8]? = nil, fdSelectBlock: [UInt8]? = nil
        let numGlyphs = charStrings.items.count
        if let off = top.first(where: { $0.op == 15 })?.operands.first.map(Int.init), off > 2 {
            guard let end = charsetEnd(b, at: off, numGlyphs: numGlyphs), let blk = block(off, end) else { return nil }
            charsetBlock = blk
        }
        if let off = top.first(where: { $0.op == 16 })?.operands.first.map(Int.init), off > 1 {
            guard let end = encodingEnd(b, at: off), let blk = block(off, end) else { return nil }
            encodingBlock = blk
        }
        if isCID, let off = top.first(where: { $0.op == 1237 })?.operands.first.map(Int.init) {
            guard let end = fdSelectEnd(b, at: off, numGlyphs: numGlyphs), let blk = block(off, end) else { return nil }
            fdSelectBlock = blk
        }
        // Private DICT (+ local Subrs) blocks: top-level and per Font DICT.
        func privateBlock(_ entry: DictEntry) -> [UInt8]? {
            guard entry.operands.count == 2 else { return nil }
            let size = Int(entry.operands[0]), offset = Int(entry.operands[1])
            guard let priv = block(offset, offset + size) else { return nil }
            var end = offset + size
            if let subrs = parseDict(priv, 0..<priv.count).first(where: { $0.op == 19 })?.operands.first.map(Int.init) {
                guard subrs >= size, let idx = readIndex(b, at: offset + subrs) else { return nil } // Subrs must follow the DICT
                end = max(end, idx.range.upperBound)
            }
            return block(offset, end)
        }
        var topPrivate: [UInt8]? = nil
        if let entry = top.first(where: { $0.op == 18 }) { guard let blk = privateBlock(entry) else { return nil }; topPrivate = blk }
        var fontDicts: [[DictEntry]] = [], fontPrivates: [[UInt8]] = []
        if isCID {
            guard let off = top.first(where: { $0.op == 1236 })?.operands.first.map(Int.init), let fdArray = readIndex(b, at: off) else { return nil }
            for item in fdArray.items {
                let dict = parseDict(b, item)
                guard let entry = dict.first(where: { $0.op == 18 }), let blk = privateBlock(entry) else { return nil }
                fontDicts.append(dict)
                fontPrivates.append(blk)
            }
        }

        // New CharStrings: keep used glyphs (and .notdef), blank the rest.
        var newCharStrings: [[UInt8]] = []
        for gid in 0..<numGlyphs {
            if gid == 0 || glyphs.contains(UInt16(gid)) { newCharStrings.append(Array(b[charStrings.items[gid]])) } else { newCharStrings.append([0x0E]) }
        }
        let charStringsIndex = buildIndex(newCharStrings)

        // Lay out: header, Name, Top DICT (placeholder size), Strings, GSubrs, then blocks.
        // Offsets in DICTs are written as 5-byte integers so sizes don't change between passes.
        let prefix = Array(b[0..<hdrSize]) + Array(b[nameIndex.range])
        let strings = Array(b[stringIndex.range]), gsubrs = Array(b[gsubrIndex.range])
        func layout(topDict: [UInt8], fontDictBytes: [[UInt8]]) -> (offsets: [Int: Int], fdOffsets: [Int], fdArray: [UInt8], total: [UInt8]) {
            var out = prefix + buildIndex([topDict]) + strings + gsubrs
            var offsets: [Int: Int] = [:]
            if let c = charsetBlock { offsets[15] = out.count; out += c }
            if let e = encodingBlock { offsets[16] = out.count; out += e }
            if let f = fdSelectBlock { offsets[1237] = out.count; out += f }
            offsets[17] = out.count; out += charStringsIndex
            var fdOffsets: [Int] = []
            var fdArrayBytes: [UInt8] = []
            if isCID {
                // Font DICTs need their Private offsets, which come after the FDArray itself.
                let fdArrayStart = out.count
                let fdArraySize = buildIndex(fontDictBytes).count
                var cursor = fdArrayStart + fdArraySize
                for blk in fontPrivates { fdOffsets.append(cursor); cursor += blk.count }
                offsets[1236] = fdArrayStart
                fdArrayBytes = buildIndex(fontDictBytes)
                out += fdArrayBytes
                for blk in fontPrivates { out += blk }
            }
            if let p = topPrivate { offsets[18] = out.count; out += p }
            return (offsets, fdOffsets, fdArrayBytes, out)
        }
        // Pass 1 with zero offsets to fix sizes, pass 2 with real offsets.
        var offsets: [Int: Int] = [:]
        var fdOffsets = [Int](repeating: 0, count: fontDicts.count)
        var result: [UInt8] = []
        for _ in 0..<3 {
            top = top.map { entry in
                var e = entry
                switch e.op {
                case 15, 16, 17, 1236, 1237: if let o = offsets[e.op] { e.operands = [Double(o)] }
                case 18: if let o = offsets[18] { e.operands = [e.operands[0], Double(o)] }
                default: break
                }
                return e
            }
            let fdBytes = fontDicts.enumerated().map { i, dict in
                encodeDict(dict.map { entry in
                    var e = entry
                    if e.op == 18 { e.operands = [e.operands[0], Double(fdOffsets[i])] }
                    return e
                })
            }
            let l = layout(topDict: encodeDict(top), fontDictBytes: fdBytes)
            offsets = l.offsets
            fdOffsets = l.fdOffsets
            result = l.total
        }
        return Data(result)
    }

    // MARK: - INDEX

    private static func readIndex(_ b: [UInt8], at start: Int) -> Index? {
        guard start + 2 <= b.count else { return nil }
        let count = Int(b[start]) << 8 | Int(b[start + 1])
        if count == 0 { return Index(items: [], range: start..<start + 2) }
        guard start + 3 <= b.count else { return nil }
        let offSize = Int(b[start + 2])
        guard (1...4).contains(offSize) else { return nil }
        let offsetArray = start + 3
        func offset(_ i: Int) -> Int? {
            let p = offsetArray + i * offSize
            guard p + offSize <= b.count else { return nil }
            var v = 0
            for k in 0..<offSize { v = v << 8 | Int(b[p + k]) }
            return v
        }
        let dataStart = offsetArray + (count + 1) * offSize - 1
        var items: [Range<Int>] = []
        for i in 0..<count {
            guard let a = offset(i), let z = offset(i + 1), a <= z, dataStart + z <= b.count else { return nil }
            items.append((dataStart + a)..<(dataStart + z))
        }
        guard let last = offset(count) else { return nil }
        return Index(items: items, range: start..<(dataStart + last))
    }

    private static func buildIndex(_ items: [[UInt8]]) -> [UInt8] {
        guard !items.isEmpty else { return [0, 0] }
        let total = items.reduce(1) { $0 + $1.count }
        let offSize = total <= 0xFF ? 1 : (total <= 0xFFFF ? 2 : (total <= 0xFF_FFFF ? 3 : 4))
        var out: [UInt8] = [UInt8(items.count >> 8), UInt8(items.count & 0xFF), UInt8(offSize)]
        var offset = 1
        func append(_ v: Int) { for k in stride(from: offSize - 1, through: 0, by: -1) { out.append(UInt8((v >> (8 * k)) & 0xFF)) } }
        append(offset)
        for item in items { offset += item.count; append(offset) }
        for item in items { out += item }
        return out
    }

    // MARK: - DICT

    private static func parseDict(_ b: [UInt8], _ range: Range<Int>) -> [DictEntry] {
        var entries: [DictEntry] = []
        var operands: [Double] = []
        var p = range.lowerBound
        while p < range.upperBound {
            let b0 = Int(b[p])
            switch b0 {
            case 0...21:
                var op = b0
                p += 1
                if b0 == 12, p < range.upperBound { op = 1200 + Int(b[p]); p += 1 }
                entries.append(DictEntry(op: op, operands: operands))
                operands = []
            case 28: guard p + 2 < b.count else { return entries }; operands.append(Double(Int16(bitPattern: UInt16(b[p + 1]) << 8 | UInt16(b[p + 2])))); p += 3
            case 29: guard p + 4 < b.count else { return entries }
                operands.append(Double(Int32(bitPattern: UInt32(b[p + 1]) << 24 | UInt32(b[p + 2]) << 16 | UInt32(b[p + 3]) << 8 | UInt32(b[p + 4])))); p += 5
            case 30: // real: nibbles until 0xF
                var s = ""
                p += 1
                scan: while p < b.count {
                    for nib in [b[p] >> 4, b[p] & 0xF] {
                        switch nib {
                        case 0...9: s += String(nib)
                        case 0xA: s += "."
                        case 0xB: s += "E"
                        case 0xC: s += "E-"
                        case 0xE: s += "-"
                        case 0xF: p += 1; break scan
                        default: break
                        }
                    }
                    p += 1
                }
                operands.append(Double(s) ?? 0)
            case 32...246: operands.append(Double(b0 - 139)); p += 1
            case 247...250: guard p + 1 < b.count else { return entries }; operands.append(Double((b0 - 247) * 256 + Int(b[p + 1]) + 108)); p += 2
            case 251...254: guard p + 1 < b.count else { return entries }; operands.append(Double(-(b0 - 251) * 256 - Int(b[p + 1]) - 108)); p += 2
            default: p += 1
            }
        }
        return entries
    }

    /// Encodes a DICT; offset-bearing operands are written as 5-byte integers.
    private static func encodeDict(_ entries: [DictEntry]) -> [UInt8] {
        var out: [UInt8] = []
        for e in entries {
            for (i, v) in e.operands.enumerated() {
                let isOffset = [15, 16, 17, 1236, 1237].contains(e.op) || (e.op == 18 && i == 1)
                if isOffset || v != v.rounded() {
                    if v != v.rounded() { out += encodeReal(v) } else { let n = Int32(v); out += [29, UInt8(truncatingIfNeeded: n >> 24), UInt8(truncatingIfNeeded: n >> 16), UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)] }
                } else {
                    let n = Int(v)
                    if n >= -107, n <= 107 { out.append(UInt8(n + 139)) }
                    else if n >= 108, n <= 1131 { let m = n - 108; out += [UInt8(247 + m / 256), UInt8(m % 256)] }
                    else if n >= -1131, n <= -108 { let m = -n - 108; out += [UInt8(251 + m / 256), UInt8(m % 256)] }
                    else if n >= -32768, n <= 32767 { out += [28, UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)] }
                    else { let q = Int32(n); out += [29, UInt8(truncatingIfNeeded: q >> 24), UInt8(truncatingIfNeeded: q >> 16), UInt8(truncatingIfNeeded: q >> 8), UInt8(truncatingIfNeeded: q)] }
                }
            }
            if e.op >= 1200 { out += [12, UInt8(e.op - 1200)] } else { out.append(UInt8(e.op)) }
        }
        return out
    }

    private static func encodeReal(_ v: Double) -> [UInt8] {
        var nibbles: [UInt8] = []
        for ch in String(v) {
            switch ch {
            case "0"..."9": nibbles.append(UInt8(String(ch))!)
            case ".": nibbles.append(0xA)
            case "e", "E": nibbles.append(0xB)
            case "-": nibbles.append(nibbles.last == 0xB ? 0xC : 0xE)
            default: break
            }
        }
        if nibbles.contains(0xB), let i = nibbles.lastIndex(of: 0xB), i + 1 < nibbles.count, nibbles[i + 1] == 0xC { nibbles.remove(at: i) } // "E-" was split
        nibbles.append(0xF)
        if nibbles.count % 2 == 1 { nibbles.append(0xF) }
        var out: [UInt8] = [30]
        for i in stride(from: 0, to: nibbles.count, by: 2) { out.append(nibbles[i] << 4 | nibbles[i + 1]) }
        return out
    }

    // MARK: - Table extents

    private static func charsetEnd(_ b: [UInt8], at start: Int, numGlyphs: Int) -> Int? {
        guard start < b.count else { return nil }
        var p = start + 1
        var covered = 1
        switch b[start] {
        case 0: return start + 1 + (numGlyphs - 1) * 2
        case 1, 2:
            let nLeftSize = b[start] == 1 ? 1 : 2
            while covered < numGlyphs {
                guard p + 2 + nLeftSize <= b.count else { return nil }
                let nLeft = nLeftSize == 1 ? Int(b[p + 2]) : Int(b[p + 2]) << 8 | Int(b[p + 3])
                covered += nLeft + 1
                p += 2 + nLeftSize
            }
            return p
        default: return nil
        }
    }

    private static func encodingEnd(_ b: [UInt8], at start: Int) -> Int? {
        guard start + 1 < b.count else { return nil }
        let format = b[start]
        var p = start + 1
        switch format & 0x7F {
        case 0: let n = Int(b[p]); p += 1 + n
        case 1: let n = Int(b[p]); p += 1 + n * 2
        default: return nil
        }
        if format & 0x80 != 0 { guard p < b.count else { return nil }; let n = Int(b[p]); p += 1 + n * 3 }
        return p <= b.count ? p : nil
    }

    private static func fdSelectEnd(_ b: [UInt8], at start: Int, numGlyphs: Int) -> Int? {
        guard start < b.count else { return nil }
        switch b[start] {
        case 0: return start + 1 + numGlyphs
        case 3:
            guard start + 3 <= b.count else { return nil }
            let n = Int(b[start + 1]) << 8 | Int(b[start + 2])
            return start + 3 + n * 3 + 2
        default: return nil
        }
    }
}
