import CoreGraphics
import CoreText
import Foundation

// Writes the brief's fixture page (header band + title, subtitle, wrapped
// paragraph, mixed-style total, ruled 3×3 table, image, monospace line) to a PDF,
// for manual QA. Usage: swift Scripts/make-sample-pdf.swift <output.pdf>

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "sample.pdf")
let data = NSMutableData()
let consumer = CGDataConsumer(data: data)!
var box = CGRect(x: 0, y: 0, width: 595, height: 842)
let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!

func line(_ text: String, _ fontName: String, _ size: CGFloat, _ color: CGColor) -> CTLine {
    let font = CTFontCreateWithName(fontName as CFString, size, nil)
    let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
    return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary))
}
func draw(_ l: CTLine, x: CGFloat, y: CGFloat) { ctx.textPosition = CGPoint(x: x, y: y); CTLineDraw(l, ctx) }
let black = CGColor(gray: 0, alpha: 1)

ctx.beginPDFPage(nil)
ctx.setFillColor(CGColor(red: 0.20, green: 0.33, blue: 0.55, alpha: 1))
ctx.fill(CGRect(x: 0, y: 800, width: 595, height: 42))
let title = line("Quarterly Report", "Times-Bold", 24, CGColor(gray: 1, alpha: 1))
draw(title, x: (595 - CGFloat(CTLineGetTypographicBounds(title, nil, nil, nil))) / 2, y: 810)
draw(line("Prepared for Acme Corporation", "Helvetica", 12, CGColor(gray: 0.5, alpha: 1)), x: 72, y: 780)
draw(line("This document summarises the results for the period.", "Helvetica", 11, black), x: 72, y: 750)
draw(line("All figures are shown in US dollars and reflect the", "Helvetica", 11, black), x: 72, y: 735)
draw(line("consolidated totals across every regional office.", "Helvetica", 11, black), x: 72, y: 720)

let total = NSMutableAttributedString(string: "Total due: ", attributes: [
    kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica" as CFString, 11, nil),
    kCTForegroundColorAttributeName as NSAttributedString.Key: black])
total.append(NSAttributedString(string: "$1,250.00", attributes: [
    kCTFontAttributeName as NSAttributedString.Key: CTFontCreateWithName("Helvetica-Bold" as CFString, 11, nil),
    kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1)]))
draw(CTLineCreateWithAttributedString(total), x: 72, y: 690)

for (r, y) in [650, 625, 600].enumerated() {
    for (c, x) in [72, 230, 390].enumerated() {
        draw(line("R\(r + 1)C\(c + 1)", "Helvetica", 11, black), x: CGFloat(x), y: CGFloat(y))
    }
}
ctx.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
ctx.setLineWidth(0.5)
for y in [665, 640, 615, 590] as [CGFloat] { ctx.move(to: CGPoint(x: 60, y: y)); ctx.addLine(to: CGPoint(x: 520, y: y)) }
for x in [60, 220, 380, 520] as [CGFloat] { ctx.move(to: CGPoint(x: x, y: 590)); ctx.addLine(to: CGPoint(x: x, y: 665)) }
ctx.strokePath()

let bmp = CGContext(data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
bmp.setFillColor(CGColor(red: 0.95, green: 0.75, blue: 0.1, alpha: 1)); bmp.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
bmp.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1)); bmp.fillEllipse(in: CGRect(x: 8, y: 8, width: 24, height: 24))
ctx.draw(bmp.makeImage()!, in: CGRect(x: 72, y: 520, width: 40, height: 40))
draw(line("let answer = 42;", "Menlo-Regular", 11, black), x: 72, y: 495)
ctx.endPDFPage()
ctx.closePDF()
try (data as Data).write(to: output)
print("wrote \(output.path)")
