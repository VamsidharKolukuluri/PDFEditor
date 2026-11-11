import CoreGraphics
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit

/// Extracts and models page 0 of `data`.
func modelPage(_ data: Data) async throws -> (raw: RawPageData, model: PageModel) {
    let raw = try await PDFiumActor.run { () -> RawPageData in
        let doc = try PDFiumDocument(data: data)
        defer { doc.close() }
        return doc.extractPage(at: 0)
    }
    return (raw, PageModelBuilder.build(from: raw))
}

/// Applies a unit edit the way the app does: original fonts first, then matched
/// fallbacks for any font that can't draw the new characters.
func applyUnitEdit(_ data: Data, unit: TextUnit, newText: String) async throws -> PDFiumDocument.UnitEditOutcome {
    let indices = unit.objectIndices
    let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                         maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
    let alignment: PDFiumDocument.UnitAlignment = {
        switch unit.alignment {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        case .justify: return .justify
        }
    }()
    func attempt(_ fallbacks: [String: Data]) async throws -> PDFiumDocument.UnitEditOutcome {
        try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data)
            defer { doc.close() }
            return try doc.replacingUnit(pageIndex: 0, objectIndices: indices, unitBounds: bounds,
                                         newText: newText, alignment: alignment,
                                         wrapsLines: unit.lines.count > 1, fallbackFonts: fallbacks)
        }
    }
    let first = try await attempt([:])
    guard !first.coverageSatisfied else { return first }
    var fallbacks: [String: Data] = [:]
    for name in first.uncoveredFontNames {
        if let font = FallbackFontProvider.embeddable(forFontName: name) { fallbacks[name] = font.data }
    }
    return try await attempt(fallbacks)
}

private func firstOrigin(of text: String, in raw: RawPageData) -> (x: Double, y: Double)? {
    let model = PageModelBuilder.build(from: raw)
    guard let line = model.units.flatMap(\.lines).first(where: { $0.text == text }),
          let run = line.runs.first else { return nil }
    return (run.minX, line.baselineY)
}

@Suite(.serialized)
struct UnitEditTests {

