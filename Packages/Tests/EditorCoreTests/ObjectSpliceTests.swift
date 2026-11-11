import CoreGraphics
import Foundation
import Testing
@testable import EditorCore
@testable import PDFiumKit
@testable import PDFSyntax

/// M8: move / resize / delete / restyle of images and vector paths, and
/// move/resize of text units, all as incremental updates.
@Suite(.serialized)
struct ObjectSpliceTests {
    private func splice(_ data: Data, objects: [Int], transform: Matrix? = nil,
                        restyle: PDFiumDocument.ObjectRestyle = .init(), delete: Bool = false) async throws -> PDFiumDocument.ObjectSpliceOutcome? {
        try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: objects,
                                           transform: transform, restyle: restyle, delete: delete)
        }
    }

    private func pixels(_ data: Data) async throws -> [UInt8] {
        let image = try await PDFiumActor.run { () -> CGImage in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.renderPage(at: 0, pixelWidth: 1190, pixelHeight: 1684, scale: 2).cgImage
        }
        var buf = [UInt8](repeating: 0, count: 1190 * 1684 * 4)
        let ctx = CGContext(data: &buf, width: 1190, height: 1684, bitsPerComponent: 8, bytesPerRow: 1190 * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1190, height: 1684))
        return buf
    }

    private func pixelDiffs(_ a: [UInt8], _ b: [UInt8], excluding rects: [EdgeRect]) -> Int {
        var diffs = 0
        for y in 0..<1684 {
            let pageY = 842 - Double(y) / 2
            for x in 0..<1190 {
                let pageX = Double(x) / 2
                if rects.contains(where: { pageX > $0.minX - 3 && pageX < $0.maxX + 3 && pageY > $0.minY - 3 && pageY < $0.maxY + 3 }) { continue }
                let i = (y * 1190 + x) * 4
                if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] { diffs += 1 }
            }
        }
        return diffs
    }

    @Test
    func imageMovesAndNothingElseChanges() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let image = try #require(model.images.first)
        #expect(image.objectIndex >= 0)
        let t = PDFiumDocument.transform(moving: 40, -30)
        let outcome = try #require(try await splice(data, objects: [image.objectIndex], transform: t))
        #expect(outcome.data.starts(with: data))
        #expect(outcome.newBounds.count == 1)
        let nb = outcome.newBounds[0]
        #expect(abs(nb.minX - (image.bounds.minX + 40)) < 0.5 && abs(nb.minY - (image.bounds.minY - 30)) < 0.5)
        let (_, after) = try await modelPage(outcome.data)
        #expect(after.images.count == 1)
        #expect(abs(after.images[0].bounds.minX - image.bounds.minX - 40) < 0.5)
        // Pixels: unchanged outside the old and new image rects.
        let moved = EdgeRect(minX: nb.minX, minY: nb.minY, maxX: nb.maxX, maxY: nb.maxY)
        #expect(pixelDiffs(try await pixels(data), try await pixels(outcome.data), excluding: [image.bounds, moved]) == 0)
    }

    @Test
    func imageResizesAboutAnAnchor() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let image = try #require(model.images.first)
        // Double the size keeping the bottom-left corner in place.
        let t = PDFiumDocument.transform(moving: 0, 0, scalingX: 2, 2, about: (image.bounds.minX, image.bounds.minY))
        let outcome = try #require(try await splice(data, objects: [image.objectIndex], transform: t))
        let nb = outcome.newBounds[0]
        #expect(abs(nb.minX - image.bounds.minX) < 0.5 && abs(nb.minY - image.bounds.minY) < 0.5)
        #expect(abs(nb.width - image.bounds.width * 2) < 0.5 && abs(nb.height - image.bounds.height * 2) < 0.5)
    }

    @Test
    func tableRulesMoveTogether() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        // The table is the largest shape (CoreGraphics draws all its rules as one path).
        let table = try #require(model.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        #expect(!table.parts.isEmpty)
        let t = PDFiumDocument.transform(moving: 0, -20)
        let outcome = try #require(try await splice(data, objects: table.objectIndices, transform: t))
        #expect(outcome.data.starts(with: data))
        let (_, after) = try await modelPage(outcome.data)
        let moved = try #require(after.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        #expect(abs(moved.bounds.minY - (table.bounds.minY - 20)) < 0.5)
        #expect(abs(moved.bounds.maxY - (table.bounds.maxY - 20)) < 0.5)
        #expect(abs(moved.bounds.minX - table.bounds.minX) < 0.5)
        // Text didn't move.
        let before = try await modelPage(data).raw.chars.filter { !$0.isGenerated }
        let now = try await modelPage(outcome.data).raw.chars.filter { !$0.isGenerated }
        #expect(before.count == now.count)
        for (b, a) in zip(before, now) { #expect(abs(b.originX - a.originX) < 0.01 && abs(b.originY - a.originY) < 0.01) }
    }

    @Test
    func deleteRemovesOnlyTheObject() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let image = try #require(model.images.first)
        let outcome = try #require(try await splice(data, objects: [image.objectIndex], delete: true))
        let (_, after) = try await modelPage(outcome.data)
        #expect(after.images.isEmpty)
        #expect(after.units.count == model.units.count)
        #expect(after.shapes.count == model.shapes.count)
        #expect(pixelDiffs(try await pixels(data), try await pixels(outcome.data), excluding: [image.bounds]) == 0)
    }

    @Test
    func pathRestyleChangesColourAndWidth() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let table = try #require(model.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        let red = RawColor(r: 0.9, g: 0.1, b: 0.1, a: 1)
        let result = try await splice(data, objects: table.objectIndices, restyle: .init(stroke: red, lineWidth: 2))
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let outcome = try #require(result, Comment(rawValue: reason))
        let (_, after) = try await modelPage(outcome.data)
        let restyled = try #require(after.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        #expect(restyled.parts.allSatisfy { $0.hasStroke })
        for part in restyled.parts {
            #expect(abs(part.lineWidth - 2) < 0.05, "width \(part.lineWidth)")
            #expect((part.strokeColor?.r ?? 0) > 0.8 && (part.strokeColor?.g ?? 1) < 0.2, "\(String(describing: part.strokeColor))")
        }
    }

    @Test
    func textUnitMovesAsAWhole() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let paragraph = try #require(model.units.first { $0.kind == .paragraph })
        let bounds = PDFiumDocument.PageRect(minX: paragraph.bounds.minX, minY: paragraph.bounds.minY, maxX: paragraph.bounds.maxX, maxY: paragraph.bounds.maxY)
        let t = PDFiumDocument.transform(moving: 30, 0, scalingX: 1.2, 1.2, about: (paragraph.bounds.minX, paragraph.bounds.maxY))
        let outcome = try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: paragraph.objectIndices, unitBounds: bounds,
                                        newText: paragraph.flowingText, alignment: .left, wrapsLines: true, transform: t)
        }
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        let (raw, after) = try await modelPage(result.data)
        let moved = try #require(after.units.first { $0.text.contains("summarises") })
        #expect(abs(moved.lines[0].minX - (paragraph.lines[0].minX + 30)) < 0.6, "\(moved.lines[0].minX) vs \(paragraph.lines[0].minX + 30)")
        let sizes = raw.chars.filter { !$0.isGenerated && $0.text == "T" && $0.originY > 700 && $0.originY < 760 }.map(\.fontSize)
        #expect(sizes.contains { abs($0 - 11 * 1.2) < 0.1 }, "\(sizes)")
    }
}

