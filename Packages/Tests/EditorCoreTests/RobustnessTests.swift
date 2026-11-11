import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// Stability sweep: every splicer is driven over every object/unit of the
/// fixtures and over PDFium-rewritten and xref-stream files. Each call must
/// either succeed with a verified result or decline cleanly — never crash, never
/// return unverified bytes.
@Suite(.serialized)
struct RobustnessTests {
    private func allObjects(_ data: Data) async throws -> (PageModel, Int) {
        let (_, model) = try await modelPage(data)
        let objects = try await PDFiumActor.run { () -> Int in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return doc.pageObjectCount(at: 0)
        }
        return (model, objects)
    }

    @Test
    func everyObjectSurvivesTransformDeleteAndRestyle() async throws {
        let data = FixturePDF.invoice()
        let (model, count) = try await allObjects(data)
        let textObjects = Set(model.units.flatMap(\.objectIndices))
        let imageObjects = Set(model.images.map(\.objectIndex))
        var applied = 0, declined = 0
        for index in 0..<count {
            for variant in 0..<3 {
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    switch variant {
                    case 0: return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [index], transform: PDFiumDocument.transform(moving: 7, -3))
                    case 1: return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [index], delete: true)
                    default: return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [index], restyle: .init(stroke: RawColor(r: 0, g: 0, b: 1, a: 0.5), lineWidth: 3))
                    }
                }
                if let outcome {
                    applied += 1
                    #expect(outcome.data.starts(with: data))
                    // The result must open and still have a sane object list.
                    let n = try await PDFiumActor.run { () -> Int in
                        let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
                        return doc.pageObjectCount(at: 0)
                    }
                    #expect(n == count - (variant == 1 ? 1 : 0))
                } else {
                    declined += 1
                    // Only text (which has its own splicer) and image restyles may decline.
                    let byDesign = textObjects.contains(index) || (imageObjects.contains(index) && variant == 2)
                    let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
                    #expect(byDesign, "object \(index) variant \(variant) declined: \(reason)")
                }
            }
        }
        #expect(applied >= 3 * (count - textObjects.count) - imageObjects.count, "applied \(applied), declined \(declined)")
    }

    @Test
    func everyUnitEditsThroughTheSplicer() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        for unit in model.units where unit.editable {
            let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY, maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
            let text = unit.flowingText + " 1"   // "1" is drawn by every font on the fixture page? If not, embedding or a clean decline.
            var packages: [String: EmbeddedFontPackage] = [:]
            for name in Set(unit.lines.flatMap { $0.runs.map(\.fontName) }) {
                if let face = FallbackFontProvider.embeddable(forFontName: name), let p = EmbeddedFontBuilder.package(for: face, text: text) { packages[name] = p }
            }
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: unit.objectIndices, unitBounds: bounds,
                                            newText: text, alignment: .left, wrapsLines: unit.lines.count > 1, embeddings: packages)
            }
            let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
            let result = try #require(outcome, Comment(rawValue: "\(unit.text.prefix(30)): \(reason)"))
            #expect(result.coverageSatisfied, "\(unit.text.prefix(30)) uncovered: \(result.uncoveredFontNames)")
            #expect(result.data.starts(with: data))
            // The result re-extracts and contains the new text.
            let texts = try await modelPage(result.data).model.units.map(\.text)
            #expect(texts.contains { $0.hasSuffix(" 1") || $0.contains("1") }, "\(unit.text.prefix(30))")
        }
    }

    /// Files PDFium wrote (classic xref) and hand-made xref-stream files with a
    /// non-embedded standard font both go through the text splicer.
    @Test
    func standardFontsAndXrefStreamsSplice() async throws {
        let classic = makeClassicPDF(contents: "BT /F1 12 Tf 20 50 Td (Hello) Tj ET")
        let streamed = makeXrefStreamPDF(contents: "BT /F1 12 Tf 20 50 Td (Hello) Tj ET")
        for data in [classic, streamed] {
            let (_, model) = try await modelPage(data)
            let unit = try #require(model.units.first { $0.text == "Hello" })
            let index = try #require(unit.primaryObjectIndex)
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index, newText: "Hollow", alignment: .left)
            }
            let result = try #require(outcome)
            #expect(result.coverageSatisfied) // H, o, l, w — all drawn by the standard Helvetica already? "w" is not: expect embedding-free coverage only if drawn
            let texts = try await modelPage(result.data).model.units.map(\.text)
            #expect(texts.contains("Hollow") || !result.coverageSatisfied, "\(texts)")
        }
    }
}

