import Foundation

/// Where an object lives in the file.
enum XrefEntry: Equatable {
    case free
    case offset(Int, generation: Int)
    case inStream(streamNumber: Int, index: Int)
}

/// A parsed PDF file: cross-reference chain, trailer, object access, page tree.
/// Read-only; `IncrementalUpdate` appends changes.
public final class PDFFile {
    public let bytes: [UInt8]
    public private(set) var trailer: [String: PDFObject] = [:]
    /// True when the newest cross-reference section is a stream (§7.5.8); an
    /// update must then also use a stream.
    public private(set) var usesXrefStream = false
    /// Offset of the newest cross-reference section (for /Prev).
    public private(set) var lastXrefOffset = 0
    /// Whether the xref chain was unusable and objects were found by scanning.
    public private(set) var wasReconstructed = false

    private var xref: [Int: XrefEntry] = [:]
    private var cache: [Int: PDFObject] = [:]
    private var objectStreamCache: [Int: [Int: PDFObject]] = [:]
    private var parsing = Set<Int>()

    public var isEncrypted: Bool { trailer["Encrypt"] != nil }
    /// The security handler when the file is encrypted and the password opened it.
    public private(set) var security: SecurityHandler?

    /// Opens a file. For an encrypted file `password` (user or owner; nil = empty)
    /// must authenticate, or `PDFSyntaxError.encrypted` is thrown.
    public init(data: Data, password: String? = nil) throws {
        bytes = [UInt8](data)
        guard bytes.count > 8, Lexer(bytes).find("%PDF", from: 0, to: min(1024, bytes.count)) != nil else {
            throw PDFSyntaxError.notAPDF
        }
        do {
            try parseXrefChain()
            try setUpSecurity(password: password)
            // A chain that doesn't lead to a catalog is as good as broken.
            guard case .dictionary = resolve(trailer["Root"] ?? .null) else { throw PDFSyntaxError.malformed("no catalog") }
        } catch PDFSyntaxError.encrypted {
            throw PDFSyntaxError.encrypted
        } catch {
            try reconstruct()
            try setUpSecurity(password: password)
        }
    }

    private func setUpSecurity(password: String?) throws {
        security = nil
        cache.removeAll()
        guard let encryptObj = trailer["Encrypt"] else { return }
        let number = encryptObj.referenceValue?.number
        guard let dict = resolveRaw(encryptObj).dictValue else { throw PDFSyntaxError.malformed("bad /Encrypt") }
        let id = (resolveRaw(trailer["ID"] ?? .null).arrayValue?.first).flatMap { resolveRaw($0).stringValue } ?? Data()
        security = try SecurityHandler(encrypt: dict, documentID: id, password: password, encryptDictNumber: number,
                                       resolve: { [self] in resolveRaw($0) })
        cache.removeAll()
    }

    /// Resolves without decryption (for the /Encrypt dictionary itself).
    private func resolveRaw(_ object: PDFObject) -> PDFObject {
        var current = object
        var hops = 0
        while case .reference(let ref) = current, hops < 32 {
            current = (try? fetch(ref, decrypting: false)) ?? .null
            hops += 1
        }
        return current
    }

    // MARK: Object access

    public func resolve(_ object: PDFObject) -> PDFObject {
        var current = object
        var hops = 0
        while case .reference(let ref) = current, hops < 32 {
            current = (try? fetch(ref)) ?? .null
            hops += 1
        }
        return current
    }

    public func fetch(_ ref: ObjectRef) throws -> PDFObject {
        try fetch(ref, decrypting: true)
    }

