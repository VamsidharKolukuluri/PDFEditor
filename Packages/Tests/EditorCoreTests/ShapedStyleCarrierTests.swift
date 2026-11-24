import Foundation
import Testing
@testable import EditorCore
@testable import PDFiumKit

/// Carrying a unit's styles onto its replacement text.
struct ShapedStyleCarrierTests {

    /// A one-line unit: a bold lead word, then regular body text.
    private func unit(lead: String, body: String) -> TextUnit {
        func run(_ text: String, _ font: String, _ size: Double) -> Run {
            Run(text: text, fontName: font, fontSize: size, color: RawColor(r: 0, g: 0, b: 0, a: 1), fontWeight: 400,
                italic: false, isEmbedded: true, fontID: 0, textObjectIndex: 0, objectIndices: [0],
                baselineOffset: 0, minX: 0, maxX: 10)
        }
        let line = LineSegment(runs: [run(lead, "GeezaPro-Bold", 12), run(body, "GeezaPro", 12)],
                               baselineY: 100, bounds: EdgeRect(minX: 0, minY: 90, maxX: 200, maxY: 110), fontSize: 12)
        return TextUnit(id: 1, kind: .line, lines: [line], alignment: .right,
                        bounds: line.bounds, editable: true, notEditableReason: nil, primaryObjectIndex: nil, shapedScript: "Arabic")
    }

    @Test func theDominantStyleComesFirst() {
        let carried = ShapedStyleCarrier.carry(unit: unit(lead: "مهم", body: " هذا نص عربي عادي"), newText: "مهم هذا نص عربي عادي")
        #expect(carried.styles.map(\.fontName) == ["GeezaPro", "GeezaPro-Bold"])
        #expect(carried.dominant == 0)
    }

    @Test func unchangedTextKeepsEveryStyle() {
        let text = "مهم هذا نص عربي عادي"
        let carried = ShapedStyleCarrier.carry(unit: unit(lead: "مهم", body: " هذا نص عربي عادي"), newText: text)
        let leadCount = "مهم".unicodeScalars.count
        #expect(carried.faceOfScalar.prefix(leadCount).allSatisfy { $0 == 1 }, "the lead word should stay bold")
        #expect(carried.faceOfScalar.dropFirst(leadCount).allSatisfy { $0 == 0 }, "the body should stay regular")
    }

    @Test func aRewrittenBodyStaysRegularAndTheLeadStaysBold() {
        let carried = ShapedStyleCarrier.carry(unit: unit(lead: "مهم", body: " هذا نص عربي عادي"), newText: "مهم نص جديد تماما")
        let leadCount = "مهم".unicodeScalars.count
        #expect(carried.faceOfScalar.prefix(leadCount).allSatisfy { $0 == 1 })
        #expect(carried.faceOfScalar.dropFirst(leadCount).allSatisfy { $0 == 0 })
        #expect(carried.text(ofStyle: 1, in: "مهم نص جديد تماما") == "مهم")
    }

    @Test func typingInsideTheLeadWordTakesItsStyle() {
        // "مهم" → "مهمة": the new letter follows a bold one, so it is bold.
        let carried = ShapedStyleCarrier.carry(unit: unit(lead: "مهم", body: " هذا نص"), newText: "مهمة هذا نص")
        #expect(carried.faceOfScalar.prefix(4).allSatisfy { $0 == 1 })
        #expect(carried.faceOfScalar.dropFirst(4).allSatisfy { $0 == 0 })
    }

    @Test func aSingleStyleUnitHasOneFace() {
        func run(_ text: String) -> Run {
            Run(text: text, fontName: "Thonburi", fontSize: 11, color: RawColor(r: 0, g: 0, b: 0, a: 1), fontWeight: 400,
                italic: false, isEmbedded: true, fontID: 0, textObjectIndex: 0, objectIndices: [0], baselineOffset: 0, minX: 0, maxX: 10)
        }
        let line = LineSegment(runs: [run("สวัสดี")], baselineY: 0, bounds: EdgeRect(minX: 0, minY: 0, maxX: 10, maxY: 10), fontSize: 11)
        let unit = TextUnit(id: 1, kind: .line, lines: [line], alignment: .left, bounds: line.bounds,
                            editable: true, notEditableReason: nil, primaryObjectIndex: 0, shapedScript: "Thai")
        let carried = ShapedStyleCarrier.carry(unit: unit, newText: "สวัสดีชาวโลก")
        #expect(carried.styles.count == 1)
        #expect(carried.faceOfScalar.allSatisfy { $0 == 0 })
        #expect(carried.faceOfScalar.count == "สวัสดีชาวโลก".unicodeScalars.count)
    }
}
