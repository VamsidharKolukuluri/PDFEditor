import CPDFium
import Foundation

/// Verifies that regenerating a page's content didn't move or recolour anything,
/// and repairs it if it did.
///
/// `FPDFPage_GenerateContent` re-serializes every object on the page. For text a
/// producer wrote as one kerned showing that PDFium splits into several objects,
/// the re-serialized objects can lose their per-glyph positioning and drift —
/// even when the edit was elsewhere on the page. The guard saves, reloads the
/// bytes, compares each object's glyph origins with what is in memory, and for any
/// object that moved re-emits its glyphs pinned to their exact origins, then
/// regenerates again. Untouched content therefore survives regeneration.
extension PDFiumDocument {

    private struct GuardGlyph: Equatable {
        let code: UInt32
        let x: Double
        let y: Double
        let rgba: UInt32   // packed fill colour
    }

    /// Regenerates `page`, verifies the saved result, repairs drifting objects and
    /// returns the final document bytes.
    func finalizePage(_ page: FPDF_PAGE, pageIndex: Int) throws -> Data {
        preserveObjectColors(page: page)
        FPDFPage_GenerateContent(page)
        var data = try saveToData()

        for _ in 0..<2 {
            let expected = glyphsByObjectIndex(page: page)
            let actual = try reloadedGlyphsByObjectIndex(data: data, pageIndex: pageIndex)
            let drifted = expected.keys.filter { index in
                guard let want = expected[index] else { return false }
                guard let got = actual[index], got.count == want.count else { return true }
                return zip(want, got).contains {
                    $0.code != $1.code || $0.rgba != $1.rgba || abs($0.x - $1.x) > 0.05 || abs($0.y - $1.y) > 0.05
                }
            }
            guard !drifted.isEmpty else { return data }
            // Pin drifting objects; process highest index first so earlier indices stay valid.
            for index in drifted.sorted(by: >) {
                guard let glyphs = expected[index] else { continue }
                pinObject(at: index, glyphs: glyphs, page: page)
            }
            preserveObjectColors(page: page)
            FPDFPage_GenerateContent(page)
            data = try saveToData()
        }
        return data
    }

    /// Glyph origins of every text object on an in-memory page, keyed by the
    /// object's index in the page's object list.
    private func glyphsByObjectIndex(page: FPDF_PAGE) -> [Int: [GuardGlyph]] {
        var indexByID: [Int: Int] = [:]
        let count = Int(FPDFPage_CountObjects(page))
        for i in 0..<count {
            if let obj = FPDFPage_GetObject(page, Int32(i)), FPDFPageObj_GetType(obj) == FPDF_PAGEOBJ_TEXT {
                indexByID[ptrID(obj)] = i
            }
        }
        guard let textPage = FPDFText_LoadPage(page) else { return [:] }
        defer { FPDFText_ClosePage(textPage) }
        var result: [Int: [GuardGlyph]] = [:]
        let chars = Int(FPDFText_CountChars(textPage))
        for i in 0..<chars {
            let i32 = Int32(i)
            guard FPDFText_IsGenerated(textPage, i32) == 0,
                  let obj = FPDFText_GetTextObject(textPage, i32),
                  let index = indexByID[ptrID(obj)] else { continue }
            let code = FPDFText_GetUnicode(textPage, i32)
            if code == 0 || code == 10 || code == 13 { continue }
            var x: Double = 0, y: Double = 0
            FPDFText_GetCharOrigin(textPage, i32, &x, &y)
            var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 255
            FPDFText_GetFillColor(textPage, i32, &r, &g, &b, &a)
            let rgba = (r & 0xFF) << 24 | (g & 0xFF) << 16 | (b & 0xFF) << 8 | (a & 0xFF)
            result[index, default: []].append(GuardGlyph(code: code, x: x, y: y, rgba: rgba))
        }
        return result
    }

    private func reloadedGlyphsByObjectIndex(data: Data, pageIndex: Int) throws -> [Int: [GuardGlyph]] {
        let reloaded = try PDFiumDocument(data: data, password: openPassword)
        defer { reloaded.close() }
        guard let page = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return [:] }
        defer { FPDF_ClosePage(page) }
        return reloaded.glyphsByObjectIndex(page: page)
    }

    /// Replaces the text object at `index` with word segments pinned
    /// to its exact origin, keeping the object's font, size, colour and mode.
    private func pinObject(at index: Int, glyphs: [GuardGlyph], page: FPDF_PAGE) {
        guard let obj = FPDFPage_GetObject(page, Int32(index)),
              FPDFPageObj_GetType(obj) == FPDF_PAGEOBJ_TEXT,
              let font = FPDFTextObj_GetFont(obj) else { return }
        var nominal: Float = 0
        _ = FPDFTextObj_GetFontSize(obj, &nominal)
        var m = FS_MATRIX()
        _ = FPDFPageObj_GetMatrix(obj, &m)
        let scale = sqrt(abs(Double(m.a) * Double(m.d) - Double(m.b) * Double(m.c)))
        let size = Float(Double(nominal) * (scale > 0 ? scale : 1))
        var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 255
        _ = FPDFPageObj_GetFillColor(obj, &r, &g, &b, &a)
        let mode = FPDFTextObj_GetTextRenderMode(obj)

        FPDFPage_RemoveObject(page, obj)
        FPDFPageObj_Destroy(obj)
        let style = PinStyle(font: font, size: size, r: r, g: g, b: b, a: a, renderMode: mode)
        emitPinned(glyphs.map { PinGlyph(code: $0.code, x: $0.x, y: $0.y) }, style: style, page: page, at: index)
    }
}
