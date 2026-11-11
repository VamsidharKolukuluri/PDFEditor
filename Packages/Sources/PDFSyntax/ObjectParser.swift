import Foundation

/// Parses objects from a byte buffer. Stream lengths that are indirect are
/// resolved through `lengthResolver`; when that fails the parser scans for
/// `endstream`.
public struct ObjectParser {
    public var lexer: Lexer
    /// Resolves `/Length n 0 R` for streams. Nil → scan for `endstream`.
    public var lengthResolver: ((ObjectRef) -> Int?)?

    public init(_ bytes: [UInt8], position: Int = 0, lengthResolver: ((ObjectRef) -> Int?)? = nil) {
        lexer = Lexer(bytes, position: position)
        self.lengthResolver = lengthResolver
    }

    public var position: Int {
        get { lexer.position }
        set { lexer.position = newValue }
    }

    /// Parses one object. `R` references are recognised by two-integer lookahead.
    public mutating func parseObject() throws -> PDFObject {
        guard let token = lexer.nextToken() else { throw PDFSyntaxError.malformed("unexpected end of data") }
        return try parseObject(startingWith: token)
    }

    public mutating func parseObject(startingWith token: Token) throws -> PDFObject {
        switch token {
        case .integer(let first):
            // Possible "num gen R"
            let save = lexer.position
            if case .integer(let second)? = lexer.nextToken(), second >= 0 {
                let afterSecond = lexer.position
                if case .keyword("R")? = lexer.nextToken() {
                    return .reference(ObjectRef(first, second))
                }
                lexer.position = afterSecond
                _ = afterSecond
            }
            lexer.position = save
            return .integer(first)
        case .real(let d): return .real(d)
        case .string(let s): return .string(s)
        case .name(let n): return .name(n)
        case .arrayOpen:
            var items = [PDFObject]()
            while true {
                guard let t = lexer.nextToken() else { throw PDFSyntaxError.malformed("unterminated array") }
                if t == .arrayClose { break }
                if t == .dictClose { continue } // tolerate junk
                items.append(try parseObject(startingWith: t))
            }
            return .array(items)
        case .dictOpen:
            var dict = [String: PDFObject]()
            while true {
                guard let t = lexer.nextToken() else { throw PDFSyntaxError.malformed("unterminated dictionary") }
                if t == .dictClose { break }
                guard case .name(let key) = t else {
                    // Junk where a key should be: skip the value-ish token.
                    continue
                }
                guard let vt = lexer.nextToken() else { throw PDFSyntaxError.malformed("missing value for /\(key)") }
                if vt == .dictClose { dict[key] = .null; break }
                dict[key] = try parseObject(startingWith: vt)
            }
            // Stream?
            let save = lexer.position
            if case .keyword("stream")? = lexer.nextToken() {
                return try parseStreamBody(dict: dict)
            }
            lexer.position = save
            return .dictionary(dict)
        case .keyword(let k):
            switch k {
            case "true": return .boolean(true)
            case "false": return .boolean(false)
            case "null": return .null
            default: throw PDFSyntaxError.malformed("unexpected keyword '\(k)'")
            }
        case .arrayClose, .dictClose, .braceOpen, .braceClose:
            throw PDFSyntaxError.malformed("unexpected delimiter")
        }
    }

    /// After the `stream` keyword: EOL, then `Length` bytes, then `endstream`.
    private mutating func parseStreamBody(dict: [String: PDFObject]) throws -> PDFObject {
        let bytes = lexer.bytes
        var p = lexer.position
        if p < bytes.count, bytes[p] == 0x0D { p += 1 }
        if p < bytes.count, bytes[p] == 0x0A { p += 1 }
        let start = p

        var length: Int?
        switch dict["Length"] {
        case .integer(let n)?: length = n
        case .reference(let r)?: length = lengthResolver?(r)
        default: break
        }

        func endstreamFollows(_ end: Int) -> Bool {
            var q = end
            var skipped = 0
            while q < bytes.count, PDFChar.isWhitespace(bytes[q]), skipped < 4 { q += 1; skipped += 1 }
            return lexer.find("endstream", from: q, to: q + 9) == q
        }

        var end: Int
        if let length, length >= 0, start + length <= bytes.count, endstreamFollows(start + length) {
            end = start + length
        } else {
            // Bad or missing /Length: scan for the terminator.
            guard let e = lexer.find("endstream", from: start) else {
                throw PDFSyntaxError.malformed("unterminated stream")
            }
            end = e
            // Strip the EOL that precedes `endstream`.
            if end > start, bytes[end - 1] == 0x0A { end -= 1 }
            if end > start, bytes[end - 1] == 0x0D { end -= 1 }
        }
        let data = Data(bytes[start..<end])
        if let e = lexer.find("endstream", from: end) {
            lexer.position = e + 9
        } else {
            lexer.position = bytes.count
        }
        return .stream(dict: dict, data: data)
    }

    /// Parses `num gen obj <object> endobj` at the current position.
    /// Returns the object and its reference.
    public mutating func parseIndirectObject() throws -> (ref: ObjectRef, object: PDFObject) {
        guard case .integer(let num)? = lexer.nextToken(),
              case .integer(let gen)? = lexer.nextToken(),
              case .keyword("obj")? = lexer.nextToken() else {
            throw PDFSyntaxError.malformed("expected 'num gen obj'")
        }
        let save = lexer.position
        let object: PDFObject
        if case .keyword("endobj")? = lexer.nextToken() {
            object = .null
        } else {
            lexer.position = save
            object = try parseObject()
            let after = lexer.position
            if case .keyword("endobj")? = lexer.nextToken() {} else { lexer.position = after }
        }
        return (ObjectRef(num, gen), object)
    }
}
