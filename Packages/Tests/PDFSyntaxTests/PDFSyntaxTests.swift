import Foundation
import Testing
@testable import PDFSyntax

@Suite struct LexerTests {
    @Test func tokens() throws {
        var l = Lexer(Array("<< /Name /A#20B 12 -3.5 (str\\n\\)x) <414243> [1 2 R] true null % c\n>>".utf8))
        var out: [Token] = []
        while let t = l.nextToken() { out.append(t) }
        #expect(out == [.dictOpen, .name("Name"), .name("A B"), .integer(12), .real(-3.5),
                        .string(Data("str\n)x".utf8)), .string(Data("ABC".utf8)), .arrayOpen, .integer(1), .integer(2),
                        .keyword("R"), .arrayClose, .keyword("true"), .keyword("null"), .dictClose])
    }
    @Test func objects() throws {
        var p = ObjectParser(Array("<< /A [1 0 R 2] /B << /C (x) >> /D 4.5 >>".utf8))
        let o = try p.parseObject()
        #expect(o["A"] == .array([.reference(ObjectRef(1)), .integer(2)]))
        #expect(o["B"]?["C"] == .string(Data("x".utf8)))
        #expect(o["D"] == .real(4.5))
    }
}

@Suite struct FilterTests {
    @Test func flateRoundTrip() throws {
        let original = Data((0..<5000).map { UInt8($0 % 251) })
        let encoded = Filters.flateEncode(original)
        #expect(encoded.count < original.count)
        #expect(try Filters.flateDecode(encoded) == original)
    }
    @Test func pngPredictor() throws {
        // Two rows of 3 bytes, "Up" filter on the second row.
        let raw = Data([0, 1, 2, 3, 2, 1, 1, 1])
        let parms: [String: PDFObject] = ["Predictor": .integer(12), "Columns": .integer(3)]
        let out = try Filters.applyPredictor(raw, parms: parms, resolve: { $0 })
        #expect(out == Data([1, 2, 3, 2, 3, 4]))
    }
    @Test func ascii() {
        #expect(Filters.asciiHexDecode(Data("48656C6C6F>".utf8)) == Data("Hello".utf8))
        #expect(Filters.ascii85Decode(Data("87cURD]i,\"Ebo80~>".utf8)) == Data("Hello World!".utf8))
    }
}