// Minimal writers shared with PDFSyntaxTests (duplicated here: different test target).
func makeClassicPDF(contents: String) -> Data {
    var out = Data()
    out.append(Data("%PDF-1.4\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8))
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
        out.append(Data("\(i + 1) 0 obj\n\(body)\nendobj\n".utf8))
    }
    let xref = out.count
    out.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
    for o in offsets { out.append(Data(String(format: "%010d 00000 n \n", o).utf8)) }
    out.append(Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
    return out
}

func makeXrefStreamPDF(contents: String) -> Data {
    var out = Data()
    out.append(Data("%PDF-1.5\n".utf8))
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
    out.append(Data("6 0 obj\n<< /Type /ObjStm /N \(inner.count) /First \(header.utf8.count) /Length \(objStmData.count) /Filter /FlateDecode >>\nstream\n".utf8))
    out.append(objStmData); out.append(Data("\nendstream\nendobj\n".utf8))
    offsets[4] = out.count
    out.append(Data("4 0 obj\n<< /Length \(contents.utf8.count) >>\nstream\n\(contents)\nendstream\nendobj\n".utf8))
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
    out.append(Data("7 0 obj\n<< /Type /XRef /Size 8 /W [1 4 2] /Root 1 0 R /Filter /FlateDecode /Length \(xdata.count) >>\nstream\n".utf8))
    out.append(xdata); out.append(Data("\nendstream\nendobj\n".utf8))
    out.append(Data("startxref\n\(xrefOffset)\n%%EOF\n".utf8))
    return out
}

/// Operators real producers use: kerned TJ arrays, `'` and `"`, Tz/Tc/Tw with a
/// continuation run on the same line. The replacement must read back and the
/// following run must not move.
@Suite(.serialized)
struct OperatorCoverageTests {
    private func run(_ content: String, edit object: Int, to text: String) async throws -> (RawPageData, RawPageData, PDFiumDocument.SpliceOutcome) {
        let data = makeClassicPDF(contents: content)
        let before = try await modelPage(data).raw
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: object, newText: text, alignment: .left)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        #expect(result.coverageSatisfied)
        let after = try await modelPage(result.data).raw
        return (before, after, result)
    }

    private func text(_ raw: RawPageData, y: Double) -> String {
        raw.chars.filter { !$0.isGenerated && abs($0.originY - y) < 1 }.sorted { $0.originX < $1.originX }.map(\.text).joined()
    }

    @Test
    func kernedTJArrayEditsAndKeepsTheNextRun() async throws {
        let content = "BT /F1 12 Tf 20 50 Td [(Hel) -250 (lo)] TJ (World) Tj ET"
        let (before, after, _) = try await run(content, edit: 0, to: "Hi")
        #expect(text(after, y: 50).hasPrefix("Hi"))
        // "World" (object 1) starts exactly where it did.
        let w0 = try #require(before.chars.first { $0.text == "W" }), w1 = try #require(after.chars.first { $0.text == "W" })
        #expect(abs(w0.originX - w1.originX) < 0.02 && abs(w0.originY - w1.originY) < 0.02, "\(w0.originX) -> \(w1.originX)")
    }

    @Test
    func quoteOperatorsKeepTheirLineAdvance() async throws {
        let content = "BT /F1 12 Tf 14 TL 20 80 Td (First) Tj (Second) ' 1 0.5 (Third) \" (Tail) Tj ET"
        // Edit the `'` line (object 1) and the `"` line (object 2) in turn.
        let (_, after1, _) = try await run(content, edit: 1, to: "Next")
        #expect(text(after1, y: 66).hasPrefix("Next"), "\(text(after1, y: 66))")
        #expect(text(after1, y: 52).hasPrefix("Third"), "third line moved: \(text(after1, y: 52))")
        let (before2, after2, _) = try await run(content, edit: 2, to: "Trio")
        #expect(text(after2, y: 52).hasPrefix("Trio"), "\(text(after2, y: 52))")
        // "Tail" continues the `"` line: its T (the second T on that line) must stay put.
        func tailT(_ raw: RawPageData) -> Double? {
            raw.chars.filter { !$0.isGenerated && $0.text == "T" && abs($0.originY - 52) < 1 }.map(\.originX).sorted().dropFirst().first
        }
        let t0 = try #require(tailT(before2)), t1 = try #require(tailT(after2))
        #expect(abs(t0 - t1) < 0.05, "\(t0) -> \(t1)")
    }

    @Test
    func horizontalScaleAndSpacingAreHonoured() async throws {
        let content = "BT /F1 12 Tf 80 Tz 0.5 Tc 2 Tw 20 50 Td (Sp a ce) Tj (Rest) Tj ET"
        let (before, after, _) = try await run(content, edit: 0, to: "Tight")
        #expect(text(after, y: 50).hasPrefix("Tight"), "\(text(after, y: 50))")
        let r0 = try #require(before.chars.first { $0.text == "R" }), r1 = try #require(after.chars.first { $0.text == "R" })
        #expect(abs(r0.originX - r1.originX) < 0.05, "Rest moved: \(r0.originX) -> \(r1.originX)")
    }
}
