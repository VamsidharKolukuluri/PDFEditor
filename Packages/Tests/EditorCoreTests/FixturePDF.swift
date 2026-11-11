import CoreGraphics
import CoreText
import Foundation

/// Generates the shared test fixture described in the brief (§6): an A4 page with
/// a coloured header band + centred serif bold title, a grey subtitle, a
/// three-line wrapped paragraph, a line mixing regular text and a bold red
/// amount, a ruled 3×3 table whose cells share baselines, a small image, and a
/// line of monospace text. CoreGraphics embeds the fonts as subsets.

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

enum FixturePDF {

    static let pageWidth: CGFloat = 595
    static let pageHeight: CGFloat = 842

    static func invoice() -> Data { withSerializedPDFContext { makeInvoice() } }

    private static func makeInvoice() -> Data {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data)!
        var mediaBox = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!

        ctx.beginPDFPage(nil)

        // Header band (filled rect) — one shape.
        ctx.setFillColor(CGColor(red: 0.20, green: 0.33, blue: 0.55, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 800, width: pageWidth, height: 42))

        // Centred serif bold title in the band.
        let title = CTFontCreateWithName("Times-Bold" as CFString, 24, nil)
        drawCentered(ctx, "Quarterly Report", font: title,
                     color: CGColor(gray: 1, alpha: 1), centerX: pageWidth / 2, baselineY: 810)

        // Grey subtitle.
        let subtitle = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        drawLeft(ctx, "Prepared for Acme Corporation", font: subtitle,
                 color: CGColor(gray: 0.5, alpha: 1), x: 72, baselineY: 780)

        // Three-line wrapped paragraph (left aligned, pitch 15, size 11).
        let body = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
        let black = CGColor(gray: 0, alpha: 1)
        drawLeft(ctx, "This document summarises the results for the period.", font: body, color: black, x: 72, baselineY: 750)
        drawLeft(ctx, "All figures are shown in US dollars and reflect the", font: body, color: black, x: 72, baselineY: 735)
        drawLeft(ctx, "consolidated totals across every regional office.", font: body, color: black, x: 72, baselineY: 720)

        // Mixed-style total line: regular black + bold red amount.
        drawRuns(ctx, x: 72, baselineY: 690, runs: [
            ("Total due: ", body, black),
            ("$1,250.00", CTFontCreateWithName("Helvetica-Bold" as CFString, 11, nil), CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1)),
        ])

        // Ruled 3×3 table whose cells share baselines.
        let cols: [CGFloat] = [72, 230, 390]
        let rowBaselines: [CGFloat] = [650, 625, 600]
        for (r, by) in rowBaselines.enumerated() {
            for (c, x) in cols.enumerated() {
                drawLeft(ctx, "R\(r + 1)C\(c + 1)", font: body, color: black, x: x, baselineY: by)
            }
        }
        // Grid lines (stroked) — all connected → one shape.
        ctx.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
        ctx.setLineWidth(0.5)
        let gridLeft: CGFloat = 60, gridRight: CGFloat = 520
        for y in [665, 640, 615, 590] as [CGFloat] {
            ctx.move(to: CGPoint(x: gridLeft, y: y))
            ctx.addLine(to: CGPoint(x: gridRight, y: y))
        }
        for x in [60, 220, 380, 520] as [CGFloat] {
            ctx.move(to: CGPoint(x: x, y: 590))
            ctx.addLine(to: CGPoint(x: x, y: 665))
        }
        ctx.strokePath()

        // Small image.
        if let image = makeSwatch() {
            ctx.draw(image, in: CGRect(x: 72, y: 520, width: 40, height: 40))
        }

        // Monospace line.
        let mono = CTFontCreateWithName("Menlo-Regular" as CFString, 11, nil)
        drawLeft(ctx, "let answer = 42;", font: mono, color: black, x: 72, baselineY: 495)

        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    // MARK: - Drawing helpers

    private static func drawLeft(_ ctx: CGContext, _ string: String, font: CTFont, color: CGColor, x: CGFloat, baselineY: CGFloat) {
        let line = makeLine(string, font: font, color: color)
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
    }

    private static func drawCentered(_ ctx: CGContext, _ string: String, font: CTFont, color: CGColor, centerX: CGFloat, baselineY: CGFloat) {
        let line = makeLine(string, font: font, color: color)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.textPosition = CGPoint(x: centerX - CGFloat(width) / 2, y: baselineY)
        CTLineDraw(line, ctx)
    }

    private static func drawRuns(_ ctx: CGContext, x: CGFloat, baselineY: CGFloat, runs: [(String, CTFont, CGColor)]) {
        let attributed = NSMutableAttributedString()
        for (text, font, color) in runs {
            attributed.append(NSAttributedString(string: text, attributes: [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: color,
            ]))
        }
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
    }

    private static func makeLine(_ string: String, font: CTFont, color: CGColor) -> CTLine {
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
        let attributed = CFAttributedStringCreate(nil, string as CFString, attrs as CFDictionary)!
        return CTLineCreateWithAttributedString(attributed)
    }

    private static func makeSwatch() -> CGImage? {
        let w = 40, h = 40
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let bmp = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bmp.setFillColor(CGColor(red: 0.95, green: 0.75, blue: 0.1, alpha: 1))
        bmp.fill(CGRect(x: 0, y: 0, width: w, height: h))
        bmp.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        bmp.fillEllipse(in: CGRect(x: 8, y: 8, width: 24, height: 24))
        return bmp.makeImage()
    }
}
