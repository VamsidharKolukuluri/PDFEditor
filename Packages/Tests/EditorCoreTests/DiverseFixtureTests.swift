import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// A second, deliberately different fixture: three pages, a rotated page,
/// CJK text (CoreGraphics writes it as a Type0 / Identity-H font), a drawn PDF
/// page (form XObject), a clipped image, dashed strokes and a gradient. The
/// splicers must handle or cleanly decline every object and unit on it.
enum DiverseFixture {
    static func make() -> Data {
        withSerializedPDFContext {
            let data = NSMutableData()
            let consumer = CGDataConsumer(data: data)!
            var box = CGRect(x: 0, y: 0, width: 500, height: 400)
            let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!

            // Page 1: mixed scripts, a clipped image, a dashed line, a gradient.
            ctx.beginPDFPage(nil)
            draw(ctx, "Quarterly 概要 summary", font: CTFontCreateWithName("Hiragino Sans" as CFString, 14, nil), at: CGPoint(x: 40, y: 350))
            draw(ctx, "Plain Helvetica line", font: CTFontCreateWithName("Helvetica" as CFString, 12, nil), at: CGPoint(x: 40, y: 320))
            ctx.saveGState()
            ctx.addEllipse(in: CGRect(x: 300, y: 250, width: 120, height: 90))
            ctx.clip()
            ctx.draw(swatch(), in: CGRect(x: 280, y: 240, width: 160, height: 110))
            ctx.restoreGState()
            ctx.saveGState()
            ctx.setLineDash(phase: 0, lengths: [6, 3])
            ctx.setStrokeColor(CGColor(red: 0.2, green: 0.2, blue: 0.8, alpha: 1))
            ctx.setLineWidth(2)
            ctx.move(to: CGPoint(x: 40, y: 200)); ctx.addLine(to: CGPoint(x: 260, y: 200)); ctx.strokePath()
            ctx.restoreGState()
            let colors = [CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1), CGColor(red: 0.9, green: 0.2, blue: 0.3, alpha: 1)] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                ctx.saveGState()
                ctx.addRect(CGRect(x: 40, y: 60, width: 200, height: 80))
                ctx.clip()
                ctx.drawLinearGradient(gradient, start: CGPoint(x: 40, y: 60), end: CGPoint(x: 240, y: 140), options: [])
                ctx.restoreGState()
            }
            ctx.endPDFPage()

            // Page 2: rotated 90°, with text.
            ctx.beginPDFPage([kCGPDFContextMediaBox: NSValue(rect: NSRect(x: 0, y: 0, width: 500, height: 400)) as Any,
                              "Rotate" as CFString: 90] as CFDictionary)
            draw(ctx, "Rotated page text", font: CTFontCreateWithName("Helvetica-Bold" as CFString, 16, nil), at: CGPoint(x: 60, y: 300))
            ctx.endPDFPage()

            // Page 3: a form (another PDF's page drawn in) plus a paragraph.
            ctx.beginPDFPage(nil)
            if let inner = CGDataProvider(data: makeInner() as CFData).flatMap(CGPDFDocument.init), let page = inner.page(at: 1) {
                ctx.saveGState()
                ctx.translateBy(x: 260, y: 220)
                ctx.scaleBy(x: 0.4, y: 0.4)
                ctx.drawPDFPage(page)
                ctx.restoreGState()
            }
            let para = "Second fixture paragraph that wraps across a couple of lines so the planner has work to do on this page too."
            let font = CTFontCreateWithName("Times-Roman" as CFString, 11, nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)]
            let framesetter = CTFramesetterCreateWithAttributedString(CFAttributedStringCreate(nil, para as CFString, attrs as CFDictionary)!)
            let path = CGPath(rect: CGRect(x: 40, y: 200, width: 200, height: 150), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil), ctx)
            ctx.endPDFPage()
            ctx.closePDF()
            return data as Data
        }
    }

    private static func makeInner() -> Data {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data)!
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 10, width: 180, height: 80))
        draw(ctx, "Inner", font: CTFontCreateWithName("Helvetica" as CFString, 20, nil), at: CGPoint(x: 20, y: 40))
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    private static func draw(_ ctx: CGContext, _ text: String, font: CTFont, at p: CGPoint) {
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!)
        ctx.textPosition = p
        CTLineDraw(line, ctx)
    }

    private static func swatch() -> CGImage {
        let c = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        return c.makeImage()!
    }
}