/// A minimal file writer for tests: classic xref table.
func makeClassicPDF(contents: String) -> Data {
    var out = Data()
    out.append("%PDF-1.4\n%\u{E2}\u{E3}\u{CF}\u{D3}\n")
    var offsets: [Int] = []
    let objects = [
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        "<< /Length \(contents.utf8.count) >>\nstream\n\(contents)\nendstream",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    for (i, body) in objects.enumerated() {
        offsets.append(out.count)
        out.append("\(i + 1) 0 obj\n\(body)\nendobj\n")
    }
    let xref = out.count
    out.append("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n")
    for o in offsets { out.append(String(format: "%010d 00000 n \n", o)) }
    out.append("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n")
    return out
}

/// The same document written with an object stream and a cross-reference stream.
func makeXrefStreamPDF(contents: String) -> Data {
    var out = Data()
    out.append("%PDF-1.5\n")
    // Objects 1,2,3,5 live in object stream 6; 4 (a stream) and 6 are direct.
    let inner = [
        (1, "<< /Type /Catalog /Pages 2 0 R >>"),
        (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 100] >>"),
        (3, "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>"),
        (5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
    ]
    var header = "", body = ""
    for (n, s) in inner { header += "\(n) \(body.utf8.count) "; body += s + " " }
    let objStmData = Filters.flateEncode(Data((header + body).utf8))
    var offsets: [Int: Int] = [:]
    offsets[6] = out.count
    out.append("6 0 obj\n<< /Type /ObjStm /N \(inner.count) /First \(header.utf8.count) /Length \(objStmData.count) /Filter /FlateDecode >>\nstream\n")
    out.append(objStmData); out.append("\nendstream\nendobj\n")
    offsets[4] = out.count
    out.append("4 0 obj\n<< /Length \(contents.utf8.count) >>\nstream\n\(contents)\nendstream\nendobj\n")
    // Xref stream (object 7): W [1 4 2], entries 0...7
    var rows = Data()
    func row(_ t: UInt8, _ f2: Int, _ f3: Int) {
        rows.append(t); var v = UInt32(f2).bigEndian; withUnsafeBytes(of: &v) { rows.append(contentsOf: $0) }
        rows.append(UInt8(f3 >> 8)); rows.append(UInt8(f3 & 0xFF))
    }
    let xrefOffset = out.count
    row(0, 0, 65535)
    for n in 1...7 {
        if let idx = inner.firstIndex(where: { $0.0 == n }) { row(2, 6, idx) }
        else if n == 7 { row(1, xrefOffset, 0) }
        else { row(1, offsets[n]!, 0) }
    }
    let xdata = Filters.flateEncode(rows)
    out.append("7 0 obj\n<< /Type /XRef /Size 8 /W [1 4 2] /Root 1 0 R /Filter /FlateDecode /Length \(xdata.count) >>\nstream\n")
    out.append(xdata); out.append("\nendstream\nendobj\n")
    out.append("startxref\n\(xrefOffset)\n%%EOF\n")
    return out
}

@Suite struct PDFFileTests {
    static let content = "BT /F1 12 Tf 20 50 Td (Hello) Tj ET"

    @Test(arguments: [false, true])
    func readsPagesAndContent(xrefStream: Bool) throws {
        let data = xrefStream ? makeXrefStreamPDF(contents: Self.content) : makeClassicPDF(contents: Self.content)
        let file = try PDFFile(data: data)
        #expect(file.usesXrefStream == xrefStream)
        #expect(!file.wasReconstructed)
        let pages = try file.pages()
        #expect(pages.count == 1)
        let streams = try file.contentStreams(of: pages[0])
        #expect(streams.count == 1)
        #expect(String(decoding: streams[0].data, as: UTF8.self) == Self.content)
        #expect(pages[0].resources["Font"]?["F1"] == .reference(ObjectRef(5)))
    }

    @Test func reconstructsWhenXrefIsBroken() throws {
        var data = makeClassicPDF(contents: Self.content)
        // Corrupt the startxref offset.
        let s = String(decoding: data, as: UTF8.self)
        let broken = s.replacingOccurrences(of: "startxref\n", with: "startxref\n99")
        data = Data(broken.utf8)
        let file = try PDFFile(data: data)
        #expect(file.wasReconstructed)
        #expect(try file.pages().count == 1)
    }

    @Test(arguments: [false, true])
    func incrementalUpdateReplacesContentAndKeepsOriginalBytes(xrefStream: Bool) throws {
        let original = xrefStream ? makeXrefStreamPDF(contents: Self.content) : makeClassicPDF(contents: Self.content)
        let file = try PDFFile(data: original)
        let page = try file.pages()[0]
        let ref = file.contentRefs(of: page)[0]
        var update = try IncrementalUpdate(file: file)
        let newContent = Data("BT /F1 12 Tf 20 50 Td (World) Tj ET".utf8)
        update.replace(ref, with: .stream(dict: ["Filter": .name("FlateDecode")], data: Filters.flateEncode(newContent)))
        let fontRef = update.add(.dictionary(["Type": .name("Font"), "Subtype": .name("Type1"), "BaseFont": .name("Courier")]))
        let updated = update.data()

        #expect(updated.starts(with: original), "the original bytes must be a prefix of the update")
        let reread = try PDFFile(data: updated)
        #expect(!reread.wasReconstructed)
        #expect(reread.usesXrefStream == xrefStream)
        let page2 = try reread.pages()[0]
        #expect(try reread.contentStreams(of: page2)[0].data == newContent)
        #expect(reread.resolve(.reference(fontRef))["BaseFont"] == .name("Courier"))
        // Untouched objects still resolve through the chained xref.
        #expect(reread.resolve(.reference(ObjectRef(5)))["BaseFont"] == .name("Helvetica"))
    }
}

@Suite struct ContentStreamTests {
    @Test func tokenizesOperationsWithExactRanges() {
        let src = "q 1 0 0 1 10 20 cm BT /F1 12 Tf (A) Tj [(B) -20 (C)] TJ ET 0 0 m 10 10 l S BI /W 1 /H 1 /CS /G /BPC 8 ID \u{7F} EI Q"
        let bytes = Array(src.utf8)
        let ops = ContentTokenizer.operations(in: bytes)
        #expect(ops.map(\.name) == ["q", "cm", "BT", "Tf", "Tj", "TJ", "ET", "m", "l", "S", "BI", "Q"])
        let tj = ops[4]
        #expect(String(decoding: bytes[tj.range], as: UTF8.self) == "(A) Tj")
        #expect(tj.operands == [.string(Data("A".utf8))])
        let bi = ops[10]
        #expect(String(decoding: bytes[bi.range], as: UTF8.self).hasPrefix("BI /W 1"))
        #expect(String(decoding: bytes[bi.range], as: UTF8.self).hasSuffix("EI"))
    }

    @Test func walkerMatchesPDFiumObjectRules() {
        // The font is graphics state: it persists across BT/ET, so only text
        // shown before any Tf is skipped (as PDFium does).
        let src = """
        BT (no font yet) Tj ET
        BT /F1 10 Tf 72 700 Td (Hello) Tj ( world) Tj 0 -12 Td (next) Tj ET
        0 0 m 100 100 l S
        0 0 m n
        10 10 50 50 re W n
        10 10 50 50 re f
        /Im1 Do /Fx1 Do /Sh1 sh
        """
        let ops = ContentTokenizer.operations(in: Array(src.utf8))
        let walker = ContentWalker(operations: ops,
                                   xobjectKind: { $0 == "Im1" ? "Image" : ($0 == "Fx1" ? "Form" : nil) },
                                   hasShading: { $0 == "Sh1" })
        #expect(walker.objects.map(\.kind) == [.text, .text, .text, .path, .path, .image, .form, .shading])
        // "Hello" is followed by " world" with no positioning operator between them.
        #expect(walker.objects[0].text?.continuesIntoNext == true)
        #expect(walker.objects[1].text?.continuesIntoNext == false)
        #expect(walker.objects[2].text?.fontSize == 10)
        #expect(walker.objects[0].text?.matrix.e == 72)
    }
}

/// Malformed input must never crash: truncated files, flipped bytes, garbage
/// content streams and garbage filter input all have to come back as a thrown
/// error or a (possibly empty) result.
@Suite struct ParserRobustnessTests {
    @Test func truncatedAndCorruptedFilesDoNotCrash() throws {
        let original = makeXrefStreamPDF(contents: "BT /F1 12 Tf 20 50 Td (Hello) Tj ET 0 0 m 50 50 l S")
        let classic = makeClassicPDF(contents: "BT /F1 12 Tf 20 50 Td (Hello) Tj ET")
        var survived = 0
        for base in [original, classic] {
            for cut in stride(from: 1, to: base.count, by: max(1, base.count / 60)) {
                _ = try? PDFFile(data: base.prefix(cut))
                survived += 1
            }
            var rng = SystemRandomNumberGenerator()
            for _ in 0..<200 {
                var bytes = [UInt8](base)
                for _ in 0..<Int.random(in: 1...8, using: &rng) {
                    bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
                }
                if let file = try? PDFFile(data: Data(bytes)) {
                    // Everything reachable must also be safe to walk.
                    if let pages = try? file.pages() {
                        for page in pages { _ = try? file.contentStreams(of: page) }
                    }
                }
                survived += 1
            }
        }
        #expect(survived > 0)
    }

    @Test func garbageContentAndFiltersDoNotCrash() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let bytes = (0..<Int.random(in: 0...400, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            let ops = ContentTokenizer.operations(in: bytes)
            _ = ContentWalker(operations: ops, xobjectKind: { _ in "Image" }, hasShading: { _ in true })
            _ = PathGeometry.parse(ops[...])
            _ = try? Filters.flateDecode(Data(bytes))
            _ = Filters.ascii85Decode(Data(bytes))
            _ = Filters.asciiHexDecode(Data(bytes))
            _ = Filters.runLengthDecode(Data(bytes))
            _ = try? LZW.decode(Data(bytes), earlyChange: true)
            _ = try? Filters.applyPredictor(Data(bytes), parms: ["Predictor": .integer(12), "Columns": .integer(Int.random(in: 0...9, using: &rng))], resolve: { $0 })
        }
        // Operator-shaped garbage too.
        let soup = "q 1 0 0 1 cm BT /F 0 Tf Tj TJ [ ] TJ ( Tj << /A >> BI /W x ID EI Q Q Q re f m l c v y h W n sh Do BT ET ET"
        let ops = ContentTokenizer.operations(in: Array(soup.utf8))
        _ = ContentWalker(operations: ops, xobjectKind: { _ in nil }, hasShading: { _ in false })
        #expect(!ops.isEmpty)
    }

    @Test func incrementalUpdateOnReconstructedFileStillReads() throws {
        var data = makeClassicPDF(contents: "BT /F1 12 Tf 20 50 Td (Hello) Tj ET")
        data = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "startxref\n", with: "startxref\n99").utf8)
        let file = try PDFFile(data: data)
        #expect(file.wasReconstructed)
        var update = try IncrementalUpdate(file: file)
        let page = try file.pages()[0]
        update.replace(file.contentRefs(of: page)[0], with: .stream(dict: [:], data: Data("BT /F1 12 Tf 20 50 Td (Bye) Tj ET".utf8)))
        let reread = try PDFFile(data: update.data())
        #expect(try reread.contentStreams(of: try reread.pages()[0])[0].data == Data("BT /F1 12 Tf 20 50 Td (Bye) Tj ET".utf8))
    }
}