    private func fetch(_ ref: ObjectRef, decrypting: Bool) throws -> PDFObject {
        if decrypting, let cached = cache[ref.number] { return cached }
        guard !parsing.contains(ref.number) else { return .null } // cycle (e.g. /Length pointing at itself)
        parsing.insert(ref.number)
        defer { parsing.remove(ref.number) }

        guard let entry = xref[ref.number] else {
            if !wasReconstructed { try reconstruct(); return try fetch(ref) }
            throw PDFSyntaxError.missingObject(ref)
        }
        let object: PDFObject
        switch entry {
        case .free:
            object = .null
        case .offset(let offset, _):
            guard offset >= 0, offset < bytes.count else {
                if !wasReconstructed { try reconstruct(); return try fetch(ref) }
                throw PDFSyntaxError.missingObject(ref)
            }
            var parser = ObjectParser(bytes, position: offset, lengthResolver: { [weak self] r in
                self?.resolve(.reference(r)).intValue
            })
            do {
                let parsed = try parser.parseIndirectObject()
                guard parsed.ref.number == ref.number else { throw PDFSyntaxError.malformed("xref points at wrong object") }
                object = parsed.object
            } catch {
                if !wasReconstructed { try reconstruct(); return try fetch(ref) }
                throw error
            }
        case .inStream(let streamNumber, let index):
            object = try objectFromStream(streamNumber: streamNumber, index: index, number: ref.number)
        }
        var result = object
        if decrypting, let security, case .offset = entry, ref.number != security.encryptDictNumber {
            result = decrypted(object, ref: ref, security: security)
        }
        if decrypting { cache[ref.number] = result }
        return result
    }

    /// Decrypts every string and the stream data of a top-level object.
    private func decrypted(_ object: PDFObject, ref: ObjectRef, security: SecurityHandler) -> PDFObject {
        switch object {
        case .string(let s): return .string(security.decrypt(s, for: ref, isString: true))
        case .array(let a): return .array(a.map { decrypted($0, ref: ref, security: security) })
        case .dictionary(let d): return .dictionary(d.mapValues { decrypted($0, ref: ref, security: security) })
        case .stream(let d, let data):
            let dict = d.mapValues { decrypted($0, ref: ref, security: security) }
            if d["Type"]?.nameValue == "XRef" { return .stream(dict: dict, data: data) }
            if !security.encryptMetadata, d["Type"]?.nameValue == "Metadata" { return .stream(dict: dict, data: data) }
            return .stream(dict: dict, data: security.decrypt(data, for: ref, isString: false))
        default: return object
        }
    }

    /// The decoded bytes of a stream object.
    public func decoded(_ stream: PDFObject) throws -> Data {
        guard case .stream(let dict, let data) = stream else { throw PDFSyntaxError.malformed("not a stream") }
        return try Filters.decode(data, dict: dict, resolve: { [self] in resolve($0) })
    }

    /// Every object number the file knows about (for allocating new ones).
    public var highestObjectNumber: Int {
        max(xref.keys.max() ?? 0, (trailer["Size"]?.intValue ?? 1) - 1)
    }

    /// The xref offset entry for an object, if it is stored uncompressed.
    func fileOffset(of number: Int) -> Int? {
        if case .offset(let o, _)? = xref[number] { return o }
        return nil
    }

    func generation(of number: Int) -> Int {
        if case .offset(_, let g)? = xref[number] { return g }
        return 0
    }

    private func objectFromStream(streamNumber: Int, index: Int, number: Int) throws -> PDFObject {
        if objectStreamCache[streamNumber] == nil {
            let stream = try fetch(ObjectRef(streamNumber))
            guard case .stream(let dict, _) = stream else { throw PDFSyntaxError.malformed("object stream \(streamNumber) is not a stream") }
            let data = [UInt8](try decoded(stream))
            let count = resolve(dict["N"] ?? .null).intValue ?? 0
            let first = resolve(dict["First"] ?? .null).intValue ?? 0
            var header = Lexer(data)
            var offsets: [(number: Int, offset: Int)] = []
            for _ in 0..<count {
                guard case .integer(let n)? = header.nextToken(), case .integer(let o)? = header.nextToken() else { break }
                offsets.append((n, first + o))
            }
            var objects: [Int: PDFObject] = [:]
            for (n, o) in offsets where o >= 0 && o < data.count {
                var parser = ObjectParser(data, position: o)
                if let obj = try? parser.parseObject() { objects[n] = obj }
            }
            objectStreamCache[streamNumber] = objects
        }
        return objectStreamCache[streamNumber]?[number] ?? .null
    }

