import Foundation

/// Writes PDF objects in file syntax.
public enum Serializer {
    public static func serialize(_ object: PDFObject) -> Data {
        var out = Data()
        write(object, into: &out)
        return out
    }

    static func write(_ object: PDFObject, into out: inout Data) {
        switch object {
        case .null: out.append("null")
        case .boolean(let b): out.append(b ? "true" : "false")
        case .integer(let i): out.append(String(i))
        case .real(let d): out.append(formatReal(d))
        case .string(let s): writeString(s, into: &out)
        case .name(let n): writeName(n, into: &out)
        case .reference(let r): out.append("\(r.number) \(r.generation) R")
        case .array(let items):
            out.append("[")
            for (i, item) in items.enumerated() {
                if i > 0 { out.append(" ") }
                write(item, into: &out)
            }
            out.append("]")
        case .dictionary(let dict):
            writeDict(dict, into: &out)
        case .stream(var dict, let data):
            dict["Length"] = .integer(data.count)
            writeDict(dict, into: &out)
            out.append("\nstream\n")
            out.append(data)
            out.append("\nendstream")
        }
    }

    private static func writeDict(_ dict: [String: PDFObject], into out: inout Data) {
        out.append("<<")
        // Deterministic order: /Type first, then alphabetical.
        let keys = dict.keys.sorted { a, b in
            if a == "Type" { return true }
            if b == "Type" { return false }
            return a < b
        }
        for key in keys {
            writeName(key, into: &out)
            out.append(" ")
            write(dict[key]!, into: &out)
        }
        out.append(">>")
    }

    static func writeName(_ name: String, into out: inout Data) {
        out.append("/")
        for b in name.utf8 {
            if PDFChar.isRegular(b), b != 0x23, b > 0x20, b < 0x7F {
                out.append(b)
            } else {
                out.append(String(format: "#%02X", b))
            }
        }
    }

    static func writeString(_ s: Data, into out: inout Data) {
        // Hex is unambiguous and binary-safe.
        out.append("<")
        out.append(s.map { String(format: "%02X", $0) }.joined())
        out.append(">")
    }

    public static func formatReal(_ d: Double) -> String {
        if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
        var s = String(format: "%.4f", d)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        if s == "-0" { s = "0" }
        return s
    }
}

extension Data {
    mutating func append(_ string: String) { append(contentsOf: Array(string.utf8)) }
}

/// Appends an incremental update (§7.5.6): the original bytes are left exactly
/// as they were, followed by the changed objects, a new cross-reference section
/// and a trailer chained to the previous one with /Prev.
public struct IncrementalUpdate {
    private let file: PDFFile
    private var objects: [(ref: ObjectRef, object: PDFObject)] = []
    private var nextNumber: Int

    public init(file: PDFFile) throws {
        if file.isEncrypted, file.security == nil { throw PDFSyntaxError.encrypted }
        self.file = file
        nextNumber = file.highestObjectNumber + 1
    }

    /// Encrypts strings and stream data of an object for its reference.
    private func encrypted(_ object: PDFObject, ref: ObjectRef, security: SecurityHandler) -> PDFObject {
        switch object {
        case .string(let s): return .string(security.encrypt(s, for: ref, isString: true))
        case .array(let a): return .array(a.map { encrypted($0, ref: ref, security: security) })
        case .dictionary(let d): return .dictionary(d.mapValues { encrypted($0, ref: ref, security: security) })
        case .stream(let d, let data):
            return .stream(dict: d.mapValues { encrypted($0, ref: ref, security: security) }, data: security.encrypt(data, for: ref, isString: false))
        default: return object
        }
    }

    /// Replaces an existing object (same number and generation).
    public mutating func replace(_ ref: ObjectRef, with object: PDFObject) {
        objects.removeAll { $0.ref.number == ref.number }
        objects.append((ObjectRef(ref.number, file.generation(of: ref.number)), object))
    }

    /// Adds a new object and returns its reference.
    public mutating func add(_ object: PDFObject) -> ObjectRef {
        let ref = ObjectRef(nextNumber)
        nextNumber += 1
        objects.append((ref, object))
        return ref
    }

    /// The complete updated file.
    public func data() -> Data {
        var out = Data(file.bytes)
        if out.last != 0x0A { out.append("\n") }
        var offsets: [Int: (offset: Int, generation: Int)] = [:]
        for (ref, object) in objects.sorted(by: { $0.ref.number < $1.ref.number }) {
            offsets[ref.number] = (out.count, ref.generation)
            out.append("\(ref.number) \(ref.generation) obj\n")
            let written = file.security.map { encrypted(object, ref: ref, security: $0) } ?? object
            Serializer.write(written, into: &out)
            out.append("\nendobj\n")
        }
        let size = max(nextNumber, file.trailer["Size"]?.intValue ?? 0)
        var trailer: [String: PDFObject] = [:]
        for key in ["Root", "Info", "ID", "Encrypt"] where file.trailer[key] != nil { trailer[key] = file.trailer[key] }
        trailer["Size"] = .integer(size)
        if file.lastXrefOffset > 0 { trailer["Prev"] = .integer(file.lastXrefOffset) }

        let xrefOffset = out.count
        if file.usesXrefStream {
            // Cross-reference stream covering the written objects plus itself.
            let streamNumber = nextNumber
            let numbers = (offsets.keys + [streamNumber]).sorted()
            let selfOffset = xrefOffset
            var rows = Data()
            var index: [PDFObject] = []
            var runStart: Int? = nil
            var runCount = 0
            func flushRun() {
                if let s = runStart { index.append(.integer(s)); index.append(.integer(runCount)) }
                runStart = nil; runCount = 0
            }
            var previous: Int? = nil
            for n in numbers {
                if let p = previous, n != p + 1 { flushRun() }
                if runStart == nil { runStart = n }
                runCount += 1
                previous = n
                let (offset, gen) = n == streamNumber ? (selfOffset, 0) : offsets[n]!
                rows.append(1)
                var off = UInt32(offset).bigEndian
                withUnsafeBytes(of: &off) { rows.append(contentsOf: $0) }
                rows.append(UInt8((gen >> 8) & 0xFF)); rows.append(UInt8(gen & 0xFF))
            }
            flushRun()
            var dict = trailer
            dict["Type"] = .name("XRef")
            dict["Size"] = .integer(max(size, streamNumber + 1))
            dict["W"] = .array([.integer(1), .integer(4), .integer(2)])
            dict["Index"] = .array(index)
            dict["Filter"] = .name("FlateDecode")
            out.append("\(streamNumber) 0 obj\n")
            Serializer.write(.stream(dict: dict, data: Filters.flateEncode(rows)), into: &out)
            out.append("\nendobj\n")
        } else {
            out.append("xref\n")
            let numbers = offsets.keys.sorted()
            var i = 0
            while i < numbers.count {
                var j = i
                while j + 1 < numbers.count, numbers[j + 1] == numbers[j] + 1 { j += 1 }
                out.append("\(numbers[i]) \(j - i + 1)\n")
                for n in numbers[i...j] {
                    let (offset, gen) = offsets[n]!
                    out.append(String(format: "%010d %05d n \n", offset, gen))
                }
                i = j + 1
            }
            out.append("trailer\n")
            Serializer.write(.dictionary(trailer), into: &out)
            out.append("\n")
        }
        out.append("startxref\n\(xrefOffset)\n%%EOF\n")
        return out
    }
}
