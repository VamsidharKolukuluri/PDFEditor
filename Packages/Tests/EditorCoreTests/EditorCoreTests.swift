import Foundation
import Testing
@testable import EditorCore
@testable import PDFiumKit

@Test
func editorCoreModuleLoads() {
    #expect(EditorCore.version == "0.1")
}

/// Builds the fixture page model once for the detection tests.
func buildFixtureModel() async throws -> PageModel {
    let data = FixturePDF.invoice()
    let raw = try await PDFiumActor.run { () -> RawPageData in
        let doc = try PDFiumDocument(data: data)
        defer { doc.close() }
        return doc.extractPage(at: 0)
    }
    return PageModelBuilder.build(from: raw)
}

@Suite(.serialized)
struct DetectionTests {

    @Test
    func dumpModel() async throws {
        let model = try await buildFixtureModel()
        print("=== PAGE \(model.width)x\(model.height) rot=\(model.rotation) ===")
        print("units: \(model.units.count), images: \(model.images.count), shapes: \(model.shapes.count), rules: \(model.rules.count)")
        for u in model.units {
            let preview = u.text.replacingOccurrences(of: "\n", with: " / ")
            print("  [\(u.kind)] align=\(u.alignment) lines=\(u.lines.count) runs=\(u.lines.map(\.runs.count)) editable=\(u.editable) :: \(preview)")
        }
        for s in model.shapes {
            print("  shape fill=\(s.hasFill) stroke=\(s.hasStroke) bounds=\(s.bounds)")
        }
    }

    /// Test 1: units follow the document.
    @Test
    func unitsFollowDocument() async throws {
        let model = try await buildFixtureModel()

        // Table cells are separate units.
        let cells = model.units.filter { $0.kind == .tableCell }
        #expect(cells.count == 9)

        // The paragraph is one unit with three lines.
        let paragraphs = model.units.filter { $0.kind == .paragraph && $0.lines.count == 3 }
        #expect(paragraphs.count == 1)

        // The title is centred.
        let title = model.units.first { $0.text == "Quarterly Report" }
        #expect(title?.alignment == .center)

        // The total line keeps two runs.
        let total = model.units.first { $0.text.hasPrefix("Total due:") }
        #expect(total?.lines.first?.runs.count == 2)

        // Detection finds one image and two shapes (header band + the table).
        #expect(model.images.count == 1)
        #expect(model.shapes.count == 2)
    }
}

@Suite struct ComplexScriptTests {
    private func line(_ text: String) -> LineSegment {
        LineSegment(runs: [Run(text: text, fontName: "F", fontSize: 12, color: .black, fontWeight: 400, italic: false,
                               isEmbedded: true, fontID: 1, textObjectIndex: 0, objectIndices: [0],
                               baselineOffset: 0, minX: 0, maxX: 10)],
                    baselineY: 0, bounds: EdgeRect(minX: 0, minY: 0, maxX: 10, maxY: 10), fontSize: 12)
    }

    @Test func shapedAndReorderedScriptsAreNamed() {
        #expect(PageModelBuilder.complexScript(in: [line("العربية")]) == "Arabic")
        #expect(PageModelBuilder.complexScript(in: [line("עברית")]) == "Hebrew")
        #expect(PageModelBuilder.complexScript(in: [line("हिन्दी")]) == "Devanagari")
        #expect(PageModelBuilder.complexScript(in: [line("தமிழ்")]) == "Tamil")
        // Thai doesn't reorder, but it stacks vowels and tone marks above and
        // below the consonant, so its glyphs aren't its characters either.
        #expect(PageModelBuilder.complexScript(in: [line("ไทย")]) == "Thai")
        // Latin, Greek, Cyrillic and CJK are laid out one glyph per character,
        // left to right, so they take the ordinary editing path.
        for text in ["Hello", "Ελληνικά", "Русский", "日本語の文字", "한국어"] {
            #expect(PageModelBuilder.complexScript(in: [line(text)]) == nil, "\(text)")
        }
    }
}
