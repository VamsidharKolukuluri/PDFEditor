import CoreGraphics
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit

/// Groups a page's non-generated characters by their owning text object.
private func charsByObject(_ raw: RawPageData) -> [Int: String] {
    var byObject: [Int: String] = [:]
    for ch in raw.chars where !ch.isGenerated {
        byObject[ch.textObjectIndex, default: ""] += ch.text
    }
    return byObject
}

@Suite(.serialized)
struct EditEngineTests {

    /// Test 2 + Test 6: editing a standalone text object reuses its own font and
    /// leaves every other object exact (same text and first-glyph origin).
    @Test
    func editReusesOriginalFontAndLeavesNeighboursExact() async throws {
        let data = FixturePDF.invoice()

        let raw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        // Edit the standalone monospace line "...42;" -> "...24;" (all chars in
        // this object's own embedded subset).
        let monoObjIndex = try #require(charsByObject(raw).first { $0.value == "let answer = 42;" }?.key)

        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ReplaceOutcome in
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            return try doc.replacingTextObject(pageIndex: 0, objectIndex: monoObjIndex, newText: "let answer = 24;")
        }
        #expect(outcome.usedOriginalFont == true)

        let editedRaw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: outcome.data)
            defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        let editedModel = PageModelBuilder.build(from: editedRaw)

        // The edited line changed; the old text is gone.
        let allEditedObjectTexts = charsByObject(editedRaw).values
        #expect(allEditedObjectTexts.contains("let answer = 24;"))
        #expect(!allEditedObjectTexts.contains("let answer = 42;"))

        // Test 6: every untouched line reads the same and starts at the same origin.
        // (Lines are compared, not objects: the fidelity guard may pin a drifting
        // object into per-glyph objects, which renders identically.)
        let editedLines = Dictionary(
            editedModel.units.flatMap(\.lines).map { ($0.text, ($0.runs.first?.minX ?? 0, $0.baselineY)) },
            uniquingKeysWith: { a, _ in a })
        let originalLines = Dictionary(
            PageModelBuilder.build(from: raw).units.flatMap(\.lines).map { ($0.text, ($0.runs.first?.minX ?? 0, $0.baselineY)) },
            uniquingKeysWith: { a, _ in a })
        for key in ["Quarterly Report", "Total due: $1,250.00", "Prepared for Acme Corporation", "R2C2", "R3C3"] {
            let before = try #require(originalLines[key], "missing \(key) before")
            let after = try #require(editedLines[key], "missing \(key) after edit; lines: \(editedLines.keys.sorted())")
            #expect(abs(before.0 - after.0) < 0.1 && abs(before.1 - after.1) < 0.1, "\(key) shifted")
        }

        // Structure survives.
        #expect(editedModel.units.filter { $0.kind == .tableCell }.count == 9)
        #expect(editedModel.images.count == 1)
        #expect(editedModel.shapes.count == 2)
        #expect(editedModel.rules.count == raw.paths.flatMap(\.horizontalRules).count)
    }

    /// A no-op edit (same text) creates no change — test 9's engine half.
    @Test
    func noopEditLeavesTextUnchanged() async throws {
        let data = FixturePDF.invoice()
        let raw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        let before = charsByObject(raw).values.sorted()
        // (No-op detection lives in the planner — Milestone 3 continued. Here we
        // confirm the baseline extraction is stable across a reopen.)
        let reopened = try await PDFiumActor.run { () -> [String] in
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            let saved = try doc.saveToData()
            let doc2 = try PDFiumDocument(data: saved)
            defer { doc2.close() }
            return charsByObject(doc2.extractPage(at: 0)).values.sorted()
        }
        #expect(reopened == before)
    }
}

@Suite(.serialized)
struct GenerateContentCharacterization {
    /// Documents that `FPDFPage_GenerateContent` on its own (no object changes)
    /// preserves glyph positions exactly — the neighbour-shift seen on edits
    /// comes from re-encoding an adjacent run, not from GenerateContent itself.
    @Test
    func generateContentAloneIsFaithful() async throws {
        let data = FixturePDF.invoice()
        let (original, afterRegen) = try await PDFiumActor.run { () -> (Double, Double) in
            func colonX(_ raw: RawPageData) -> Double {
                raw.chars.first { $0.text == ":" && $0.originY > 685 && $0.originY < 695 }?.originX ?? -1
            }
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            let before = colonX(doc.extractPage(at: 0))
            let regen = try doc.regenerateOnly(pageIndex: 0)
            let doc2 = try PDFiumDocument(data: regen)
            defer { doc2.close() }
            return (before, colonX(doc2.extractPage(at: 0)))
        }
        #expect(abs(original - afterRegen) < 0.01)
    }
}

@Suite(.serialized)
struct PathColorCharacterization {
    @Test
    func headerBandColourSurvivesEdit() async throws {
        let data = FixturePDF.invoice()
        func bandColor(_ pdf: Data) async throws -> (r: Int, g: Int, b: Int) {
            try await PDFiumActor.run {
                let doc = try PDFiumDocument(data: pdf); defer { doc.close() }
                let img = try doc.renderPage(at: 0, pixelWidth: 595, pixelHeight: 842, scale: 1).cgImage
                return samplePixel(img, x: 300, y: 20)
            }
        }
        let original = try await bandColor(data)

        let regen = try await PDFiumActor.run { () -> Data in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.regenerateOnly(pageIndex: 0)
        }
        let afterRegen = try await bandColor(regen)

        let raw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        let monoIdx = try #require(charsByObject(raw).first { $0.value == "let answer = 42;" }?.key)
        let edited = try await PDFiumActor.run { () -> Data in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.replacingTextObject(pageIndex: 0, objectIndex: monoIdx, newText: "let answer = 24;").data
        }
        let afterEdit = try await bandColor(edited)

        print("BANDCOLOR original=\(original) afterRegen=\(afterRegen) afterEdit=\(afterEdit)")
        #expect(afterEdit.b > 100, "header band fill lost after edit: \(afterEdit)")
    }
}

