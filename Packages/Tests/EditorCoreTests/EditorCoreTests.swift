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
