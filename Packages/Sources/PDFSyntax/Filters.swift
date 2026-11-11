import Compression
import Foundation

/// Stream filters (§7.4). Flate is what matters for content streams and xref
/// streams; the ASCII and run-length filters are cheap to support.
public enum Filters {
    /// Decodes `data` through the filter chain described by a stream dictionary.
    /// Image-only filters (DCT, JPX, CCITT, JBIG2) are left encoded: the caller
    /// sees `unsupportedFilter`.
    public static func decode(_ data: Data, dict: [String: PDFObject], resolve: (PDFObject) -> PDFObject) throws -> Data {
        let filterObj = resolve(dict["Filter"] ?? dict["F"].flatMap { $0.nameValue != nil ? $0 : nil } ?? .null)
        var names: [String] = []
        switch filterObj {
        case .name(let n): names = [n]
        case .array(let a): names = a.compactMap { resolve($0).nameValue }
        default: break
        }
        let parmsObj = resolve(dict["DecodeParms"] ?? dict["DP"] ?? .null)
        var parms: [[String: PDFObject]?] = []
        switch parmsObj {
        case .dictionary(let d): parms = [d]
        case .array(let a): parms = a.map { resolve($0).dictValue }
        default: break
        }
        var out = data
        for (i, name) in names.enumerated() {
            let p = i < parms.count ? parms[i] : nil
            switch name {
            case "FlateDecode", "Fl":
                out = try flateDecode(out)
                out = try applyPredictor(out, parms: p, resolve: resolve)
            case "LZWDecode", "LZW":
                let early = (p?["EarlyChange"]).flatMap(resolve)?.intValue ?? 1
                out = try LZW.decode(out, earlyChange: early != 0)
                out = try applyPredictor(out, parms: p, resolve: resolve)
            case "ASCIIHexDecode", "AHx":
                out = asciiHexDecode(out)
            case "ASCII85Decode", "A85":
                out = ascii85Decode(out)
            case "RunLengthDecode", "RL":
                out = runLengthDecode(out)
            case "Crypt":
                continue // identity crypt filter
            default:
                throw PDFSyntaxError.unsupportedFilter(name)
            }
        }
        return out
    }

    // MARK: Flate

    /// zlib-wrapped deflate (RFC 1950) → raw bytes. Tolerates a missing header
    /// and truncated streams (returns what decoded).
    public static func flateDecode(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var bytes = [UInt8](data)
        // Skip leading whitespace some producers emit before the zlib header.
        var start = 0
        while start < bytes.count, PDFChar.isWhitespace(bytes[start]) { start += 1 }
        if start > 0 { bytes.removeFirst(start) }
        guard bytes.count >= 2 else { return Data() }
        // zlib header: CMF/FLG with (CMF*256+FLG) % 31 == 0 and CM == 8.
        let hasHeader = (bytes[0] & 0x0F) == 8 && ((Int(bytes[0]) << 8) | Int(bytes[1])) % 31 == 0
        let payload = hasHeader ? Array(bytes[2...]) : bytes
        var result = inflateRaw(payload)
        if result.isEmpty, hasHeader { result = inflateRaw(bytes) }
        if result.isEmpty, !payload.isEmpty { throw PDFSyntaxError.malformed("flate stream did not decode") }
        return result
    }

    private static func inflateRaw(_ input: [UInt8]) -> Data {
        var out = Data()
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        var status = compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard status == COMPRESSION_STATUS_OK else { return out }
        defer { compression_stream_destroy(streamPtr) }

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        input.withUnsafeBufferPointer { src in
            streamPtr.pointee.src_ptr = src.baseAddress!
            streamPtr.pointee.src_size = src.count
            repeat {
                streamPtr.pointee.dst_ptr = buffer
                streamPtr.pointee.dst_size = bufferSize
                status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - streamPtr.pointee.dst_size
                if produced > 0 { out.append(buffer, count: produced) }
            } while status == COMPRESSION_STATUS_OK
        }
        return out
    }

