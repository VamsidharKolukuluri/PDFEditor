import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// M7: a single-run edit is written as an incremental update that rewrites only
/// the showing operator of the edited object. The original file is a byte prefix
/// of the result and nothing else on the page moves.
@Suite(.serialized)
struct SpliceTests {
    private func splice(_ data: Data, unitText: String, newText: String,
                        alignment: PDFiumDocument.TextAlignmentHint = .left) async throws -> (PDFiumDocument.SpliceOutcome?, TextUnit) {
        let (_, model) = try await modelPage(data)
        let unit = try #require(model.units.first { $0.text == unitText })
        let index = try #require(unit.primaryObjectIndex)
        let outcome = try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index,
                                              newText: newText, alignment: alignment)
        }
        return (outcome, unit)
    }

    private func glyphs(_ data: Data) async throws -> [(String, Double, Double)] {
        let raw = try await modelPage(data).raw
        return raw.chars.filter { !$0.isGenerated }.map { ($0.text, $0.originX, $0.originY) }
    }

    @Test
    func tableCellEditIsAnIncrementalUpdate() async throws {
        let data = FixturePDF.invoice()
        let (outcome, cell) = try await splice(data, unitText: "R2C2", newText: "Total 123")
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        #expect(result.data.starts(with: data), "original bytes must be untouched")
        #expect(result.data.count - data.count < 2000, "update should be small: \(result.data.count - data.count) bytes")

        let before = try await glyphs(data), after = try await glyphs(result.data)
        let (_, model) = try await modelPage(result.data)
        #expect(model.units.contains { $0.text == "Total 123" })
        #expect(!model.units.contains { $0.text == "R2C2" })
        // Every glyph outside the edited cell is exactly where it was.
        let outsideBefore = before.filter { !($0.2 > cell.bounds.minY - 1 && $0.2 < cell.bounds.maxY + 1 && $0.1 > cell.bounds.minX - 1 && $0.1 < cell.bounds.maxX + 40) }
        let outsideAfter = after.filter { !($0.2 > cell.bounds.minY - 1 && $0.2 < cell.bounds.maxY + 1 && $0.1 > cell.bounds.minX - 1 && $0.1 < cell.bounds.maxX + 40) }
        #expect(outsideBefore.count == outsideAfter.count)
        for (b, a) in zip(outsideBefore, outsideAfter) {
            #expect(b.0 == a.0 && abs(b.1 - a.1) < 0.01 && abs(b.2 - a.2) < 0.01, "\(b) -> \(a)")
        }
        // The new text starts exactly where the old did.
        let oldStart = try #require(before.first { $0.0 == "R" && abs($0.2 - cell.lines[0].baselineY) < 0.5 && $0.1 > 200 })
        let newStart = try #require(after.first { $0.0 == "T" && abs($0.2 - cell.lines[0].baselineY) < 0.5 && $0.1 > 200 })
        #expect(abs(oldStart.1 - newStart.1) < 0.01)
    }

    @Test
    func centredHeadingStaysCentred() async throws {
        let data = FixturePDF.invoice()
        let (outcome, title) = try await splice(data, unitText: "Quarterly Report", newText: "Report", alignment: .center)
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        let after = try await glyphs(result.data)
        let line = after.filter { abs($0.2 - title.lines[0].baselineY) < 0.5 }.sorted { $0.1 < $1.1 }
        #expect(line.map(\.0).joined().replacingOccurrences(of: " ", with: "") == "Report")
        let oldCenter = (title.bounds.minX + title.bounds.maxX) / 2
        let newCenter = (line.first!.1 + line.last!.1) / 2
        // Centre of glyph origins vs centre of ink bounds differ by half a glyph; allow that.
        #expect(abs(newCenter - oldCenter) < 8, "centre moved from \(oldCenter) to \(newCenter)")
    }

    @Test
    func unsupportedCharactersAreReportedNotWritten() async throws {
        let data = FixturePDF.invoice()
        let (outcome, _) = try await splice(data, unitText: "R2C2", newText: "Zürich")
        let result = try #require(outcome)
        #expect(!result.coverageSatisfied)
        #expect(result.data == data)
    }

    @Test
    func rendersIdenticallyOutsideTheCell() async throws {
        let data = FixturePDF.invoice()
        let (outcome, cell) = try await splice(data, unitText: "R1C1", newText: "C1R1")
        let result = try #require(outcome)
        func render(_ d: Data) async throws -> [UInt8] {
            let image = try await PDFiumActor.run { () -> CGImage in
                let doc = try PDFiumDocument(data: d); defer { doc.close() }
                return try doc.renderPage(at: 0, pixelWidth: 1190, pixelHeight: 1684, scale: 2).cgImage
            }
            var buf = [UInt8](repeating: 0, count: 1190 * 1684 * 4)
            let ctx = CGContext(data: &buf, width: 1190, height: 1684, bitsPerComponent: 8, bytesPerRow: 1190 * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1190, height: 1684))
            return buf
        }
        let a = try await render(data), b = try await render(result.data)
        var diffs = 0
        for y in 0..<1684 {
            let pageY = 842 - Double(y) / 2
            for x in 0..<1190 {
                let pageX = Double(x) / 2
                if pageX > cell.bounds.minX - 3 && pageX < cell.bounds.maxX + 3 && pageY > cell.bounds.minY - 3 && pageY < cell.bounds.maxY + 3 { continue }
                let i = (y * 1190 + x) * 4
                if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] { diffs += 1 }
            }
        }
        #expect(diffs == 0, "\(diffs) pixels differ outside the cell")
    }
}