    // MARK: Cross-reference parsing

    private func parseXrefChain() throws {
        let lexer = Lexer(bytes)
        guard let sx = lexer.findLast("startxref") else { throw PDFSyntaxError.malformed("no startxref") }
        var l = Lexer(bytes, position: sx + 9)
        guard case .integer(let start)? = l.nextToken() else { throw PDFSyntaxError.malformed("bad startxref") }
        lastXrefOffset = start

        var seen = Set<Int>()
        var queue = [start]
        var first = true
        while let offset = queue.first {
            queue.removeFirst()
            guard offset > 0, offset < bytes.count, !seen.contains(offset) else { continue }
            seen.insert(offset)
            let section = try parseXrefSection(at: offset)
            if first {
                usesXrefStream = section.isStream
                first = false
            }
            // Earlier sections never override newer entries.
            for (n, e) in section.entries where xref[n] == nil { xref[n] = e }
            for (k, v) in section.trailer where trailer[k] == nil { trailer[k] = v }
            // Hybrid files: the stream's entries take precedence over the table's.
            if let xs = section.trailer["XRefStm"]?.intValue { queue.insert(xs, at: 0) }
            if let prev = section.trailer["Prev"]?.intValue { queue.append(prev) }
        }
        guard trailer["Root"] != nil else { throw PDFSyntaxError.malformed("trailer has no /Root") }
    }

    private struct Section {
        var entries: [Int: XrefEntry]
        var trailer: [String: PDFObject]
        var isStream: Bool
    }

    private func parseXrefSection(at offset: Int) throws -> Section {
        var lexer = Lexer(bytes, position: offset)
        let start = lexer.peekOffset()
        if lexer.find("xref", from: start, to: start + 4) == start {
            return try parseXrefTable(at: start + 4)
        }
        // Cross-reference stream: "n g obj <<...>> stream"
        var parser = ObjectParser(bytes, position: start, lengthResolver: { [weak self] r in
            self?.resolve(.reference(r)).intValue
        })
        let (_, object) = try parser.parseIndirectObject()
        guard case .stream(let dict, let raw) = object else { throw PDFSyntaxError.malformed("xref stream expected at \(offset)") }
        let data = [UInt8](try Filters.decode(raw, dict: dict, resolve: { [self] in resolve($0) }))
        guard let w = resolve(dict["W"] ?? .null).arrayValue?.compactMap({ resolve($0).intValue }), w.count >= 3 else {
            throw PDFSyntaxError.malformed("xref stream without /W")
        }
        let size = resolve(dict["Size"] ?? .null).intValue ?? 0
        var index: [Int] = resolve(dict["Index"] ?? .null).arrayValue?.compactMap { resolve($0).intValue } ?? [0, size]
        if index.count % 2 != 0 { index.removeLast() }
        let rowLength = w.reduce(0, +)
        var entries: [Int: XrefEntry] = [:]
        var p = 0
        func read(_ width: Int) -> Int {
            var v = 0
            for _ in 0..<width { v = (v << 8) | Int(p < data.count ? data[p] : 0); p += 1 }
            return v
        }
        var pairIndex = 0
        while pairIndex + 1 < index.count {
            let first = index[pairIndex], count = index[pairIndex + 1]
            pairIndex += 2
            for i in 0..<count {
                guard p + rowLength <= data.count else { break }
                let type = w[0] == 0 ? 1 : read(w[0])
                let f2 = read(w[1])
                let f3 = read(w[2])
                let number = first + i
                switch type {
                case 0: entries[number] = .free
                case 1: entries[number] = .offset(f2, generation: f3)
                case 2: entries[number] = .inStream(streamNumber: f2, index: f3)
                default: break
                }
            }
        }
        var trailer = dict
        trailer["Filter"] = nil; trailer["DecodeParms"] = nil; trailer["Length"] = nil
        trailer["W"] = nil; trailer["Index"] = nil; trailer["Type"] = nil
        return Section(entries: entries, trailer: trailer, isStream: true)
    }

