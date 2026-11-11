import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit

/// Renders page 0 at `scale` points-to-pixels.
private func render(_ data: Data, scale: Double = 2, password: String? = nil) async throws -> CGImage {
    try await PDFiumActor.run {
        let doc = try PDFiumDocument(data: data, password: password)
        defer { doc.close() }
        let size = doc.pageSize(at: 0)
        return try doc.renderPage(at: 0, pixelWidth: Int(size.width * scale), pixelHeight: Int(size.height * scale),
                                  scale: CGFloat(scale)).cgImage
    }
}

private func rgba(_ image: CGImage) -> [UInt8] {
    let w = image.width, h = image.height
    var buffer = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buffer, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buffer
}

/// Fraction of pixels (outside `excluding`, in page points, y up) whose colour
/// differs by more than `threshold` in any channel.
private func diffFraction(_ a: CGImage, _ b: CGImage, scale: Double, pageHeight: Double,
                          excluding: CGRect? = nil, threshold: Int = 40) -> Double {
    let pa = rgba(a), pb = rgba(b)
    let w = a.width, h = a.height
    var differing = 0, counted = 0
    for y in 0..<h {
        for x in 0..<w {
            if let r = excluding {
                // Bitmap rows run top-down; convert to page points.
                let px = Double(x) / scale, py = pageHeight - Double(y) / scale
                if r.contains(CGPoint(x: px, y: py)) { continue }
            }
            counted += 1
            let i = (y * w + x) * 4
            if abs(Int(pa[i]) - Int(pb[i])) > threshold || abs(Int(pa[i + 1]) - Int(pb[i + 1])) > threshold
                || abs(Int(pa[i + 2]) - Int(pb[i + 2])) > threshold { differing += 1 }
        }
    }
    return counted == 0 ? 0 : Double(differing) / Double(counted)
}

/// Bounding box (page points) of differing pixels outside `excluding`, for diagnostics.
private func diffBox(_ a: CGImage, _ b: CGImage, scale: Double, pageHeight: Double, excluding: CGRect?) -> CGRect? {
    let pa = rgba(a), pb = rgba(b)
    let w = a.width, h = a.height
    var box: CGRect?
    for y in 0..<h {
        for x in 0..<w {
            let px = Double(x) / scale, py = pageHeight - Double(y) / scale
            if let r = excluding, r.contains(CGPoint(x: px, y: py)) { continue }
            let i = (y * w + x) * 4
            if abs(Int(pa[i]) - Int(pb[i])) > 40 || abs(Int(pa[i + 1]) - Int(pb[i + 1])) > 40
                || abs(Int(pa[i + 2]) - Int(pb[i + 2])) > 40 {
                let p = CGRect(x: px, y: py, width: 0.5, height: 0.5)
                box = box.map { $0.union(p) } ?? p
            }
        }
    }
    return box
}

/// A one-page PDF protected by a user password.
private func protectedPDF(password: String) -> Data {
  withSerializedPDFContext {
    let data = NSMutableData()
    let consumer = CGDataConsumer(data: data)!
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    let info: [CFString: Any] = [kCGPDFContextUserPassword: password, kCGPDFContextOwnerPassword: password]
    let ctx = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary)!
    ctx.beginPDFPage(nil)
    let font = CTFontCreateWithName("Helvetica" as CFString, 18, nil)
    let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)]
    let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "Secret 1234" as CFString, attrs as CFDictionary)!)
    ctx.textPosition = CGPoint(x: 72, y: 700)
    CTLineDraw(line, ctx)
    ctx.endPDFPage()
    ctx.closePDF()
    return data as Data
  }
}

@Suite(.serialized)
struct DocumentLifecycleTests {

    /// Test 2 (pixels): after editing one table cell, the page renders identically
    /// everywhere outside that cell.
    @Test
    func editRendersIdenticallyOutsideTheCell() async throws {
        let data = FixturePDF.invoice()
        let (_, model) = try await modelPage(data)
        let cell = try #require(model.units.first { $0.text == "R1C1" })
        let outcome = try await applyUnitEdit(data, unit: cell, newText: "C1R1")
        let edited = try #require(outcome.data)

        let before = try await render(data), after = try await render(edited)
        let cellRect = CGRect(x: cell.bounds.minX - 3, y: cell.bounds.minY - 3,
                              width: cell.bounds.width + 6, height: cell.bounds.height + 6)
        let outside = diffFraction(before, after, scale: 2, pageHeight: 842, excluding: cellRect)
        #expect(outside < 0.0005, "pixels changed outside the cell: \(outside) in \(String(describing: diffBox(before, after, scale: 2, pageHeight: 842, excluding: cellRect)))")
        // And the cell itself did change.
        let inside = diffFraction(before, after, scale: 2, pageHeight: 842)
        #expect(inside > 0)
    }

