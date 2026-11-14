import CoreText
import Foundation

/// Pages of shaped, reordered text drawn the way macOS itself draws them, so the
/// PDF operators are the ones a printed or exported document really contains.
enum ComplexScriptFixture {
    static let arabic = "مرحبا بالعالم"
    static let hebrew = "שלום עולם"
    static let hindi = "नमस्ते दुनिया"

    static func page(_ lines: [(String, String)], size: CGSize = CGSize(width: 400, height: 300),
                     leading: CGFloat = 40) -> Data {
        withSerializedPDFContext { make(lines, size: size, leading: leading) }
    }

    private static func make(_ lines: [(String, String)], size: CGSize, leading: CGFloat) -> Data {
        let out = NSMutableData()
        guard let consumer = CGDataConsumer(data: out) else { return Data() }
        var box = CGRect(origin: .zero, size: size)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
        ctx.beginPDFPage(nil)
        var y = size.height - 50
        for (text, family) in lines {
            let font = CTFontCreateWithName(family as CFString, 18, nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                          kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
            guard let attributed = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary) else { continue }
            let line = CTLineCreateWithAttributedString(attributed)
            ctx.textPosition = CGPoint(x: 40, y: y)
            CTLineDraw(line, ctx)
            y -= leading
        }
        ctx.endPDFPage()
        ctx.closePDF()
        return out as Data
    }
}