    /// Test 4: editing a mixed-style line keeps each run's style — the amount stays
    /// bold and red, the label stays regular black.
    @Test
    func mixedStylesSurvive() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })

        let outcome = try await applyUnitEdit(data, unit: total, newText: "Total due: $2,150.00")
        #expect(outcome.coverageSatisfied)
        let edited = try #require(outcome.data)

        let (raw, newModel) = try await modelPage(edited)
        let unit = try #require(newModel.units.first { $0.text.hasPrefix("Total due:") })
        #expect(unit.text == "Total due: $2,150.00")
        #expect(unit.lines.first?.runs.count == 2)

        let amount = raw.chars.filter { $0.originY > 685 && $0.originY < 695 && "$2150".contains($0.text) }
        #expect(!amount.isEmpty)
        for ch in amount {
            #expect(ch.fill.r > 0.6 && ch.fill.g < 0.3, "amount lost its red: \(ch.text)")
            #expect(ch.fontName.contains("Bold"), "amount lost its bold: \(ch.fontName)")
        }
        let label = raw.chars.filter { $0.originY > 685 && $0.originY < 695 && "Totaldue".contains($0.text) }
        for ch in label {
            #expect(ch.fill.r < 0.2 && ch.fill.g < 0.2, "label changed colour")
            #expect(!ch.fontName.contains("Bold"), "label became bold")
        }
    }

    /// Test 5: a paragraph that grows past its right edge re-wraps inside it, gains
    /// a line, and reports the growth. The first line is untouched.
    @Test
    func growingParagraphReflows() async throws {
        let data = FixturePDF.invoice()
        let (raw, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph && $0.lines.count == 3 })
        let firstLine = paragraph.lines[0].text
        let firstBefore = try #require(firstOrigin(of: firstLine, in: raw))

        let longer = paragraph.lines.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: "in US dollars", with: "in United States dollars at constant exchange rates")
        let outcome = try await applyUnitEdit(data, unit: paragraph, newText: longer)
        #expect(outcome.coverageSatisfied)
        #expect(outcome.lineDelta == 1, "expected one more line, got \(outcome.lineDelta)")
        let edited = try #require(outcome.data)

        let (newRaw, newModel) = try await modelPage(edited)
        let newParagraph = try #require(newModel.units.first { $0.kind == .paragraph && $0.text.contains("United States") })
        // The paragraph grew into the space above the total line, so the model may
        // now read that line as a continuation — exactly the overlap the warning
        // is for. Check the paragraph's own four lines.
        let ownLines = Array(newParagraph.lines.prefix(4))
        #expect(ownLines.count == 4)
        #expect(ownLines.map(\.text).joined(separator: " ") == longer)
        // Same pitch, and every line stays inside the original right edge.
        for (a, b) in zip(ownLines, ownLines.dropFirst()) {
            #expect(abs((a.baselineY - b.baselineY) - 15) < 0.2, "pitch changed")
        }
        for line in ownLines {
            #expect(line.bounds.maxX <= paragraph.bounds.maxX + 1.0, "line overflows: \(line.text)")
        }
        // Untouched content elsewhere on the page survives regeneration intact.
        let allLineTexts = newModel.units.flatMap(\.lines).map(\.text)
        #expect(allLineTexts.contains("Total due: $1,250.00"))
        // The untouched first line keeps its exact position.
        let firstAfter = try #require(firstOrigin(of: firstLine, in: newRaw))
        #expect(abs(firstAfter.x - firstBefore.x) < 0.1 && abs(firstAfter.y - firstBefore.y) < 0.1)
    }

    /// Editing a word that still fits rewrites only that line; the others keep
    /// their exact positions and the line count is unchanged.
    @Test
    func inPlaceParagraphEditLeavesOtherLinesExact() async throws {
        let data = FixturePDF.invoice()
        let (raw, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph && $0.lines.count == 3 })
        let line1 = paragraph.lines[0].text, line3 = paragraph.lines[2].text
        let before1 = try #require(firstOrigin(of: line1, in: raw))
        let before3 = try #require(firstOrigin(of: line3, in: raw))

        let edited = paragraph.lines.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: "US dollars", with: "EU euros")
        let outcome = try await applyUnitEdit(data, unit: paragraph, newText: edited)
        #expect(outcome.coverageSatisfied)
        #expect(outcome.lineDelta == 0)

        let (newRaw, newModel) = try await modelPage(try #require(outcome.data))
        let newParagraph = try #require(newModel.units.first { $0.kind == .paragraph && $0.text.contains("EU euros") })
        #expect(newParagraph.lines.count == 3)
        #expect(newParagraph.lines[1].text == "All figures are shown in EU euros and reflect the")
        let after1 = try #require(firstOrigin(of: line1, in: newRaw))
        let after3 = try #require(firstOrigin(of: line3, in: newRaw))
        #expect(abs(after1.x - before1.x) < 0.1 && abs(after1.y - before1.y) < 0.1)
        #expect(abs(after3.x - before3.x) < 0.1 && abs(after3.y - before3.y) < 0.1)
    }

    /// Test 6, page-wide: after an edit, every glyph that isn't on the edited line
    /// keeps its exact origin — including kerned multi-object showings elsewhere.
    @Test
    func untouchedGlyphsNeverMove() async throws {
        let data = FixturePDF.invoice()
        let (raw, model) = try await modelPage(data)
        let mono = try #require(model.units.first { $0.text == "let answer = 42;" })
        let outcome = try await applyUnitEdit(data, unit: mono, newText: "let answer = 24;")
        let (newRaw, _) = try await modelPage(try #require(outcome.data))

        func glyphs(_ r: RawPageData) -> [(text: String, x: Double, y: Double)] {
            r.chars.filter { !$0.isGenerated && $0.text != " " && abs($0.originY - 495) > 2 }
                .map { ($0.text, $0.originX, $0.originY) }
                .sorted { abs($0.y - $1.y) > 0.5 ? $0.y > $1.y : $0.x < $1.x }
        }
        let before = glyphs(raw), after = glyphs(newRaw)
        #expect(before.count == after.count)
        for (a, b) in zip(before, after) {
            #expect(a.text == b.text && abs(a.x - b.x) < 0.06 && abs(a.y - b.y) < 0.06,
                    "glyph moved: \(a) -> \(b)")
        }
    }

    /// A no-op unit edit changes nothing (test 9's engine half).
    @Test
    func noOpUnitEditReturnsNoData() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let same = paragraph.lines.map(\.text).joined(separator: " ")
        let outcome = try await applyUnitEdit(data, unit: paragraph, newText: same)
        #expect(outcome.data == nil)
        #expect(outcome.lineDelta == 0)
    }
}

