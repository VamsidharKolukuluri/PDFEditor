import CoreGraphics
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// M7 slice 3: multi-object units (paragraphs, mixed-style lines) through the
/// splicer. The original bytes stay a prefix; untouched glyphs don't move.
@Suite(.serialized)
struct SpliceUnitTests {
    private func spliceUnit(_ data: Data, unit: TextUnit, newText: String, alignment: PDFiumDocument.UnitAlignment = .left,
                            embeddings: [String: EmbeddedFontPackage] = [:], preferEmbedding: Bool = false) async throws -> PDFiumDocument.UnitSpliceOutcome? {
        let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY, maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        return try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: unit.objectIndices, unitBounds: bounds,
                                        newText: newText, alignment: alignment, wrapsLines: unit.lines.count > 1,
                                        embeddings: embeddings, preferEmbedding: preferEmbedding)
        }
    }

    /// Fallback packages for every font of a unit, as the app builds them.
    private func embeddings(for unit: TextUnit, text: String) throws -> [String: EmbeddedFontPackage] {
        var result: [String: EmbeddedFontPackage] = [:]
        for name in Set(unit.lines.flatMap { $0.runs.map(\.fontName) }) {
            let face = try #require(FallbackFontProvider.embeddable(forFontName: name))
            result[name] = try #require(EmbeddedFontBuilder.package(for: face, text: text))
        }
        return result
    }

    private func glyphs(_ data: Data) async throws -> [(text: String, x: Double, y: Double, font: String)] {
        try await modelPage(data).raw.chars.filter { !$0.isGenerated }.map { ($0.text, $0.originX, $0.originY, $0.fontName) }
    }

    /// Test 5 + 6 via splice: the paragraph grows, re-wraps inside its right
    /// edge at the same pitch, gains a line; every glyph outside it is untouched.
    @Test
    func growingParagraphReflowsLosslessly() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let newText = paragraph.flowingText + " Totals exclude intercompany transfers."
        let result = try await spliceUnit(data, unit: paragraph, newText: newText, embeddings: embeddings(for: paragraph, text: newText))
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let outcome = try #require(result, Comment(rawValue: reason))
        #expect(outcome.coverageSatisfied, "\(outcome.uncoveredFontNames)")
        #expect(outcome.data.starts(with: data))
        #expect(outcome.lineDelta == 1)

        let (raw, newModel) = try await modelPage(outcome.data)
        let edited = try #require(newModel.units.first { $0.kind == .paragraph && $0.text.contains("intercompany") })
        // The model may now merge the grown paragraph with the line below it, so
        // look only at lines inside the paragraph's (grown) area.
        let originalPitch = paragraph.lines[0].baselineY - paragraph.lines[1].baselineY
        let body = edited.lines.filter { $0.baselineY > paragraph.bounds.minY - Double(outcome.lineDelta) * originalPitch - 2 }
        #expect(body.count == paragraph.lines.count + outcome.lineDelta, "\(edited.lines.map(\.text))")
        #expect(body.allSatisfy { $0.maxX <= paragraph.bounds.maxX + 0.5 })
        let pitches = zip(body, body.dropFirst()).map { $0.baselineY - $1.baselineY }
        #expect(pitches.allSatisfy { abs($0 - originalPitch) < 0.05 }, "\(pitches)")

        // Outside the paragraph nothing moved (page-wide, exact).
        let before = try await glyphs(data), after = try await glyphs(outcome.data)
        let grown = Double(outcome.lineDelta) * originalPitch
        let outside = { (g: (text: String, x: Double, y: Double, font: String)) in
            !(g.y > paragraph.bounds.minY - grown - 2 && g.y < paragraph.bounds.maxY + 2)
        }
        let b = before.filter(outside), a = after.filter(outside)
        #expect(b.count == a.count)
        for (x, y) in zip(b, a) { #expect(x.text == y.text && abs(x.x - y.x) < 0.01 && abs(x.y - y.y) < 0.01, "\(x) -> \(y)") }
        // The first line was not changed: its glyphs are exactly where they were.
        let firstBefore = before.filter { abs($0.y - paragraph.lines[0].baselineY) < 0.5 }
        let firstAfter = after.filter { abs($0.y - paragraph.lines[0].baselineY) < 0.5 }
        #expect(firstBefore.count == firstAfter.count)
        for (x, y) in zip(firstBefore, firstAfter) { #expect(abs(x.x - y.x) < 0.01) }
        _ = raw
    }

    /// Test 4 via splice: the mixed line keeps its bold red amount when the
    /// label is edited, with the amount's colour and font intact.
    @Test
    func mixedStylesSurvive() async throws {
        let data = FixturePDF.invoice()
        let (raw0, model) = try await modelPage(data)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })
        let outcome = try #require(try await spliceUnit(data, unit: total, newText: "Amount due: $1,250.00"))
        #expect(outcome.coverageSatisfied, "\(outcome.uncoveredFontNames)")
        #expect(outcome.data.starts(with: data))
        let (raw, newModel) = try await modelPage(outcome.data)
        #expect(newModel.units.contains { $0.text == "Amount due: $1,250.00" }, "\(newModel.units.map(\.text))")
        let y = total.lines[0].baselineY
        let dollar = try #require(raw.chars.first { !$0.isGenerated && $0.text == "$" && abs($0.originY - y) < 0.5 })
        let dollar0 = try #require(raw0.chars.first { !$0.isGenerated && $0.text == "$" && abs($0.originY - y) < 0.5 })
        #expect(dollar.fontName == dollar0.fontName)
        #expect(dollar.fill == dollar0.fill, "\(dollar.fill) vs \(dollar0.fill)")
        let a = try #require(raw.chars.first { !$0.isGenerated && $0.text == "A" && abs($0.originY - y) < 0.5 })
        #expect(!a.fontName.contains("Bold"))
        #expect(a.fill == raw0.chars.first { !$0.isGenerated && $0.text == "T" && abs($0.originY - y) < 0.5 }?.fill)
    }

    /// A no-op edit reports no change and no data.
    @Test
    func noOpEditChangesNothing() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let outcome = try #require(try await spliceUnit(data, unit: paragraph, newText: paragraph.flowingText))
        #expect(outcome.isNoOp)
        #expect(outcome.data == data)
    }

    /// Characters no available font draws are reported, not written.
    @Test
    func uncoveredCharactersAreReported() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let outcome = try #require(try await spliceUnit(data, unit: paragraph, newText: paragraph.flowingText + " 漢字"))
        #expect(!outcome.coverageSatisfied)
        #expect(outcome.uncoveredFontNames.count == 1)
        #expect(outcome.data == data)
    }

    /// With an embedded package the paragraph can gain characters its subset
    /// font never had.
    @Test
    func paragraphUsesEmbeddedSubsetForNewCharacters() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let newText = paragraph.flowingText + " Zürich office excluded."
        let result = try await spliceUnit(data, unit: paragraph, newText: newText, embeddings: embeddings(for: paragraph, text: newText))
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let outcome = try #require(result, Comment(rawValue: reason))
        #expect(outcome.coverageSatisfied, "\(outcome.uncoveredFontNames)")
        let (_, newModel) = try await modelPage(outcome.data)
        #expect(newModel.units.contains { $0.text.contains("Zürich office excluded.") }, "\(newModel.units.map(\.text))")
    }
}