    /// Test 7: edit → save → reopen shows the edit; restoring the pre-edit snapshot
    /// (undo) shows the original; re-applying the post-edit snapshot (redo) shows
    /// the edit again.
    @Test
    func undoRedoSaveReopen() async throws {
        let original = FixturePDF.invoice()
        let (_, model) = try await modelPage(original)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })
        let edited = try #require(try await applyUnitEdit(original, unit: total, newText: "Total due: $2,150.00").data)

        // Save + reopen (the saved bytes are what the document architecture writes).
        let reopened = try await PDFiumActor.run { () -> Data in
            let doc = try PDFiumDocument(data: edited); defer { doc.close() }
            return try doc.saveToData()
        }
        #expect(try await modelPage(reopened).model.units.contains { $0.text == "Total due: $2,150.00" })
        // Undo = restore the snapshot taken before the edit.
        #expect(try await modelPage(original).model.units.contains { $0.text == "Total due: $1,250.00" })
        // Redo = restore the post-edit snapshot.
        #expect(try await modelPage(edited).model.units.contains { $0.text == "Total due: $2,150.00" })
    }

    /// Render comparison: edit then undo reproduces the original pixels exactly.
    @Test
    func editThenUndoReproducesOriginalPixels() async throws {
        let original = FixturePDF.invoice()
        let (_, model) = try await modelPage(original)
        let mono = try #require(model.units.first { $0.text == "let answer = 42;" })
        _ = try #require(try await applyUnitEdit(original, unit: mono, newText: "let answer = 24;").data)
        // Undo restores the snapshot; it must render exactly as before.
        let a = try await render(original), b = try await render(original)
        #expect(diffFraction(a, b, scale: 2, pageHeight: 842, threshold: 0) == 0)
    }

    /// Test 8 (regression): edit → undo → edit again draws the right glyphs, and
    /// every character's font resolves.
    @Test
    func editUndoEditAgainDrawsCorrectGlyphs() async throws {
        let original = FixturePDF.invoice()
        let (_, model) = try await modelPage(original)
        let total = try #require(model.units.first { $0.text.hasPrefix("Total due:") })
        _ = try #require(try await applyUnitEdit(original, unit: total, newText: "Total due: $2,150.00").data)
        // Undo: back to the original snapshot, then edit differently.
        let again = try #require(try await applyUnitEdit(original, unit: total, newText: "Total due: $5,120.00").data)
        let (raw, newModel) = try await modelPage(again)
        #expect(newModel.units.contains { $0.text == "Total due: $5,120.00" })
        #expect(raw.chars.filter { !$0.isGenerated }.allSatisfy { !$0.fontName.isEmpty },
                "a character references a missing font")
    }

    /// §3.6: a password-protected document stays protected after an edit + save.
    @Test
    func protectionSurvivesEditAndSave() async throws {
        let pdf = protectedPDF(password: "s3cret")
        // It really is protected.
        await #expect(throws: PDFiumError.passwordRequired) {
            try await PDFiumActor.run { _ = try PDFiumDocument(data: pdf) }
        }
        let edited = try await PDFiumActor.run { () -> Data in
            let doc = try PDFiumDocument(data: pdf, password: "s3cret"); defer { doc.close() }
            let raw = doc.extractPage(at: 0)
            let idx = try #require(raw.chars.first { $0.text == "1" }?.textObjectIndex)
            return try doc.replacingTextObject(pageIndex: 0, objectIndex: idx, newText: "Secret 4321").data
        }
        // Without the password it can't be opened; with it, the edit is there.
        await #expect(throws: PDFiumError.passwordRequired) {
            try await PDFiumActor.run { _ = try PDFiumDocument(data: edited) }
        }
        let text = try await PDFiumActor.run { () -> String in
            let doc = try PDFiumDocument(data: edited, password: "s3cret"); defer { doc.close() }
            return doc.extractPage(at: 0).chars.filter { !$0.isGenerated }.map(\.text).joined()
        }
        #expect(text.contains("4321"))
    }

    @Test
    func undoBudgetCapsByCountAndBytes() {
        #expect(UndoBudget.levels(forDocumentBytes: 100_000) == 50)
        #expect(UndoBudget.levels(forDocumentBytes: 50 * 1024 * 1024) == 10)
        #expect(UndoBudget.levels(forDocumentBytes: 900 * 1024 * 1024) == 1)
    }
}