/// M9/M10: path points and table rules.
@Suite(.serialized)
struct PathSpliceTests {
    private func tableShape(_ model: PageModel) throws -> DetectedShape {
        try #require(model.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
    }

    @Test
    func pathPointsComeBackInPageSpace() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let table = try tableShape(model)
        let points = try await PDFiumActor.run { () -> [PDFiumDocument.PathPoint]? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.pathPoints(originalData: data, pageIndex: 0, objectIndex: table.parts[0].objectIndex)
        }
        let pts = try #require(points)
        #expect(pts.count >= 4)
        // Every point lies on the table's outline bounds (within a hair).
        for p in pts {
            #expect(p.x >= table.bounds.minX - 1 && p.x <= table.bounds.maxX + 1 && p.y >= table.bounds.minY - 1 && p.y <= table.bounds.maxY + 1, "\(p)")
        }
    }

    /// Dragging a column boundary: every point on that vertical rule moves, the
    /// other rules and all text stay exactly.
    @Test
    func movingAVerticalRuleResizesTheColumn() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let table = try tableShape(model)
        let points = try #require(try await PDFiumActor.run { () -> [PDFiumDocument.PathPoint]? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.pathPoints(originalData: data, pageIndex: 0, objectIndex: table.parts[0].objectIndex)
        })
        // An interior vertical rule: an x shared by several points, strictly inside the table.
        let xs = Dictionary(grouping: points, by: { Int(($0.x * 10).rounded()) }).filter { $0.value.count >= 2 }.keys.map { Double($0) / 10 }
        let interior = try #require(xs.filter { $0 > table.bounds.minX + 5 && $0 < table.bounds.maxX - 5 }.min())
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingRule(originalData: data, pageIndex: 0, objectIndices: table.objectIndices, vertical: true, at: interior, delta: 25)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        #expect(result.data.starts(with: data))
        let after = try #require(try await PDFiumActor.run { () -> [PDFiumDocument.PathPoint]? in
            let doc = try PDFiumDocument(data: result.data); defer { doc.close() }
            return try doc.pathPoints(originalData: result.data, pageIndex: 0, objectIndex: table.parts[0].objectIndex)
        })
        #expect(after.count == points.count)
        for (b, a) in zip(points, after) {
            if abs(b.x - interior) <= 0.75 { #expect(abs(a.x - (b.x + 25)) < 0.01, "rule point did not move: \(b) -> \(a)") }
            else { #expect(abs(a.x - b.x) < 0.01 && abs(a.y - b.y) < 0.01, "other point moved: \(b) -> \(a)") }
        }
        let (_, newModel) = try await modelPage(result.data)
        let newTable = try tableShape(newModel)
        #expect(abs(newTable.bounds.minX - table.bounds.minX) < 0.5 && abs(newTable.bounds.maxX - table.bounds.maxX) < 0.5)
        // Text untouched.
        let before = try await modelPage(data).raw.chars.filter { !$0.isGenerated }
        let now = try await modelPage(result.data).raw.chars.filter { !$0.isGenerated }
        #expect(before.count == now.count)
        for (b, a) in zip(before, now) { #expect(abs(b.originX - a.originX) < 0.01 && abs(b.originY - a.originY) < 0.01) }
    }

    @Test
    func rectangleCornerEditBecomesAPolygon() {
        let g = PathGeometry(segments: [.init(op: "re", coords: [10, 10, 100, 50])])
        #expect(g.points.count == 4)
        let moved = g.moving([2: (x: 120, y: 70)]) // top-right corner out
        #expect(moved.segments.map(\.op) == ["m", "l", "l", "l", "h"])
        let shifted = g.moving([0: (x: 20, y: 10), 3: (x: 20, y: 60)]) // left edge moved right: still a rect
        #expect(shifted.segments.map(\.op) == ["re"])
        #expect(shifted.segments[0].coords == [20, 10, 90, 50])
    }

    @Test
    func verticesCanBeAddedAndRemoved() {
        let g = PathGeometry(segments: [.init(op: "m", coords: [0, 0]), .init(op: "l", coords: [100, 0]), .init(op: "l", coords: [100, 50]), .init(op: "h", coords: [])])
        let added = try! #require(g.inserting(after: 1, x: 120, y: 25))
        #expect(added.segments.map(\.op) == ["m", "l", "l", "l", "h"])
        #expect(added.segments[2].coords == [120, 25])
        let removed = try! #require(added.removing(2))
        #expect(removed.segments.map(\.coords) == g.segments.map(\.coords))
        let startRemoved = try! #require(g.removing(0))
        #expect(startRemoved.segments.first?.op == "m" && startRemoved.segments.first?.coords == [100, 0])
        // A rectangle grows a fifth corner as a polygon.
        let rect = PathGeometry(segments: [.init(op: "re", coords: [10, 10, 40, 20])])
        let pentagon = try! #require(rect.inserting(after: 1, x: 60, y: 20))
        #expect(pentagon.points.filter { $0.role == .anchor }.count == 5)
        // Curves split at the midpoint keeping the end anchor.
        let curve = PathGeometry(segments: [.init(op: "m", coords: [0, 0]), .init(op: "c", coords: [0, 50, 100, 50, 100, 0])])
        let split = try! #require(curve.inserting(after: 0, x: 50, y: 40))
        #expect(split.segments.map(\.op) == ["m", "c", "c"] && split.segments[2].coords.suffix(2) == [100, 0])
    }

    @Test
    func tableGainsAndLosesAVertexLosslessly() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let table = try #require(model.shapes.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height })
        let index = table.parts[0].objectIndex
        let points = try #require(try await PDFiumActor.run { () -> [PDFiumDocument.PathPoint]? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.pathPoints(originalData: data, pageIndex: 0, objectIndex: index)
        })
        let anchor = try #require(points.first { !$0.isControl })
        let added = try #require(try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingPathEdit(originalData: data, pageIndex: 0, objectIndex: index, edit: .insert(afterPoint: anchor.index, x: anchor.x + 5, y: anchor.y - 5))
        })
        let after = try #require(try await PDFiumActor.run { () -> [PDFiumDocument.PathPoint]? in
            let doc = try PDFiumDocument(data: added.data); defer { doc.close() }
            return try doc.pathPoints(originalData: added.data, pageIndex: 0, objectIndex: index)
        })
        #expect(after.count == points.count + 1)
        let removed = try #require(try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: added.data); defer { doc.close() }
            return try doc.splicingPathEdit(originalData: added.data, pageIndex: 0, objectIndex: index, edit: .remove(point: anchor.index + 1))
        })
        let back = try #require(try await PDFiumActor.run { () -> [PDFiumDocument.PathPoint]? in
            let doc = try PDFiumDocument(data: removed.data); defer { doc.close() }
            return try doc.pathPoints(originalData: removed.data, pageIndex: 0, objectIndex: index)
        })
        #expect(back.count == points.count)
        // Text never moved through any of it.
        let before = try await modelPage(data).raw.chars.filter { !$0.isGenerated }
        let now = try await modelPage(removed.data).raw.chars.filter { !$0.isGenerated }
        #expect(before.count == now.count)
        for (b, a) in zip(before, now) { #expect(abs(b.originX - a.originX) < 0.01 && abs(b.originY - a.originY) < 0.01) }
    }

    /// A path that both paints and clips: it moves, and the content after it is
    /// still clipped by the original (unmoved) path.
    @Test
    func clippingPathMovesAndKeepsItsClip() async throws {
        let content = "q 0 0 1 rg 20 20 60 40 re W f 1 0 0 rg 0 0 200 100 re f Q BT /F1 12 Tf 20 80 Td (Hello) Tj ET"
        let data = makeClassicPDF(contents: content)
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [0], transform: PDFiumDocument.transform(moving: 10, 5))
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        let b = result.newBounds[0]
        #expect(abs(b.minX - 30) < 0.5 && abs(b.minY - 25) < 0.5)
        // The red fill is still clipped to the original 20,20 60×40 box: render and sample.
        let image = try await PDFiumActor.run { () -> CGImage in
            let doc = try PDFiumDocument(data: result.data); defer { doc.close() }
            return try doc.renderPage(at: 0, pixelWidth: 400, pixelHeight: 200, scale: 2).cgImage
        }
        func rgb(_ px: Double, _ py: Double) -> (r: Int, g: Int, b: Int) { samplePixel(image, x: Int(px * 2), y: Int((100 - py) * 2)) }
        let outside = rgb(150, 80)        // outside the clip: page white
        #expect(outside.r > 240 && outside.g > 240 && outside.b > 240, "\(outside)")
        let insideRed = rgb(25, 22)       // inside the clip, left of the moved blue rect: red
        #expect(insideRed.r > 200 && insideRed.g < 80, "\(insideRed)")
        // The clipping path paints before its own clip applies, so the moved blue rect shows at its new place.
        let movedBlue = rgb(85, 62)
        #expect(movedBlue.b > 200 && movedBlue.r < 80, "\(movedBlue)")
    }
}
