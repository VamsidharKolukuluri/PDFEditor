import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// Long runs: many edits chained onto one document, mixing every kind of
/// change. Checks that the file stays valid, that each step is still verified,
/// that growth stays proportionate (fonts reused, no runaway), and that the
/// document can always be re-extracted.
@Suite(.serialized)
struct EnduranceTests {
    @Test
    func fiftyMixedEditsStayValid() async throws {
        var data = FixturePDF.invoice()
        let original = data
        var applied = 0
        var counts = ["text": 0, "move": 0, "restyle": 0, "paragraph": 0, "page": 0]
        var fonts: [EmbeddedFontRecord] = []
        var lastParagraphReason = "-"

        for round in 0..<10 {
            // 1. Edit a table cell's text.
            let model = try await modelPage(data).model
            if let cell = model.units.first(where: { $0.supportsSimpleEdit && $0.text.count == 4 && $0.text.hasPrefix("R") }),
               let index = cell.primaryObjectIndex {
                // Characters the page already draws, so no embedding is needed.
                let known = fonts
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index,
                                                      newText: "R\(round % 3 + 1)C\(round % 3 + 1)", alignment: .left, existingFonts: known)
                }
                if let outcome, outcome.coverageSatisfied { data = outcome.data; applied += 1; counts["text"]! += 1; fonts += outcome.fonts }
            }

            // 2. Move the image.
            let model2 = try await modelPage(data).model
            if let image = model2.images.first, image.objectIndex >= 0 {
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [image.objectIndex],
                                                   transform: PDFiumDocument.transform(moving: 1, -1))
                }
                if let outcome { data = outcome.data; applied += 1; counts["move"]! += 1 }
            }

            // 3. Restyle a table rule.
            let model3 = try await modelPage(data).model
            if let part = model3.shapes.flatMap(\.parts).first(where: { $0.hasStroke }) {
                let shade = Double(round) / 10
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [part.objectIndex],
                                                   restyle: .init(stroke: RawColor(r: shade, g: 0.2, b: 0.6, a: 1), lineWidth: 0.5 + shade))
                }
                if let outcome { data = outcome.data; applied += 1; counts["restyle"]! += 1 }
            }

            // 4. A paragraph edit (unit splice) with a fallback package.
            let model4 = try await modelPage(data).model
            if let paragraph = model4.units.first(where: { $0.kind == .paragraph }) {
                let text = paragraph.flowingText + " Round \(round)."
                var packages: [String: EmbeddedFontPackage] = [:]
                for name in Set(paragraph.lines.flatMap { $0.runs.map(\.fontName) }) {
                    if let face = FallbackFontProvider.embeddable(forFontName: name),
                       let package = EmbeddedFontBuilder.package(for: face, text: text) { packages[name] = package }
                }
                let bounds = PDFiumDocument.PageRect(minX: paragraph.bounds.minX, minY: paragraph.bounds.minY,
                                                     maxX: paragraph.bounds.maxX, maxY: paragraph.bounds.maxY)
                let known = fonts
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: paragraph.objectIndices,
                                                unitBounds: bounds, newText: text, alignment: .left, wrapsLines: true,
                                                embeddings: packages, existingFonts: known)
                }
                if let outcome, outcome.coverageSatisfied { data = outcome.data; applied += 1; counts["paragraph"]! += 1; fonts += outcome.fonts }
                else { lastParagraphReason = await PDFiumDocument.lastSpliceDecline ?? "coverage" }
            }

            // 5. Page operations every other round: add a page and take it away
            //    again, which exercises the page tree without touching page 1.
            if round % 2 == 1 {
                data = try PageTreeEditor.apply(.insertBlank(at: 1, like: 0), to: try PDFFile(data: data))
                data = try PageTreeEditor.apply(.delete(IndexSet(integer: 1)), to: try PDFFile(data: data))
                applied += 2; counts["page"]! += 2
            }

            // Every round the file must still be the original plus updates, and open.
            #expect(data.starts(with: original), "round \(round): the original bytes were rewritten")
            let pages = try await PDFiumActor.run { () -> Int in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return doc.pageCount
            }
            #expect(pages == 1, "round \(round): page count changed")
        }

        print("ENDURANCE steps \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")) paragraphDecline=\(lastParagraphReason)")
        #expect(counts["text"] == 10 && counts["move"] == 10 && counts["restyle"] == 10
                && counts["paragraph"] == 10 && counts["page"] == 10,
                "some operations stopped applying: \(counts)")
        // Rotation came back to 0 after 5 quarter turns × … — just check it parses.
        let finalModel = try await modelPage(data).model
        #expect(finalModel.units.contains { $0.text.contains("Round 9") }, "\(finalModel.units.map(\.text))")
        // Growth: a 32 KB fixture with ~45 edits and a handful of subset fonts.
        let growth = Double(data.count) / Double(original.count)
        // Subsets carry printable ASCII and are reused, so 50 edits stay well
        // under an order of magnitude and embed only a couple of fonts.
        #expect(growth < 6, "file grew \(String(format: "%.1f", growth))× (\(data.count) bytes from \(original.count))")
        #expect(Set(fonts.map(\.resourceName)).count <= 3, "embedded \(Set(fonts.map(\.resourceName)).count) fonts")
        print("ENDURANCE applied=\(applied) size=\(original.count)→\(data.count) (\(String(format: "%.1f", growth))×) fonts=\(Set(fonts.map(\.resourceName)).count)")
    }

    /// Undo is a snapshot of bytes, so the one thing that must never happen is an
    /// edit mutating the bytes it was handed. Edit the same document fifty times
    /// from the same starting point and check those bytes afterwards.
    @Test
    func editsNeverMutateTheirInput() async throws {
        let original = FixturePDF.invoice()
        let fingerprint = original.reduce(into: (0 as UInt64, 0 as UInt64)) { acc, byte in
            acc.0 = acc.0 &* 31 &+ UInt64(byte); acc.1 &+= UInt64(byte)
        }
        let model = try await modelPage(original).model
        let cell = try #require(model.units.first { $0.text == "R1C1" })
        let index = try #require(cell.primaryObjectIndex)
        // Only characters the cell's subset font already draws.
        for i in 0..<50 {
            let text = "R" + String(repeating: "C", count: i % 4 + 1) + "\(i % 3 + 1)"
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                let doc = try PDFiumDocument(data: original); defer { doc.close() }
                return try doc.splicingTextObject(originalData: original, pageIndex: 0, objectIndex: index,
                                                  newText: text, alignment: .left)
            }
            let result = try #require(outcome)
            #expect(result.coverageSatisfied)
            #expect(result.data.count > original.count)
        }
        let after = original.reduce(into: (0 as UInt64, 0 as UInt64)) { acc, byte in
            acc.0 = acc.0 &* 31 &+ UInt64(byte); acc.1 &+= UInt64(byte)
        }
        #expect(after == fingerprint, "the source bytes were modified in place")
    }
}