@Suite(.serialized)
struct SpliceSiblingTests {
    /// The amount shares its line with "Total due:". Splicing the amount must
    /// leave the label's glyphs exactly in place (no re-pinning involved).
    @Test
    func editingAmountLeavesLabelExact() async throws {
        let data = FixturePDF.invoice()
        let raw = try await modelPage(data).raw
        let amountIdx = try #require(raw.chars.first { $0.text == "$" }?.textObjectIndex)
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: amountIdx,
                                              newText: "$1,520.00", alignment: .left)
        }
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        let after = try await modelPage(result.data).raw
        let line = { (r: RawPageData) in r.chars.filter { !$0.isGenerated && abs($0.originY - 690) < 1 }.sorted { $0.originX < $1.originX } }
        let before = line(raw), edited = line(after)
        #expect(edited.map(\.text).joined().replacingOccurrences(of: " ", with: "") == "Totaldue:$1,520.00")
        for (b, a) in zip(before.prefix(10), edited.prefix(10)) {
            #expect(b.text == a.text && abs(b.originX - a.originX) < 0.01, "\(b.text)@\(b.originX) -> \(a.text)@\(a.originX)")
        }
    }

    /// Files PDFium itself wrote (after a regenerating edit) splice too, and a
    /// second splice chains onto the first update.
    @Test
    func splicesChainAndAcceptPDFiumOutput() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let r1c1 = try #require(model.units.first { $0.text == "R1C1" })
        // 1. Regenerating engine edit (PDFium writes the whole file).
        let regenerated = try await applyUnitEdit(data, unit: r1c1, newText: "C1R1")
        let step1 = try #require(regenerated.data)
        // 2. Splice on top of PDFium's output.
        func spliceCell(_ d: Data, _ text: String, _ newText: String) async throws -> Data {
            let (_, m) = try await modelPage(d)
            let unit = try #require(m.units.first { $0.text == text })
            let index = try #require(unit.primaryObjectIndex)
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                let doc = try PDFiumDocument(data: d); defer { doc.close() }
                return try doc.splicingTextObject(originalData: d, pageIndex: 0, objectIndex: index, newText: newText, alignment: .left)
            }
            let result = try #require(outcome, "splice returned nil for \(text)")
            #expect(result.coverageSatisfied)
            #expect(result.data.starts(with: d))
            return result.data
        }
        let step2 = try await spliceCell(step1, "R2C2", "C2R2")
        let step3 = try await spliceCell(step2, "R3C3", "C3R3")
        let texts = try await modelPage(step3).model.units.map(\.text)
        for expected in ["C1R1", "C2R2", "C3R3", "R1C2", "R2C1"] { #expect(texts.contains(expected), "\(texts)") }
    }
}

