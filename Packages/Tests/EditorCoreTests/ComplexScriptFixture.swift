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

    /// A page whose text is drawn turned by `quarterTurns`, the way a scan of
    /// a sideways sheet ends up: the glyphs are rotated in the page's own
    /// coordinates, and a `/Rotate` on the page is what sets them upright again
    /// for a reader.
    static func turnedPage(_ text: String, family: String = "Helvetica",
                           quarterTurns: Int, size: CGSize = CGSize(width: 400, height: 300)) -> Data {
        withSerializedPDFContext { makeTurned(text, family: family, quarterTurns: quarterTurns, size: size) }
    }

    private static func makeTurned(_ text: String, family: String, quarterTurns: Int, size: CGSize) -> Data {
        let out = NSMutableData()
        guard let consumer = CGDataConsumer(data: out) else { return Data() }
        var box = CGRect(origin: .zero, size: size)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
        ctx.beginPDFPage(nil)
        ctx.saveGState()
        ctx.translateBy(x: size.width / 2, y: size.height / 2)
        ctx.rotate(by: CGFloat(quarterTurns) * .pi / 2)
        let font = CTFontCreateWithName(family as CFString, 18, nil)
        for (i, line) in text.split(separator: "|").enumerated() {
            let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                          kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
            guard let attributed = CFAttributedStringCreate(nil, String(line) as CFString, attrs as CFDictionary) else { continue }
            ctx.textPosition = CGPoint(x: -100, y: 40 - CGFloat(i) * 23)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), ctx)
        }
        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()
        return out as Data
    }

    /// A page whose lines are made of several runs, each with its own family
    /// and point size — a heading word before body text, say.
    static func mixedPage(_ lines: [[(text: String, family: String, points: CGFloat)]],
                          size: CGSize = CGSize(width: 420, height: 300), leading: CGFloat = 23) -> Data {
        withSerializedPDFContext { makeMixed(lines, size: size, leading: leading) }
    }

    private static func makeMixed(_ lines: [[(text: String, family: String, points: CGFloat)]],
                                  size: CGSize, leading: CGFloat) -> Data {
        let out = NSMutableData()
        guard let consumer = CGDataConsumer(data: out) else { return Data() }
        var box = CGRect(origin: .zero, size: size)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
        ctx.beginPDFPage(nil)
        var y = size.height - 50
        for line in lines {
            let joined = CFAttributedStringCreateMutable(nil, 0)!
            for run in line {
                let font = CTFontCreateWithName(run.family as CFString, run.points, nil)
                let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                              kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
                guard let piece = CFAttributedStringCreate(nil, run.text as CFString, attrs as CFDictionary) else { continue }
                CFAttributedStringReplaceAttributedString(joined, CFRange(location: CFAttributedStringGetLength(joined), length: 0), piece)
            }
            ctx.textPosition = CGPoint(x: 40, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(joined), ctx)
            y -= leading
        }
        ctx.endPDFPage()
        ctx.closePDF()
        return out as Data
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