/// Slice 4: restyles through the splicer.
@Suite(.serialized)
struct SpliceRestyleTests {
    private func restyle(_ data: Data, unit: TextUnit, newText: String? = nil, alignment: PDFiumDocument.UnitAlignment = .left,
                         sizeScale: Double = 1, color: RawColor? = nil, rewriteAll: Bool = false) async throws -> PDFiumDocument.UnitSpliceOutcome? {
        let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY, maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        return try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: unit.objectIndices, unitBounds: bounds,
                                        newText: newText ?? unit.flowingText, alignment: alignment, wrapsLines: unit.lines.count > 1,
                                        sizeScale: sizeScale, color: color, rewriteAll: rewriteAll)
        }
    }

    @Test
    func colourOverrideRecoloursTheWholeUnit() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })
        let outcome = try #require(try await restyle(data, unit: total, color: RawColor(r: 0.1, g: 0.3, b: 0.9, a: 1)))
        #expect(outcome.coverageSatisfied)
        #expect(outcome.data.starts(with: data))
        let (raw, newModel) = try await modelPage(outcome.data)
        #expect(newModel.units.contains { $0.text == "Total due: $1,250.00" })
        let chars = raw.chars.filter { !$0.isGenerated && $0.originY > 685 && $0.originY < 695 && $0.text != " " }
        #expect(!chars.isEmpty)
        for ch in chars { #expect(ch.fill.b > 0.8 && ch.fill.r < 0.2, "\(ch.text) not recoloured: \(ch.fill)") }
        #expect(chars.contains { $0.text == "$" && $0.fontName.contains("Bold") })
    }

    @Test
    func sizeOverrideScalesText() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell = try #require(model.units.first { $0.text == "R2C2" })
        let outcome = try #require(try await restyle(data, unit: cell, sizeScale: 1.5))
        #expect(outcome.coverageSatisfied)
        let (raw, _) = try await modelPage(outcome.data)
        let chars = raw.chars.filter { !$0.isGenerated && abs($0.originY - 625) < 2 && $0.originX > 225 && $0.originX < 300 }
        #expect(chars.count == 4)
        for ch in chars { #expect(abs(ch.fontSize - 16.5) < 0.2, "size \(ch.fontSize)") }
        // Neighbouring cells untouched.
        #expect(raw.chars.contains { !$0.isGenerated && $0.text == "R" && abs($0.originX - 72) < 0.01 && abs($0.originY - 625) < 0.5 })
    }

    @Test
    func centreAlignmentMovesEveryLineOfAParagraph() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let outcome = try #require(try await restyle(data, unit: paragraph, alignment: .center, rewriteAll: true))
        #expect(outcome.coverageSatisfied)
        let (_, newModel) = try await modelPage(outcome.data)
        let edited = try #require(newModel.units.first { $0.text.contains("summarises") })
        let centre = (paragraph.bounds.minX + paragraph.bounds.maxX) / 2
        for line in edited.lines.prefix(paragraph.lines.count) {
            let lineCentre = (line.minX + line.maxX) / 2
            #expect(abs(lineCentre - centre) < 3, "line centre \(lineCentre) vs \(centre): \(line.text)")
        }
        #expect(edited.lines.count >= paragraph.lines.count)
    }
}