    private func parseXrefTable(at position: Int) throws -> Section {
        var lexer = Lexer(bytes, position: position)
        var entries: [Int: XrefEntry] = [:]
        while true {
            let save = lexer.position
            guard let t = lexer.nextToken() else { throw PDFSyntaxError.malformed("truncated xref table") }
            if case .keyword("trailer") = t {
                var parser = ObjectParser(bytes, position: lexer.position)
                guard case .dictionary(let dict) = try parser.parseObject() else { throw PDFSyntaxError.malformed("bad trailer") }
                return Section(entries: entries, trailer: dict, isStream: false)
            }
            guard case .integer(let first) = t, case .integer(let count)? = lexer.nextToken() else {
                lexer.position = save
                throw PDFSyntaxError.malformed("bad xref subsection header")
            }
            lexer.skipWhitespaceAndComments()
            // Entries are nominally 20 bytes but producers get this wrong; parse by tokens.
            for i in 0..<count {
                guard case .integer(let offset)? = lexer.nextToken(),
                      case .integer(let gen)? = lexer.nextToken(),
                      case .keyword(let kind)? = lexer.nextToken() else {
                    throw PDFSyntaxError.malformed("bad xref entry")
                }
                let number = first + i
                if kind == "n" { entries[number] = .offset(offset, generation: gen) } else { entries[number] = .free }
            }
        }
    }

    // MARK: Reconstruction

    /// Scans the whole file for `N G obj` and the last trailer dictionary.
    private func reconstruct() throws {
        wasReconstructed = true
        xref.removeAll()
        cache.removeAll()
        objectStreamCache.removeAll()
        let lexer = Lexer(bytes)
        var i = 0
        var foundTrailers: [[String: PDFObject]] = []
        var objectStreams: [Int] = []
        while let p = lexer.find("obj", from: i) {
            i = p + 3
            // Walk back over "N G " to make sure this is "N G obj".
            var q = p - 1
            while q >= 0, PDFChar.isWhitespace(bytes[q]) { q -= 1 }
            var genEnd = q + 1
            while q >= 0, PDFChar.isDigit(bytes[q]) { q -= 1 }
            let genStart = q + 1
            guard genStart < genEnd, q >= 0, PDFChar.isWhitespace(bytes[q]) else { continue }
            while q >= 0, PDFChar.isWhitespace(bytes[q]) { q -= 1 }
            let numEnd = q + 1
            while q >= 0, PDFChar.isDigit(bytes[q]) { q -= 1 }
            let numStart = q + 1
            guard numStart < numEnd, q < 0 || !PDFChar.isRegular(bytes[q]) else { continue }
            guard p + 3 >= bytes.count || !PDFChar.isRegular(bytes[p + 3]) else { continue }
            genEnd = min(genEnd, bytes.count)
            guard let num = Int(String(decoding: bytes[numStart..<numEnd], as: UTF8.self)),
                  let gen = Int(String(decoding: bytes[genStart..<genEnd], as: UTF8.self)) else { continue }
            xref[num] = .offset(numStart, generation: gen) // later definitions win
            // Peek at the object for /Type /ObjStm or /XRef (trailer info).
            var parser = ObjectParser(bytes, position: numStart, lengthResolver: { _ in nil })
            if let parsed = try? parser.parseIndirectObject(), case .stream(let dict, _) = parsed.object {
                if dict["Type"]?.nameValue == "ObjStm" { objectStreams.append(num) }
                if dict["Type"]?.nameValue == "XRef" { foundTrailers.append(dict) }
                i = max(i, parser.position)
            }
        }
        // Classic trailers.
        var t = 0
        while let p = lexer.find("trailer", from: t) {
            t = p + 7
            var parser = ObjectParser(bytes, position: t)
            if case .dictionary(let d)? = try? parser.parseObject() { foundTrailers.append(d) }
        }
        // Objects inside object streams (only where not defined at top level).
        for sn in objectStreams {
            guard let stream = try? fetch(ObjectRef(sn)), case .stream(let dict, _) = stream,
                  let data = try? decoded(stream) else { continue }
            let count = resolve(dict["N"] ?? .null).intValue ?? 0
            var header = Lexer([UInt8](data))
            for idx in 0..<count {
                guard case .integer(let n)? = header.nextToken(), case .integer? = header.nextToken() else { break }
                if xref[n] == nil { xref[n] = .inStream(streamNumber: sn, index: idx) }
            }
        }
        trailer = [:]
        for d in foundTrailers {
            for (k, v) in d where ["Root", "Info", "ID", "Encrypt"].contains(k) { trailer[k] = v }
        }
        if trailer["Root"] == nil {
            // Find the catalog by type.
            for n in xref.keys.sorted() {
                if case .dictionary(let d)? = try? fetch(ObjectRef(n)), d["Type"]?.nameValue == "Catalog" {
                    trailer["Root"] = .reference(ObjectRef(n))
                    break
                }
            }
        }
        guard trailer["Root"] != nil else { throw PDFSyntaxError.malformed("no catalog found") }
        trailer["Size"] = .integer((xref.keys.max() ?? 0) + 1)
        usesXrefStream = foundTrailers.contains { $0["Type"]?.nameValue == "XRef" } && !bytes.isEmpty
            && Lexer(bytes).findLast("trailer") == nil
        lastXrefOffset = 0
    }

