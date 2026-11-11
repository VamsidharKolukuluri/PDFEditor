import Foundation

/// Byte classes from the PDF spec (§7.2.2).
enum PDFChar {
    static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 || b == 0x0C || b == 0x00
    }
    static func isDelimiter(_ b: UInt8) -> Bool {
        switch b {
        case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25: return true // ( ) < > [ ] { } / %
        default: return false
        }
    }
    static func isRegular(_ b: UInt8) -> Bool { !isWhitespace(b) && !isDelimiter(b) }
    static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }
}

/// A token from a PDF byte stream (file body or content stream).
public enum Token: Equatable, Sendable {
    case integer(Int)
    case real(Double)
    case string(Data)
    case name(String)
    case arrayOpen, arrayClose
    case dictOpen, dictClose
    case braceOpen, braceClose
    /// A bare keyword: `obj`, `stream`, `R`, `true`, or a content operator.
    case keyword(String)
}

/// Tokenizer over a byte buffer. Offsets are into `bytes`.
public struct Lexer {
    public let bytes: [UInt8]
    public var position: Int

    public init(_ bytes: [UInt8], position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    public var isAtEnd: Bool { position >= bytes.count }

    public mutating func skipWhitespaceAndComments() {
        while position < bytes.count {
            let b = bytes[position]
            if PDFChar.isWhitespace(b) {
                position += 1
            } else if b == 0x25 { // % comment to end of line
                while position < bytes.count, bytes[position] != 0x0A, bytes[position] != 0x0D { position += 1 }
            } else {
                return
            }
        }
    }

    /// The offset where the next token starts (after whitespace).
    public mutating func peekOffset() -> Int {
        skipWhitespaceAndComments()
        return position
    }

    public mutating func nextToken() -> Token? {
        skipWhitespaceAndComments()
        guard position < bytes.count else { return nil }
        let b = bytes[position]
        switch b {
        case 0x5B: position += 1; return .arrayOpen
        case 0x5D: position += 1; return .arrayClose
        case 0x7B: position += 1; return .braceOpen
        case 0x7D: position += 1; return .braceClose
        case 0x3C: // < or <<
            if position + 1 < bytes.count, bytes[position + 1] == 0x3C { position += 2; return .dictOpen }
            return .string(readHexString())
        case 0x3E:
            if position + 1 < bytes.count, bytes[position + 1] == 0x3E { position += 2; return .dictClose }
            position += 1; return nextToken() // stray '>' — skip
        case 0x28: return .string(readLiteralString())
        case 0x2F: return .name(readName())
        case 0x29: position += 1; return nextToken() // stray ')'
        default:
            if PDFChar.isDigit(b) || b == 0x2B || b == 0x2D || b == 0x2E { return readNumber() }
            return .keyword(readRegularRun())
        }
    }

    private mutating func readRegularRun() -> String {
        let start = position
        while position < bytes.count, PDFChar.isRegular(bytes[position]) { position += 1 }
        if position == start { position += 1 } // never stall on a lone delimiter
        return String(decoding: bytes[start..<position], as: UTF8.self)
    }

    private mutating func readNumber() -> Token {
        let text = readRegularRun()
        if text.contains(".") || text.contains("e") || text.contains("E") {
            // PDF reals have no exponent, but tolerate producers that emit one.
            if let d = Double(text) { return .real(d) }
            // Things like "--5" or "3.4.5": salvage leading numeric prefix.
            var cleaned = ""
            var seenDot = false
            for (i, ch) in text.enumerated() {
                if ch == "-" || ch == "+" { if i == 0 { cleaned.append(ch) }; continue }
                if ch == "." { if seenDot { break }; seenDot = true; cleaned.append(ch); continue }
                if ch.isNumber { cleaned.append(ch) } else { break }
            }
            return .real(Double(cleaned) ?? 0)
        }
        if let i = Int(text) { return .integer(i) }
        if let d = Double(text) { return .real(d) }
        return .keyword(text)
    }

    private mutating func readName() -> String {
        position += 1 // '/'
        var out = [UInt8]()
        while position < bytes.count, PDFChar.isRegular(bytes[position]) {
            let b = bytes[position]
            if b == 0x23, position + 2 < bytes.count,
               let hi = PDFChar.hexValue(bytes[position + 1]), let lo = PDFChar.hexValue(bytes[position + 2]) {
                out.append(hi << 4 | lo)
                position += 3
            } else {
                out.append(b)
                position += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func readLiteralString() -> Data {
        position += 1 // '('
        var depth = 1
        var out = [UInt8]()
        while position < bytes.count {
            let b = bytes[position]
            position += 1
            switch b {
            case 0x5C: // backslash
                guard position < bytes.count else { break }
                let e = bytes[position]
                position += 1
                switch e {
                case 0x6E: out.append(0x0A)   // n
                case 0x72: out.append(0x0D)   // r
                case 0x74: out.append(0x09)   // t
                case 0x62: out.append(0x08)   // b
                case 0x66: out.append(0x0C)   // f
                case 0x28, 0x29, 0x5C: out.append(e)
                case 0x0D: // line continuation (\r or \r\n)
                    if position < bytes.count, bytes[position] == 0x0A { position += 1 }
                case 0x0A: break
                case 0x30...0x37: // octal, up to 3 digits
                    var value = Int(e - 0x30)
                    var count = 1
                    while count < 3, position < bytes.count, bytes[position] >= 0x30, bytes[position] <= 0x37 {
                        value = value * 8 + Int(bytes[position] - 0x30)
                        position += 1
                        count += 1
                    }
                    out.append(UInt8(value & 0xFF))
                default: out.append(e)
                }
            case 0x28:
                depth += 1
                out.append(b)
            case 0x29:
                depth -= 1
                if depth == 0 { return Data(out) }
                out.append(b)
            default:
                out.append(b)
            }
        }
        return Data(out)
    }

    private mutating func readHexString() -> Data {
        position += 1 // '<'
        var out = [UInt8]()
        var pending: UInt8?
        while position < bytes.count {
            let b = bytes[position]
            position += 1
            if b == 0x3E { break }
            guard let v = PDFChar.hexValue(b) else { continue }
            if let hi = pending {
                out.append(hi << 4 | v)
                pending = nil
            } else {
                pending = v
            }
        }
        if let hi = pending { out.append(hi << 4) }
        return Data(out)
    }

    // MARK: Raw helpers

    /// Finds `pattern` at or after `from`. Returns the offset of its first byte.
    public func find(_ pattern: String, from: Int, to: Int? = nil) -> Int? {
        let pat = Array(pattern.utf8)
        let end = min(to ?? bytes.count, bytes.count)
        guard !pat.isEmpty, end - from >= pat.count else { return nil }
        var i = from
        let last = end - pat.count
        while i <= last {
            if bytes[i] == pat[0] {
                var match = true
                for j in 1..<pat.count where bytes[i + j] != pat[j] { match = false; break }
                if match { return i }
            }
            i += 1
        }
        return nil
    }

    /// Finds the last occurrence of `pattern` before `before`.
    public func findLast(_ pattern: String, before: Int? = nil) -> Int? {
        let pat = Array(pattern.utf8)
        var i = min(before ?? bytes.count, bytes.count) - pat.count
        while i >= 0 {
            if bytes[i] == pat[0] {
                var match = true
                for j in 1..<pat.count where bytes[i + j] != pat[j] { match = false; break }
                if match { return i }
            }
            i -= 1
        }
        return nil
    }
}