    /// Raw bytes → zlib-wrapped deflate, as PDF readers expect for FlateDecode.
    public static func flateEncode(_ data: Data) -> Data {
        var out = Data([0x78, 0x9C]) // CMF/FLG: deflate, 32K window, default level
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        var status = compression_stream_init(streamPtr, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
        guard status == COMPRESSION_STATUS_OK else { return storedZlib(data) }
        defer { compression_stream_destroy(streamPtr) }
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        let input = [UInt8](data)
        input.withUnsafeBufferPointer { src in
            streamPtr.pointee.src_ptr = src.baseAddress ?? UnsafePointer(bitPattern: 1)!
            streamPtr.pointee.src_size = src.count
            repeat {
                streamPtr.pointee.dst_ptr = buffer
                streamPtr.pointee.dst_size = bufferSize
                status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - streamPtr.pointee.dst_size
                if produced > 0 { out.append(buffer, count: produced) }
            } while status == COMPRESSION_STATUS_OK
        }
        guard status == COMPRESSION_STATUS_END else { return storedZlib(data) }
        var adler = adler32(data).bigEndian
        withUnsafeBytes(of: &adler) { out.append(contentsOf: $0) }
        return out
    }

    /// A valid zlib stream of stored (uncompressed) blocks — the fallback if the
    /// encoder fails for any reason.
    private static func storedZlib(_ data: Data) -> Data {
        var out = Data([0x78, 0x01])
        let bytes = [UInt8](data)
        var offset = 0
        repeat {
            let chunk = min(65535, bytes.count - offset)
            let final: UInt8 = offset + chunk >= bytes.count ? 1 : 0
            out.append(final)
            out.append(UInt8(chunk & 0xFF)); out.append(UInt8(chunk >> 8))
            out.append(UInt8(~chunk & 0xFF)); out.append(UInt8((~chunk >> 8) & 0xFF))
            out.append(contentsOf: bytes[offset..<offset + chunk])
            offset += chunk
        } while offset < bytes.count
        var adler = adler32(data).bigEndian
        withUnsafeBytes(of: &adler) { out.append(contentsOf: $0) }
        return out
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    // MARK: Predictors (§7.4.4.4)

    static func applyPredictor(_ data: Data, parms: [String: PDFObject]?, resolve: (PDFObject) -> PDFObject) throws -> Data {
        guard let parms else { return data }
        let predictor = (parms["Predictor"]).flatMap(resolve)?.intValue ?? 1
        guard predictor > 1 else { return data }
        let colors = (parms["Colors"]).flatMap(resolve)?.intValue ?? 1
        let bpc = (parms["BitsPerComponent"]).flatMap(resolve)?.intValue ?? 8
        let columns = (parms["Columns"]).flatMap(resolve)?.intValue ?? 1
        let bpp = max(1, colors * bpc / 8)
        let rowLength = (columns * colors * bpc + 7) / 8
        if predictor == 2 {
            return tiffPredictor(data, bpp: bpp, rowLength: rowLength, bpc: bpc, colors: colors, columns: columns)
        }
        return pngPredictor(data, bpp: bpp, rowLength: rowLength)
    }

    private static func pngPredictor(_ data: Data, bpp: Int, rowLength: Int) -> Data {
        let bytes = [UInt8](data)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var prev = [UInt8](repeating: 0, count: rowLength)
        var offset = 0
        while offset + 1 <= bytes.count {
            let filter = bytes[offset]
            offset += 1
            let available = min(rowLength, bytes.count - offset)
            guard available > 0 else { break }
            var row = Array(bytes[offset..<offset + available])
            if row.count < rowLength { row += [UInt8](repeating: 0, count: rowLength - row.count) }
            offset += available
            for i in 0..<rowLength {
                let left = i >= bpp ? Int(row[i - bpp]) : 0
                let up = Int(prev[i])
                let upLeft = i >= bpp ? Int(prev[i - bpp]) : 0
                let raw = Int(row[i])
                let value: Int
                switch filter {
                case 0: value = raw
                case 1: value = raw + left
                case 2: value = raw + up
                case 3: value = raw + (left + up) / 2
                case 4:
                    let p = left + up - upLeft
                    let pa = abs(p - left), pb = abs(p - up), pc = abs(p - upLeft)
                    let pred = (pa <= pb && pa <= pc) ? left : (pb <= pc ? up : upLeft)
                    value = raw + pred
                default: value = raw
                }
                row[i] = UInt8(value & 0xFF)
            }
            out += row
            prev = row
        }
        return Data(out)
    }

    private static func tiffPredictor(_ data: Data, bpp: Int, rowLength: Int, bpc: Int, colors: Int, columns: Int) -> Data {
        guard bpc == 8 else { return data } // other depths are rare in PDFs we edit
        var bytes = [UInt8](data)
        var offset = 0
        while offset + rowLength <= bytes.count {
            for i in bpp..<rowLength {
                bytes[offset + i] = bytes[offset + i] &+ bytes[offset + i - bpp]
            }
            offset += rowLength
        }
        return Data(bytes)
    }

    // MARK: ASCII filters

    static func asciiHexDecode(_ data: Data) -> Data {
        var out = [UInt8]()
        var pending: UInt8?
        for b in data {
            if b == 0x3E { break }
            guard let v = PDFChar.hexValue(b) else { continue }
            if let hi = pending { out.append(hi << 4 | v); pending = nil } else { pending = v }
        }
        if let hi = pending { out.append(hi << 4) }
        return Data(out)
    }

    static func ascii85Decode(_ data: Data) -> Data {
        var out = [UInt8]()
        var group = [UInt32]()
        var bytes = [UInt8](data)
        if bytes.count >= 2, bytes[0] == 0x3C, bytes[1] == 0x7E { bytes.removeFirst(2) } // "<~"
        func flush(_ g: [UInt32]) {
            var padded = g
            let n = padded.count
            while padded.count < 5 { padded.append(84) }
            var value: UInt32 = 0
            for d in padded { value = value &* 85 &+ d }
            let b = [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
            out += b.prefix(n - 1)
        }
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            i += 1
            if PDFChar.isWhitespace(b) { continue }
            if b == 0x7E { break } // "~>"
            if b == 0x7A, group.isEmpty { out += [0, 0, 0, 0]; continue } // 'z'
            guard b >= 0x21, b <= 0x75 else { continue }
            group.append(UInt32(b - 0x21))
            if group.count == 5 { flush(group); group.removeAll() }
        }
        if group.count >= 2 { flush(group) }
        return Data(out)
    }

    static func runLengthDecode(_ data: Data) -> Data {
        var out = [UInt8]()
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            let l = Int(bytes[i])
            i += 1
            if l == 128 { break }
            if l < 128 {
                let end = min(bytes.count, i + l + 1)
                out += bytes[i..<end]
                i = end
            } else {
                guard i < bytes.count else { break }
                out += [UInt8](repeating: bytes[i], count: 257 - l)
                i += 1
            }
        }
        return Data(out)
    }
}

/// LZW as used by PDF (§7.4.4.2): MSB-first codes, 9–12 bits, EarlyChange.
enum LZW {
    static func decode(_ data: Data, earlyChange: Bool) throws -> Data {
        let bytes = [UInt8](data)
        var out = [UInt8]()
        var table: [[UInt8]] = (0..<256).map { [UInt8($0)] } + [[], []]
        var codeLength = 9
        var prev: [UInt8]?
        var bitBuffer: UInt32 = 0
        var bitCount = 0
        var i = 0
        let early = earlyChange ? 1 : 0
        while true {
            while bitCount < codeLength, i < bytes.count {
                bitBuffer = (bitBuffer << 8) | UInt32(bytes[i])
                bitCount += 8
                i += 1
            }
            guard bitCount >= codeLength else { break }
            let code = Int((bitBuffer >> UInt32(bitCount - codeLength)) & ((1 << UInt32(codeLength)) - 1))
            bitCount -= codeLength
            if code == 256 {
                table.removeLast(table.count - 258)
                codeLength = 9
                prev = nil
                continue
            }
            if code == 257 { break }
            var entry: [UInt8]
            if code < table.count {
                entry = table[code]
                if let prev { table.append(prev + [entry[0]]) }
            } else if let prev {
                entry = prev + [prev[0]]
                table.append(entry)
            } else {
                throw PDFSyntaxError.malformed("bad LZW code")
            }
            out += entry
            prev = entry
            if table.count + early >= (1 << codeLength), codeLength < 12 { codeLength += 1 }
        }
        return Data(out)
    }
}