    // MARK: Pages

    public struct Page {
        public var ref: ObjectRef
        public var dict: [String: PDFObject]
        /// Resources with inheritance from ancestors applied.
        public var resources: [String: PDFObject]
    }

    /// Pages in document order (depth-first through /Kids).
    public func pages() throws -> [Page] {
        guard case .dictionary(let catalog) = resolve(trailer["Root"] ?? .null),
              let rootRef = catalog["Pages"]?.referenceValue else {
            throw PDFSyntaxError.malformed("catalog has no /Pages")
        }
        var result: [Page] = []
        var visited = Set<Int>()
        func walk(_ ref: ObjectRef, inherited: [String: PDFObject]) {
            guard !visited.contains(ref.number), case .dictionary(let node) = resolve(.reference(ref)) else { return }
            visited.insert(ref.number)
            var inh = inherited
            for key in ["Resources", "MediaBox", "CropBox", "Rotate"] where node[key] != nil { inh[key] = node[key] }
            let type = node["Type"]?.nameValue
            if type == "Pages" || (type == nil && node["Kids"] != nil) {
                for kid in resolve(node["Kids"] ?? .null).arrayValue ?? [] {
                    if let r = kid.referenceValue { walk(r, inherited: inh) }
                }
            } else {
                let res = resolve(inh["Resources"] ?? .null).dictValue ?? [:]
                result.append(Page(ref: ref, dict: node, resources: res))
            }
        }
        walk(rootRef, inherited: [:])
        return result
    }

    /// The content stream references of a page, in order.
    public func contentRefs(of page: Page) -> [ObjectRef] {
        switch page.dict["Contents"] {
        case .reference(let r)?:
            if case .array(let a) = resolve(.reference(r)) { return a.compactMap(\.referenceValue) }
            return [r]
        case .array(let a)?: return a.compactMap(\.referenceValue)
        default: return []
        }
    }

    /// Decoded content of each stream of a page, in order.
    public func contentStreams(of page: Page) throws -> [(ref: ObjectRef, data: Data)] {
        try contentRefs(of: page).map { ref in
            let obj = try fetch(ref)
            return (ref, try decoded(obj))
        }
    }
}