@Suite(.serialized)
struct DiverseFixtureTests {
    private func model(_ data: Data, page: Int) async throws -> PageModel {
        try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return PageModelBuilder.build(from: doc.extractPage(at: page))
        }
    }

    @Test
    func pagesParseAndModel() async throws {
        let data = DiverseFixture.make()
        let file = try PDFFile(data: data)
        #expect(try file.pages().count == 3)
        let p1 = try await model(data, page: 0)
        #expect(p1.units.contains { $0.text.contains("概要") }, "\(p1.units.map(\.text))")
        #expect(!p1.images.isEmpty)
        let p3 = try await model(data, page: 2)
        #expect(p3.units.contains { $0.text.contains("Second fixture") })
    }

    /// CJK text is a Type0 / Identity-H font: the splicer's two-byte path.
    @Test
    func identityHTextSplices() async throws {
        let data = DiverseFixture.make()
        let p1 = try await model(data, page: 0)
        let unit = try #require(p1.units.first { $0.text.contains("概要") })
        let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY, maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        // Rearrange characters the font already draws.
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: unit.objectIndices, unitBounds: bounds,
                                        newText: "概要 Quarterly", alignment: .left, wrapsLines: false)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        #expect(result.coverageSatisfied, "\(result.uncoveredFontNames)")
        let after = try await model(result.data, page: 0)
        #expect(after.units.contains { $0.text.contains("概要 Quarterly") || $0.text.contains("概要Quarterly") }, "\(after.units.map(\.text))")
    }

    /// Every object on every page: move / delete / restyle apply with
    /// verification or decline cleanly, and only for a modelled reason.
    @Test
    func sweepEveryObjectOnEveryPage() async throws {
        let data = DiverseFixture.make()
        let file = try PDFFile(data: data)
        for pageIndex in 0..<(try file.pages().count) {
            let count = try await PDFiumActor.run { () -> Int in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return doc.pageObjectCount(at: pageIndex)
            }
            let m = try await model(data, page: pageIndex)
            let textObjects = Set(m.units.flatMap(\.objectIndices))
            for index in 0..<count where !textObjects.contains(index) {
                for variant in 0..<2 {
                    let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                        let doc = try PDFiumDocument(data: data); defer { doc.close() }
                        return variant == 0
                            ? try doc.splicingObjects(originalData: data, pageIndex: pageIndex, objectIndices: [index], transform: PDFiumDocument.transform(moving: 5, 5))
                            : try doc.splicingObjects(originalData: data, pageIndex: pageIndex, objectIndices: [index], delete: true)
                    }
                    if let outcome {
                        #expect(outcome.data.starts(with: data))
                        _ = try await model(outcome.data, page: pageIndex) // re-extracts without trouble
                    } else {
                        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
                        // Declines must come from the modelled guards, not from verification surprises.
                        #expect(!reason.contains("verify"), "page \(pageIndex) object \(index) variant \(variant): \(reason)")
                    }
                }
            }
        }
    }

    /// Text on a rotated page is left alone by both splicers (the model marks it
    /// non-editable), and nothing crashes.
    @Test
    func rotatedPageIsReportedNotEditable() async throws {
        let data = DiverseFixture.make()
        let p2 = try await model(data, page: 1)
        #expect(p2.rotation != 0)
        for unit in p2.units { #expect(!unit.editable) }
    }
}

/// Rotated pages: the model reports displayed geometry, `PageSpace` maps back,
/// and objects on them can be arranged.
@Suite(.serialized)
struct RotatedPageTests {
    @Test func pageSpaceRoundTrips() {
        for rotation in 0..<4 {
            let space = PageSpace(rotation: rotation, userWidth: 500, userHeight: 400)
            for (x, y) in [(0.0, 0.0), (500.0, 400.0), (60.0, 300.0), (123.4, 56.7)] {
                let d = space.toDisplay(x: x, y: y)
                let u = space.toUser(x: d.x, y: d.y)
                #expect(abs(u.x - x) < 1e-9 && abs(u.y - y) < 1e-9, "rotation \(rotation) \(x),\(y)")
                // Displayed coordinates stay inside the displayed page.
                let (dw, dh) = rotation % 2 == 1 ? (400.0, 500.0) : (500.0, 400.0)
                #expect(d.x >= -1e-9 && d.x <= dw + 1e-9 && d.y >= -1e-9 && d.y <= dh + 1e-9)
            }
            // A displayed translation maps to a user translation of the same length.
            let t = space.toUser(a: 1, b: 0, c: 0, d: 1, e: 10, f: 5)
            #expect(abs(hypot(t.e, t.f) - hypot(10, 5)) < 1e-9 && abs(t.a - 1) < 1e-9 && abs(t.d - 1) < 1e-9)
        }
    }

    @Test func rotatedPageModelIsInDisplayedSpaceAndArrangeable() async throws {
        let data = DiverseFixture.make()
        let (raw, model) = try await PDFiumActor.run { () -> (RawPageData, PageModel) in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            let raw = doc.extractPage(at: 1)
            return (raw, PageModelBuilder.build(from: raw))
        }
        #expect(raw.rotation == 1 && raw.width == 400 && raw.height == 500)
        let unit = try #require(model.units.first { $0.text.contains("Rotated") })
        // Drawn at user (60, 300) on a 500×400 page → displayed around x≈300, y≈440 on the 400×500 page.
        #expect(unit.bounds.minX >= 0 && unit.bounds.maxX <= 400 && unit.bounds.minY >= 0 && unit.bounds.maxY <= 500, "\(unit.bounds)")
        #expect(abs(unit.bounds.minX - 300) < 20 && unit.bounds.minY > 300, "\(unit.bounds)")

        // Move it 30 pt right / 10 pt down on screen, via the user-space mapping.
        let space = PageSpace(rotation: raw.rotation, displayWidth: raw.width, displayHeight: raw.height)
        let t = space.toUser(a: 1, b: 0, c: 0, d: 1, e: 30, f: -10)
        let ub = space.toUser(minX: unit.bounds.minX, minY: unit.bounds.minY, maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 1, objectIndices: unit.objectIndices,
                                        unitBounds: .init(minX: ub.minX, minY: ub.minY, maxX: ub.maxX, maxY: ub.maxY),
                                        newText: unit.flowingText, alignment: .left, wrapsLines: false, rewriteAll: true,
                                        transform: Matrix(a: t.a, b: t.b, c: t.c, d: t.d, e: t.e, f: t.f))
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let result = try #require(outcome, Comment(rawValue: reason))
        let after = try await PDFiumActor.run { () -> PageModel in
            let doc = try PDFiumDocument(data: result.data); defer { doc.close() }
            return PageModelBuilder.build(from: doc.extractPage(at: 1))
        }
        let moved = try #require(after.units.first { $0.text.contains("Rotated") })
        #expect(abs(moved.bounds.minX - (unit.bounds.minX + 30)) < 1 && abs(moved.bounds.minY - (unit.bounds.minY - 10)) < 1,
                "\(unit.bounds) -> \(moved.bounds)")
    }
}
