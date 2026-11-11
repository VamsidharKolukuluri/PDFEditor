import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// Inserting new content as incremental updates.
@Suite(.serialized)
struct ObjectInsertTests {
    private func insert(_ data: Data, _ object: PDFiumDocument.NewObject) async throws -> PDFiumDocument.ObjectSpliceOutcome? {
        try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingInsert(originalData: data, pageIndex: 0, object: object)
        }
    }

    @Test
    func rectangleAndLineAppearOnTop() async throws {
        let data = FixturePDF.invoice()
        let (_, before) = try await modelPage(data)
        let rect = PDFiumDocument.PageRect(minX: 400, minY: 480, maxX: 520, maxY: 560)
        let r1 = try #require(try await insert(data, .rectangle(rect, fill: RawColor(r: 0.2, g: 0.6, b: 0.3, a: 1), stroke: RawColor(r: 0, g: 0, b: 0, a: 1), lineWidth: 1.5)))
        #expect(r1.data.starts(with: data))
        let r2 = try #require(try await insert(r1.data, .line(x0: 72, y0: 470, x1: 300, y1: 470, stroke: RawColor(r: 1, g: 0, b: 0, a: 1), lineWidth: 2)))
        let (_, after) = try await modelPage(r2.data)
        #expect(after.shapes.count >= before.shapes.count + 1)
        let added = try #require(after.shapes.flatMap(\.parts).first { abs($0.bounds.minX - 400) < 2 && abs($0.bounds.maxX - 520) < 2 })
        #expect(added.hasFill && added.hasStroke)
        #expect(abs(added.lineWidth - 1.5) < 0.05)
        #expect(after.units.count == before.units.count)
    }

    @Test
    func textIsInsertedWithAnEmbeddedFontAndIsEditable() async throws {
        let data = FixturePDF.invoice()
        let face = try #require(FallbackFontProvider.embeddable(family: "Georgia", matching: "Helvetica"))
        let package = try #require(EmbeddedFontBuilder.package(for: face, text: "Added note"))
        let outcome = try #require(try await insert(data, .text("Added note", x: 72, baseline: 450, size: 14, color: RawColor(r: 0, g: 0, b: 0.5, a: 1), font: package)))
        let (raw, model) = try await modelPage(outcome.data)
        let unit = try #require(model.units.first { $0.text == "Added note" })
        #expect(unit.editable)
        #expect(abs(unit.lines[0].baselineY - 450) < 0.5 && abs(unit.bounds.minX - 72) < 0.6)
        let a = try #require(raw.chars.first { !$0.isGenerated && $0.text == "A" && abs($0.originY - 450) < 0.5 })
        #expect(a.fontName.contains("Georgia") && abs(a.fontSize - 14) < 0.1 && a.fill.b > 0.4)
        let index = try #require(unit.primaryObjectIndex)
        let edited = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
            let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
            return try doc.splicingTextObject(originalData: outcome.data, pageIndex: 0, objectIndex: index, newText: "Added", alignment: .left)
        }
        #expect(edited?.coverageSatisfied == true)
    }

    @Test
    func imagesInsertAsJPEGPassthroughAndAsFlateRGBA() async throws {
        let data = FixturePDF.invoice()
        func bitmap(alpha: Bool) -> CGImage {
            let ctx = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue)!
            if alpha { ctx.clear(CGRect(x: 0, y: 0, width: 40, height: 30)) } else { ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30)) }
            ctx.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1))
            ctx.fill(CGRect(x: 5, y: 5, width: 30, height: 20))
            return ctx.makeImage()!
        }
        func encode(_ image: CGImage, _ type: CFString) -> Data {
            let out = NSMutableData()
            let dest = CGImageDestinationCreateWithData(out, type, 1, nil)!
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
            return out as Data
        }
        let jpeg = encode(bitmap(alpha: false), "public.jpeg" as CFString)
        let png = encode(bitmap(alpha: true), "public.png" as CFString)
        let r1 = try #require(try await insert(data, .image(jpeg, rect: .init(minX: 300, minY: 560, maxX: 380, maxY: 620))))
        let r2 = try #require(try await insert(r1.data, .image(png, rect: .init(minX: 400, minY: 560, maxX: 480, maxY: 620))))
        let (_, model) = try await modelPage(r2.data)
        #expect(model.images.count == 3)
        #expect(model.images.contains { abs($0.bounds.minX - 300) < 0.5 && $0.pixelWidth == 40 })
        #expect(model.images.contains { abs($0.bounds.minX - 400) < 0.5 && $0.pixelHeight == 30 })
        let file = try PDFFile(data: r2.data)
        let xobjects = file.resolve(try file.pages()[0].resources["XObject"] ?? .null).dictValue ?? [:]
        let filters = xobjects.values.map { file.resolve($0)["Filter"]?.nameValue ?? "" }
        #expect(filters.contains("DCTDecode") && filters.contains("FlateDecode"))
        #expect(xobjects.values.contains { file.resolve($0)["SMask"] != nil })
    }

    @Test
    func replacingAnImageKeepsItsFrame() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let image = try #require(model.images.first)
        let ctx = CGContext(data: nil, width: 64, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0.4, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 16))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
        let bytes = out as Data
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingReplaceImage(originalData: data, pageIndex: 0, objectIndex: image.objectIndex, imageData: bytes)
        }
        let result = try #require(outcome)
        let (_, after) = try await modelPage(result.data)
        let replaced = try #require(after.images.first)
        #expect(replaced.pixelWidth == 64 && replaced.pixelHeight == 16)
        #expect(abs(replaced.bounds.minX - image.bounds.minX) < 0.01 && abs(replaced.bounds.maxY - image.bounds.maxY) < 0.01)
        #expect(after.images.count == model.images.count)
    }
}

/// Bring to front / send to back.
@Suite(.serialized)
struct ZOrderTests {
    @Test
    func imageMovesToFrontAndBack() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let image = try #require(model.images.first)
        let count = try await PDFiumActor.run { () -> Int in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return doc.pageObjectCount(at: 0)
        }
        #expect(image.objectIndex < count - 1, "the image is already in front")

        let front = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingZOrder(originalData: data, pageIndex: 0, objectIndices: [image.objectIndex], toFront: true)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let frontResult = try #require(front, Comment(rawValue: reason))
        #expect(frontResult.data.starts(with: data))
        let (_, afterFront) = try await modelPage(frontResult.data)
        let movedImage = try #require(afterFront.images.first)
        #expect(movedImage.objectIndex == count - 1, "image is at \(movedImage.objectIndex) of \(count)")
        #expect(abs(movedImage.bounds.minX - image.bounds.minX) < 0.5 && abs(movedImage.bounds.minY - image.bounds.minY) < 0.5)
        #expect(afterFront.units.count == model.units.count)

        let back = try await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: frontResult.data); defer { doc.close() }
            return try doc.splicingZOrder(originalData: frontResult.data, pageIndex: 0, objectIndices: [movedImage.objectIndex], toFront: false)
        }
        let backReason = await PDFiumDocument.lastSpliceDecline ?? "-"
        let backResult = try #require(back, Comment(rawValue: backReason))
        let (_, afterBack) = try await modelPage(backResult.data)
        let backImage = try #require(afterBack.images.first)
        #expect(backImage.objectIndex == 0, "image is at \(backImage.objectIndex)")
        #expect(abs(backImage.bounds.minX - image.bounds.minX) < 0.5)
        #expect(afterBack.units.count == model.units.count)
    }
}