func samplePixel(_ image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
    let w = image.width, h = image.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let i = (y * w + x) * 4
    return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2]))
}

@Suite(.serialized)
struct SharedShowingEditTests {
    /// Test 11: editing one run of a kerned multi-run line leaves the adjacent run
    /// exactly in place (re-emitted pinned).
    @Test
    func editingAmountLeavesLabelExact() async throws {
        let data = FixturePDF.invoice()
        func colonX(_ raw: RawPageData) -> Double? {
            raw.chars.first { $0.text == ":" && $0.originY > 685 && $0.originY < 695 }?.originX
        }
        let raw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        let origColon = try #require(colonX(raw))
        let amountIdx = try #require(raw.chars.first { $0.text == "$" }?.textObjectIndex)

        let edited = try await PDFiumActor.run { () -> Data in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.replacingTextObject(pageIndex: 0, objectIndex: amountIdx, newText: "$1,520.00").data
        }
        let editedRaw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: edited); defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        // Visual fidelity: the adjacent "Total due:" run did NOT shift (its colon
        // stays at the original x). This is the key test-11 guarantee.
        let editedColon = try #require(colonX(editedRaw))
        #expect(abs(editedColon - origColon) < 0.1, "label shifted: \(origColon) -> \(editedColon)")

        // The new amount is present and the old one gone.
        let lineGlyphs = editedRaw.chars
            .filter { !$0.isGenerated && $0.originY > 685 && $0.originY < 695 }
            .sorted { $0.originX < $1.originX }.map(\.text).joined()
        #expect(lineGlyphs.contains("$1,520.00"))
        #expect(!lineGlyphs.contains("1,250"))
        // Label glyphs survive (inter-word spaces of a re-emitted run aren't glyphs
        // in a subset font — see QA.md; positions are exact, extracted text is
        // space-collapsed for such lines).
        #expect(lineGlyphs.replacingOccurrences(of: " ", with: "").contains("Totaldue:"))
    }
}

@Suite(.serialized)
struct FallbackEmbeddingTests {
    /// Test 3: editing the title to text with characters outside the embedded
    /// subset falls back to an embedded installed font and stays centred.
    @Test
    func missingCharactersFallBackAndStayCentred() async throws {
        let data = FixturePDF.invoice()
        let raw = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        let titleChar = try #require(raw.chars.first { $0.text == "Q" })
        let titleIdx = titleChar.textObjectIndex
        let fontName = titleChar.fontName

        // "Zonal Report 2026" needs Z, 2, 0, 6 — not in the title subset.
        let fallback = try #require(FallbackFontProvider.embeddable(forFontName: fontName),
                                    "no embeddable fallback for \(fontName)")
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ReplaceOutcome in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.replacingTextObject(
                pageIndex: 0, objectIndex: titleIdx, newText: "Zonal Report 2026",
                alignment: .center, fallbackFontData: fallback.data
            )
        }
        #expect(outcome.coverageSatisfied == true)
        #expect(outcome.usedOriginalFont == false)

        let edited = try await PDFiumActor.run { () -> RawPageData in
            let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
            return doc.extractPage(at: 0)
        }
        let model = PageModelBuilder.build(from: edited)
        let title = try #require(model.units.first { $0.text.contains("Zonal") })
        #expect(title.text == "Zonal Report 2026")
        // Stays centred within 1.5 pt of the page centre.
        #expect(abs(title.bounds.midX - edited.width / 2) < 1.5, "centre off: \(title.bounds.midX)")
    }
}

/// Editing one table cell and then its neighbour, the way the app does it
/// (original font first, then the matched fallback). PDFium reads back a cell
/// followed on the same baseline by another cell with a generated trailing space;
/// that must not count as "no font can draw this".
@Suite(.serialized)
struct ConsecutiveCellEditTests {
    private func editCell(_ data: Data, _ text: String, to newText: String) async throws -> Data {
        let model = try await modelPage(data).model
        let cell = try #require(model.units.first { $0.text == text })
        let objectIndex = try #require(cell.primaryObjectIndex)
        let fallback = FallbackFontProvider.embeddable(forFontName: cell.lines[0].runs[0].fontName)
        for fontData in [nil, fallback?.data] {
            let outcome = try await PDFiumActor.run {
                let doc = try PDFiumDocument(data: data)
                defer { doc.close() }
                return try doc.replacingTextObject(pageIndex: 0, objectIndex: objectIndex, newText: newText,
                                                   alignment: .left, fallbackFontData: fontData)
            }
            if outcome.coverageSatisfied { return outcome.data }
        }
        Issue.record("no font covered '\(newText)' in \(text)")
        return data
    }

    @Test
    func neighbouringCellsEditOneAfterAnother() async throws {
        var data = FixturePDF.invoice()
        data = try await editCell(data, "R3C1", to: "One")
        data = try await editCell(data, "R3C2", to: "Two")
        data = try await editCell(data, "R3C3", to: "Three")
        let texts = try await modelPage(data).model.units.map(\.text)
        for expected in ["One", "Two", "Three", "R2C1", "R2C2"] {
            #expect(texts.contains(expected), "missing \(expected) in \(texts)")
        }
    }
}