/// Slice 2 of M7: when the original font can't draw the text (or the user picked
/// a family), the splicer writes its own subset font objects into the update.
@Suite(.serialized)
struct SpliceEmbeddingTests {
    private func spliceWithFont(_ data: Data, unitText: String, newText: String, family: String? = nil) async throws -> (PDFiumDocument.SpliceOutcome?, TextUnit) {
        let (_, model) = try await modelPage(data)
        let unit = try #require(model.units.first { $0.text == unitText })
        let index = try #require(unit.primaryObjectIndex)
        let fontName = unit.lines[0].runs[0].fontName
        let face = try #require(family.map { FallbackFontProvider.embeddable(family: $0, matching: fontName) }
                                ?? FallbackFontProvider.embeddable(forFontName: fontName))
        let package = try #require(EmbeddedFontBuilder.package(for: face, text: newText))
        let outcome = try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index, newText: newText,
                                              alignment: .left, embedding: package, preferEmbedding: family != nil)
        }
        return (outcome, unit)
    }

    private func ink(_ data: Data, in bounds: EdgeRect) async throws -> Int {
        let image = try await PDFiumActor.run { () -> CGImage in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.renderPage(at: 0, pixelWidth: 1190, pixelHeight: 1684, scale: 2).cgImage
        }
        var buf = [UInt8](repeating: 0, count: 1190 * 1684 * 4)
        let ctx = CGContext(data: &buf, width: 1190, height: 1684, bitsPerComponent: 8, bytesPerRow: 1190 * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1190, height: 1684))
        var count = 0
        for y in Int((842 - bounds.maxY) * 2)..<Int((842 - bounds.minY) * 2) {
            for x in Int(bounds.minX * 2)..<Int((bounds.minX + 120) * 2) where buf[(y * 1190 + x) * 4] < 128 { count += 1 }
        }
        return count
    }

    @Test
    func missingCharactersUseAnEmbeddedSubset() async throws {
        let data = FixturePDF.invoice()
        let (outcome, cell) = try await spliceWithFont(data, unitText: "R2C2", newText: "Zürich 2026")
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        #expect(result.data.starts(with: data))
        #expect(result.data.count - data.count < 80_000, "update is \(result.data.count - data.count) bytes")
        let (raw, model) = try await modelPage(result.data)
        #expect(model.units.contains { $0.text == "Zürich 2026" }, "\(model.units.map(\.text))")
        // The cell draws real ink (not boxes/blank) and the neighbours are untouched.
        #expect(try await ink(result.data, in: cell.bounds) > 200)
        let others = raw.chars.filter { !$0.isGenerated && $0.text == "R" && abs($0.originY - cell.lines[0].baselineY) < 0.5 }
        #expect(others.count == 2) // R2C1 and R2C3 still there
    }

    @Test
    func familyPickEmbedsThatFamilyAsASubset() async throws {
        let data = FixturePDF.invoice()
        let (outcome, cell) = try await spliceWithFont(data, unitText: "R3C3", newText: "Georgia", family: "Georgia")
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        #expect(result.data.count - data.count < 60_000, "update is \(result.data.count - data.count) bytes")
        let (raw, model) = try await modelPage(result.data)
        #expect(model.units.contains { $0.text == "Georgia" })
        let g = try #require(raw.chars.first { !$0.isGenerated && $0.text == "G" && abs($0.originY - cell.lines[0].baselineY) < 0.5 })
        #expect(g.fontName.contains("Georgia"), Comment(rawValue: g.fontName))
        #expect(try await ink(result.data, in: cell.bounds) > 200)
        // The text after this operator in the stream still uses its own font: the
        // next cell on the page must read and sit exactly as before.
        let before = try await modelPage(data).raw.chars.filter { !$0.isGenerated && $0.text == "l" }
        let after = raw.chars.filter { !$0.isGenerated && $0.text == "l" }
        #expect(before.count == after.count)
    }

    @Test
    func cffFamilyEmbedsWhenInstalled() async throws {
        guard FallbackFontProvider.embeddable(family: "SF Mono", matching: "Helvetica")?.isCFF == true else { return }
        let data = FixturePDF.invoice()
        let (outcome, cell) = try await spliceWithFont(data, unitText: "R3C2", newText: "mono 42", family: "SF Mono")
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        let (_, model) = try await modelPage(result.data)
        #expect(model.units.contains { $0.text == "mono 42" })
        #expect(try await ink(result.data, in: cell.bounds) > 200)
    }
}