/// Applies a restyle (toolbar overrides) to a unit, keeping its text.
func applyRestyle(_ data: Data, unit: TextUnit, newText: String? = nil,
                  overrides: PDFiumDocument.StyleOverrides) async throws -> PDFiumDocument.UnitEditOutcome {
    let indices = unit.objectIndices
    let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                         maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
    return try await PDFiumActor.run {
        let doc = try PDFiumDocument(data: data)
        defer { doc.close() }
        return try doc.replacingUnit(pageIndex: 0, objectIndices: indices, unitBounds: bounds,
                                     newText: newText ?? unit.flowingText, alignment: .left,
                                     wrapsLines: unit.lines.count > 1, overrides: overrides)
    }
}

@Suite(.serialized)
struct RestyleTests {
    @Test
    func colourOverrideRecoloursTheWholeUnit() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })
        let blue = RawColor(r: 0.1, g: 0.3, b: 0.9, a: 1)
        let outcome = try await applyRestyle(data, unit: total, overrides: .init(color: blue))
        let (raw, newModel) = try await modelPage(try #require(outcome.data))
        #expect(newModel.units.contains { $0.text == "Total due: $1,250.00" })
        let chars = raw.chars.filter { !$0.isGenerated && $0.originY > 685 && $0.originY < 695 && $0.text != " " }
        #expect(!chars.isEmpty)
        for ch in chars { #expect(ch.fill.b > 0.8 && ch.fill.r < 0.2, "\(ch.text) not recoloured") }
        // Weight is kept: the amount is still the bold face.
        #expect(chars.contains { $0.text == "$" && $0.fontName.contains("Bold") })
    }

    @Test
    func sizeOverrideScalesText() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell = try #require(model.units.first { $0.text == "R2C2" })
        let outcome = try await applyRestyle(data, unit: cell, overrides: .init(sizeScale: 1.5))
        let (raw, _) = try await modelPage(try #require(outcome.data))
        let chars = raw.chars.filter { !$0.isGenerated && abs($0.originY - 625) < 2 && $0.originX > 225 && $0.originX < 300 }
        #expect(chars.count == 4)
        for ch in chars { #expect(abs(ch.fontSize - 16.5) < 0.2, "size \(ch.fontSize)") }
    }

    @Test
    func familyPickEmbedsChosenFaceKeepingWeight() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })
        var faces: [String: Data] = [:]
        for name in Set(total.lines.flatMap { $0.runs.map(\.fontName) }) {
            faces[name] = try #require(FallbackFontProvider.embeddable(family: "Georgia", matching: name)?.data)
        }
        let outcome = try await applyRestyle(data, unit: total, overrides: .init(fontsByBaseName: faces))
        #expect(outcome.coverageSatisfied)
        let (raw, newModel) = try await modelPage(try #require(outcome.data))
        #expect(newModel.units.contains { $0.text == "Total due: $1,250.00" })
        let chars = raw.chars.filter { !$0.isGenerated && $0.originY > 685 && $0.originY < 695 && $0.text != " " }
        #expect(chars.allSatisfy { $0.fontName.contains("Georgia") }, "\(Set(chars.map(\.fontName)))")
        #expect(chars.contains { $0.text == "$" && $0.fontName.contains("Bold") })
        #expect(chars.contains { $0.text == "T" && !$0.fontName.contains("Bold") })
    }
}

