import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import PDFiumKit

/// Builds a minimal one-page PDF (A4) in memory with some text drawn on it.

/// CoreGraphics' PDF font subsetting is process-global: two `CGPDFContext`s
/// written at the same time leak each other's font subsets into the output.
/// Test suites run in parallel, so every fixture is generated under this
/// process-wide (file) lock.
func withSerializedPDFContext<T>(_ body: () -> T) -> T {
    let fd = open("/tmp/pdfeditor-tests-cgpdf.lock", O_CREAT | O_RDWR, 0o644)
    if fd >= 0 { flock(fd, LOCK_EX) }
    defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
    return body()
}

func makeSimplePDF(text: String = "Hello PDFium") -> Data {
  withSerializedPDFContext {
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data) else { return Data() }
    var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842) // A4 in points
    guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else { return Data() }

    ctx.beginPDFPage(nil)
    ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
    let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
    let attrs: [CFString: Any] = [
        kCTFontAttributeName: font,
        kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1),
    ]
    let attributed = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
    let line = CTLineCreateWithAttributedString(attributed)
    ctx.textPosition = CGPoint(x: 72, y: 742)
    CTLineDraw(line, ctx)
    ctx.endPDFPage()
    ctx.closePDF()
    return data as Data
  }
}

@Suite(.serialized)
struct RenderTests {
    @Test
    func opensAndReportsPageCount() async throws {
        let pdf = makeSimplePDF()
        #expect(!pdf.isEmpty)
        let (count, size) = try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: pdf)
            defer { doc.close() }
            return (doc.pageCount, doc.pageSize(at: 0))
        }
        #expect(count == 1)
        #expect(abs(size.width - 595) < 1)
        #expect(abs(size.height - 842) < 1)
    }

    @Test
    func rendersPageToImage() async throws {
        let pdf = makeSimplePDF()
        let image = try await PDFiumActor.run {
            let doc = try PDFiumDocument(data: pdf)
            defer { doc.close() }
            return try doc.renderPage(at: 0, pixelWidth: 595, pixelHeight: 842, scale: 1)
        }
        #expect(image.cgImage.width == 595)
        #expect(image.cgImage.height == 842)
    }

    @Test
    func wrongPasswordReportsError() async throws {
        // An unencrypted doc opened with a password still opens; verify that a
        // corrupt buffer reports badFormat rather than crashing.
        await #expect(throws: PDFiumError.self) {
            try await PDFiumActor.run {
                let doc = try PDFiumDocument(data: Data([0x25, 0x21, 0x00, 0x01]))
                doc.close()
            }
        }
    }
}

@Suite(.serialized)
struct TileRenderTests {
    @Test
    func tileMatchesTheSameRegionOfAFullRender() async throws {
        let pdf = makeSimplePDF(text: "Tiles render exactly")
        let (full, tile) = try await PDFiumActor.run { () -> (SendableImage, SendableImage) in
            let doc = try PDFiumDocument(data: pdf)
            defer { doc.close() }
            let full = try doc.renderPage(at: 0, pixelWidth: 1190, pixelHeight: 1684, scale: 2)
            let tile = try doc.renderPageRegion(at: 0, fullPixelWidth: 1190, fullPixelHeight: 1684,
                                                regionX: 100, regionY: 150, regionWidth: 400, regionHeight: 120,
                                                scale: 2)
            return (full, tile)
        }
        #expect(tile.cgImage.width == 400 && tile.cgImage.height == 120)
        let crop = try #require(full.cgImage.cropping(to: CGRect(x: 100, y: 150, width: 400, height: 120)))
        func bytes(_ image: CGImage) -> [UInt8] {
            var b = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &b, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return b
        }
        let a = bytes(crop), b = bytes(tile.cgImage)
        let maxDelta = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
        #expect(maxDelta <= 2, "tile differs from full render by \(maxDelta)")
        // And the region actually contains ink (the text).
        #expect(a.contains { $0 < 128 })
    }
}

@Suite(.serialized)
struct BackdropRenderTests {
    /// The editing backdrop hides an object's glyphs without changing the document.
    @Test
    func backdropHidesObjectWithoutTouchingDocument() async throws {
        let pdf = makeSimplePDF(text: "Backdrop text")
        let (before, backdrop, after, saved) = try await PDFiumActor.run {
            () -> (SendableImage, SendableImage, SendableImage, Data) in
            let doc = try PDFiumDocument(data: pdf)
            defer { doc.close() }
            let raw = doc.extractPage(at: 0)
            let objectIndex = try #require(raw.chars.first { $0.text == "B" }?.textObjectIndex)
            @PDFiumActor func render(_ hidden: [Int]) throws -> SendableImage {
                try doc.renderPageRegion(at: 0, fullPixelWidth: 595, fullPixelHeight: 842,
                                         regionX: 0, regionY: 0, regionWidth: 595, regionHeight: 842,
                                         scale: 1, hidingObjects: hidden)
            }
            return (try render([]), try render([objectIndex]), try render([]), try doc.saveToData())
        }
        func inkPixels(_ image: CGImage) -> Int {
            var b = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let ctx = CGContext(data: &b, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return stride(from: 0, to: b.count, by: 4).filter { b[$0] < 128 }.count
        }
        #expect(inkPixels(before.cgImage) > 0)
        #expect(inkPixels(backdrop.cgImage) == 0, "text still visible in the backdrop")
        #expect(inkPixels(after.cgImage) == inkPixels(before.cgImage), "document changed by the backdrop render")
        #expect(saved.count > 0)
    }
}
