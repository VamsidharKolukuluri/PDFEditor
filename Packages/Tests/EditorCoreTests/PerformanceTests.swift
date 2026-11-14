import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import EditorCore
@testable import PDFiumKit
@testable import PDFSyntax

/// Budgets on a 300-page document: opening the syntax layer, modelling a page
/// and splicing an edit deep in the file must each stay well under a second.
@Suite(.serialized)
struct PerformanceTests {
    static func bigDocument(pages: Int) -> Data {
        withSerializedPDFContext {
            let data = NSMutableData()
            let consumer = CGDataConsumer(data: data)!
            var box = CGRect(x: 0, y: 0, width: 595, height: 842)
            let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
            let font = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)]
            for p in 0..<pages {
                ctx.beginPDFPage(nil)
                for line in 0..<40 {
                    let text = "Page \(p + 1) line \(line + 1): the quick brown fox jumps over the lazy dog 0123456789"
                    let ct = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!)
                    ctx.textPosition = CGPoint(x: 50, y: 790 - Double(line) * 18)
                    CTLineDraw(ct, ctx)
                }
                ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 1))
                ctx.stroke(CGRect(x: 40, y: 40, width: 515, height: 760))
                ctx.endPDFPage()
            }
            ctx.closePDF()
            return data as Data
        }
    }

    @Test
    func threeHundredPagesStayFast() async throws {
        let data = Self.bigDocument(pages: 300)
        #expect(data.count > 500_000)

        let t0 = Date()
        let file = try PDFFile(data: data)
        let pages = try file.pages()
        let parse = Date().timeIntervalSince(t0)
        #expect(pages.count == 300)
        #expect(parse < 0.5, "parsing the file took \(parse)s")

        // Time the work inside the actor, not the wait to get on to it. Every
        // PDFium call in the whole test run goes through one global actor, so a
        // stopwatch started out here measures how busy the machine is.
        let (raw, model, modelTime) = try await PDFiumActor.run { () -> (RawPageData, PageModel, TimeInterval) in
            let t1 = Date()
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            let raw = doc.extractPage(at: 150)
            let model = PageModelBuilder.build(from: raw)
            return (raw, model, Date().timeIntervalSince(t1))
        }
        #expect(modelTime < 0.5, "modelling page 151 took \(modelTime)s")
        #expect(model.units.contains { $0.text.contains("Page 151 line 20") })

        // Line 20 sits at y = 790 - 19 × 18; its text object is what the fast path edits.
        let lineChar = try #require(raw.chars.first { !$0.isGenerated && abs($0.originY - (790 - 19 * 18)) < 1 })
        let index = lineChar.textObjectIndex
        let (outcome, splice) = try await PDFiumActor.run { () -> (PDFiumDocument.SpliceOutcome?, TimeInterval) in
            let t2 = Date()
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            let result = try doc.splicingTextObject(originalData: data, pageIndex: 150, objectIndex: index,
                                                    newText: "Page 151 line 20: edited", alignment: .left)
            return (result, Date().timeIntervalSince(t2))
        }
        let result = try #require(outcome)
        #expect(result.coverageSatisfied)
        print(String(format: "PERF parse=%.3fs model=%.3fs splice=%.3fs (splice/parse=%.1f×)",
                     parse, modelTime, splice, splice / max(parse, 0.0001)))
        #expect(splice < 0.8, "splicing on page 151 took \(splice)s")
        #expect(result.data.count - data.count < 3000)
    }
}