/// Encrypted files: the splicer decrypts with the document password and
/// encrypts what it writes, so the result opens with the same password.
@Suite(.serialized)
struct EncryptedSpliceTests {
    @Test
    func protectedFileSplicesAndStaysProtected() async throws {
        let data = protectedFixture(password: "s3cret")
        let (_, model) = try await PDFiumActor.run { () -> (RawPageData, PageModel) in
            let doc = try PDFiumDocument(data: data, password: "s3cret"); defer { doc.close() }
            let raw = doc.extractPage(at: 0)
            return (raw, PageModelBuilder.build(from: raw))
        }
        let unit = try #require(model.units.first { $0.text.contains("Secret") })
        let index = try #require(unit.primaryObjectIndex)
        // PDFSyntax reads it with the password…
        let file = try PDFFile(data: data, password: "s3cret")
        #expect(file.isEncrypted && file.security != nil)
        let content = try file.contentStreams(of: try file.pages()[0])[0].data
        #expect(String(decoding: content, as: UTF8.self).contains("Tj") || String(decoding: content, as: UTF8.self).contains("TJ"))
        #expect(throws: PDFSyntaxError.encrypted) { try PDFFile(data: data, password: "wrong") }

        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
            let doc = try PDFiumDocument(data: data, password: "s3cret"); defer { doc.close() }
            return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index, newText: "Secret 4321", alignment: .left)
        }
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        #expect(result.data.starts(with: data))
        // Still protected: no password fails, the right one shows the edit.
        let opensWithoutPassword = await PDFiumActor.run { () -> Bool in
            guard let doc = try? PDFiumDocument(data: result.data) else { return false }
            doc.close(); return true
        }
        #expect(!opensWithoutPassword)
        let texts = try await PDFiumActor.run { () -> [String] in
            let doc = try PDFiumDocument(data: result.data, password: "s3cret"); defer { doc.close() }
            return PageModelBuilder.build(from: doc.extractPage(at: 0)).units.map(\.text)
        }
        #expect(texts.contains("Secret 4321"), "\(texts)")
    }
}

/// A one-page PDF protected by a user password (RC4/AES as CoreGraphics writes it).
func protectedFixture(password: String) -> Data {
    withSerializedPDFContext {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data)!
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let info: [CFString: Any] = [kCGPDFContextUserPassword: password, kCGPDFContextOwnerPassword: password]
        let ctx = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary)!
        ctx.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "Secret 1234" as CFString, attrs as CFDictionary)!)
        ctx.textPosition = CGPoint(x: 72, y: 700)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }
}

/// Repeated edits reuse a subset the editor already wrote when it covers the
/// glyphs, instead of embedding another copy.
@Suite(.serialized)
struct FontReuseTests {
    @Test
    func secondEditReusesTheFirstEditsFont() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell1 = try #require(model.units.first { $0.text == "R2C1" })
        let cell2 = try #require(model.units.first { $0.text == "R3C1" })
        let fontName = cell1.lines[0].runs[0].fontName
        let face = try #require(FallbackFontProvider.embeddable(forFontName: fontName))
        // First edit needs ü and ö; second needs only ü (a subset) — same face.
        let p1 = try #require(EmbeddedFontBuilder.package(for: face, text: "Zürich Köln"))
        let p2 = try #require(EmbeddedFontBuilder.package(for: face, text: "Zürich"))
        let index1 = try #require(cell1.primaryObjectIndex)
        let first = try #require(try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index1,
                                              newText: "Zürich Köln", alignment: .left, embedding: p1)
        })
        #expect(first.usedEmbedding && first.fonts.count == 1)
        let (_, model2) = try await modelPage(first.data)
        let cell2b = try #require(model2.units.first { $0.text == "R3C1" })
        let index2 = try #require(cell2b.primaryObjectIndex)
        let firstFonts = first.fonts
        let second = try #require(try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
            let doc = try PDFiumDocument(data: first.data); defer { doc.close() }
            return try doc.splicingTextObject(originalData: first.data, pageIndex: 0, objectIndex: index2,
                                              newText: "Zürich", alignment: .left, embedding: p2, existingFonts: firstFonts)
        })
        #expect(second.usedEmbedding)
        #expect(second.fonts.first?.resourceName == first.fonts.first?.resourceName)
        #expect(second.data.count - first.data.count < 1500, "second update is \(second.data.count - first.data.count) bytes — font re-embedded?")
        let texts = try await modelPage(second.data).model.units.map(\.text)
        #expect(texts.contains("Zürich Köln") && texts.contains("Zürich"), "\(texts)")
        _ = cell2
    }
}
