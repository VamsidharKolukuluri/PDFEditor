import Foundation
import Testing
@testable import EditorCore
@testable import PDFiumKit
@testable import PDFSyntax

/// ⌘D: copies of objects and text blocks appear offset, originals untouched.
@Suite(.serialized)
struct DuplicateTests {
    @Test
    func imageAndTableDuplicateOffset() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let image = try #require(model.images.first)
        let table = try #require(model.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingDuplicate(originalData: data, pageIndex: 0, objectIndices: [image.objectIndex] + table.objectIndices, dx: 20, dy: -200)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        #expect(result.data.starts(with: data))
        let (_, after) = try await modelPage(result.data)
        #expect(after.images.count == 2)
        #expect(after.images.contains { abs($0.bounds.minX - image.bounds.minX - 20) < 0.5 && abs($0.bounds.minY - image.bounds.minY + 200) < 0.5 })
        #expect(after.images.contains { abs($0.bounds.minX - image.bounds.minX) < 0.01 })
        #expect(after.shapes.flatMap(\.parts).count == model.shapes.flatMap(\.parts).count + table.parts.count)
    }

    @Test
    func textBlockDuplicates() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell = try #require(model.units.first { $0.text == "R1C2" })
        let bounds = PDFiumDocument.PageRect(minX: cell.bounds.minX, minY: cell.bounds.minY, maxX: cell.bounds.maxX, maxY: cell.bounds.maxY)
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: cell.objectIndices, unitBounds: bounds,
                                        newText: cell.flowingText, alignment: .left, wrapsLines: false, rewriteAll: true,
                                        transform: Matrix(a: 1, b: 0, c: 0, d: 1, e: 0, f: -120), duplicate: true)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        #expect(result.coverageSatisfied)
        let (_, after) = try await modelPage(result.data)
        let copies = after.units.filter { $0.text == "R1C2" }
        #expect(copies.count == 2, "\(after.units.map(\.text))")
        #expect(copies.contains { abs($0.bounds.minY - (cell.bounds.minY - 120)) < 1 })
        #expect(copies.contains { abs($0.bounds.minY - cell.bounds.minY) < 0.01 })
    }
}

@Suite(.serialized)
struct DuplicateAfterMoveTests {
    /// The soak run failed to duplicate a text block that had just been moved as
    /// part of a group: reproduce move → duplicate on the re-extracted unit.
    @Test
    func movedTextBlockDuplicates() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell = try #require(model.units.first { $0.text == "R3C3" })
        func rect(_ u: TextUnit) -> PDFiumDocument.PageRect { .init(minX: u.bounds.minX, minY: u.bounds.minY, maxX: u.bounds.maxX, maxY: u.bounds.maxY) }
        let moved = try #require(try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: cell.objectIndices, unitBounds: rect(cell),
                                        newText: cell.flowingText, alignment: .left, wrapsLines: false, rewriteAll: true,
                                        transform: Matrix(a: 1, b: 0, c: 0, d: 1, e: 0, f: -25))
        })
        let (_, model2) = try await modelPage(moved.data)
        let cell2 = try #require(model2.units.first { $0.text == "R3C3" })
        let dup = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: moved.data); defer { doc.close() }
            return try doc.splicingUnit(originalData: moved.data, pageIndex: 0, objectIndices: cell2.objectIndices, unitBounds: rect(cell2),
                                        newText: cell2.flowingText, alignment: .left, wrapsLines: false, rewriteAll: true,
                                        transform: Matrix(a: 1, b: 0, c: 0, d: 1, e: 20, f: -20), duplicate: true)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(dup, Comment(rawValue: reason))
        #expect(result.coverageSatisfied)
        let (_, model3) = try await modelPage(result.data)
        #expect(model3.units.filter { $0.text == "R3C3" }.count == 2, "\(model3.units.map(\.text))")
    }
}