@Suite(.serialized)
struct SubsetCoverageTests {
    /// Regression: typed letters must never be drawn with a subset font that has no
    /// glyph for them (they render as boxes). Every character written with a
    /// subset font (tagged "ABCDEF+") must be one that font already drew.
    @Test
    func typedLettersNeverUseASubsetWithoutTheGlyph() async throws {
        let data = FixturePDF.invoice()
        let (raw, model) = try await modelPage(data)
        var drawn: [String: Set<String>] = [:]
        for ch in raw.chars where !ch.isGenerated { drawn[ch.fontName, default: []].insert(ch.text) }

        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let newText = paragraph.flowingText + " Totals exclude intercompany transfers."
        let outcome = try await applyUnitEdit(data, unit: paragraph, newText: newText)
        let (editedRaw, _) = try await modelPage(try #require(outcome.data))

        let isSubset = { (name: String) in name.count > 7 && name.dropFirst(6).first == "+" }
        for ch in editedRaw.chars where !ch.isGenerated && ch.text != " " && isSubset(ch.fontName) {
            #expect(drawn[ch.fontName]?.contains(ch.text) == true,
                    "'\(ch.text)' drawn with subset \(ch.fontName) that never had it")
        }
        #expect(PageModelBuilder.build(from: editedRaw).units.contains { $0.text.contains("exclude intercompany") })
    }
}

/// Fonts with PostScript (CFF) outlines — SF Mono, SF Pro Text — must embed and
/// draw. Runs only where such a font is installed.
@Suite(.serialized)
struct CFFEmbeddingTests {
    @Test
    func cffFamilyPickRendersAndReadsBack() async throws {
        let family = ["SF Mono", "SF Pro Text", "SF Pro Display"].first {
            FallbackFontProvider.embeddable(family: $0, matching: "Helvetica").map { SfntBuilder.isCFF($0.data) } == true
        }
        guard let family else { return }
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell = try #require(model.units.first { $0.text == "R2C2" })
        var faces: [String: Data] = [:]
        for name in Set(cell.lines.flatMap { $0.runs.map(\.fontName) }) {
            faces[name] = try #require(FallbackFontProvider.embeddable(family: family, matching: name)?.data)
        }
        let outcome = try await applyRestyle(data, unit: cell, newText: "Mono 42", overrides: .init(fontsByBaseName: faces))
        #expect(outcome.coverageSatisfied, "\(family) did not cover the text")
        let edited = try #require(outcome.data)
        let (raw, newModel) = try await modelPage(edited)
        #expect(newModel.units.contains { $0.text == "Mono 42" })
        let chars = raw.chars.filter { !$0.isGenerated && $0.text == "M" }
        #expect(chars.contains { $0.fontName.contains("SF") }, "\(Set(chars.map(\.fontName)))")

        // The cell must not render blank: count dark pixels in the cell before and after.
        func ink(_ d: Data) async throws -> Int {
            let image = try await PDFiumActor.run { () -> CGImage in
                let doc = try PDFiumDocument(data: d); defer { doc.close() }
                return try doc.renderPage(at: 0, pixelWidth: 1190, pixelHeight: 1684, scale: 2).cgImage
            }
            let w = image.width, h = image.height
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let b = cell.bounds
            var count = 0
            for y in Int((842 - b.maxY) * 2)..<Int((842 - b.minY) * 2) {
                for x in Int(b.minX * 2)..<Int(b.maxX * 2) where buf[(y * w + x) * 4] < 128 { count += 1 }
            }
            return count
        }
        let ink = (try await ink(data), try await ink(edited))
        #expect(ink.1 > ink.0 / 2, "edited cell looks blank: \(ink)")
    }
}
