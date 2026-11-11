import CPDFium
import Foundation

/// A glyph to re-emit at an exact baseline origin.
struct PinGlyph {
    let code: UInt32
    let x: Double
    let y: Double
}

/// The visual style shared by a run of pinned glyphs.
struct PinStyle {
    let font: FPDF_FONT
    let size: Float
    let r: UInt32, g: UInt32, b: UInt32, a: UInt32
    let renderMode: FPDF_TEXT_RENDERMODE
}

extension PDFiumDocument {

    /// Re-emits glyphs as text objects anchored at their exact original origins.
    ///
    /// Glyphs are grouped into words (spaces become advances, not glyphs) and each
    /// word is one object, so text extraction, search and copy see whole words.
    /// A word is split further only where the font's default advances wouldn't put
    /// the next glyph back on its original origin (i.e. where the producer
    /// kerned), which keeps positions exact. One glyph per object would also be
    /// exact, but PDFium's extractor then drops adjacent identical glyphs ("ll")
    /// and loses word spaces.
    ///
    /// - Parameter index: insert starting at this object index, or append if nil.
    /// - Returns: the number of objects inserted.
    @discardableResult
    func emitPinned(_ glyphs: [PinGlyph], style: PinStyle, page: FPDF_PAGE, at index: Int?) -> Int {
        let segments = planSegments(splitIntoWords(glyphs), style: style, page: page)
        var cursor = index
        for segment in segments {
            guard let obj = makePinnedObject(segment, style: style) else { continue }
            if let at = cursor {
                FPDFPage_InsertObjectAtIndex(page, obj, at)
                cursor = at + 1
            } else {
                FPDFPage_InsertObject(page, obj)
            }
        }
        return segments.count
    }

    /// Words: runs of non-space glyphs on one baseline, moving left to right.
    private func splitIntoWords(_ glyphs: [PinGlyph]) -> [[PinGlyph]] {
        var words: [[PinGlyph]] = []
        var current: [PinGlyph] = []
        for g in glyphs {
            if g.code == 32 {
                if !current.isEmpty { words.append(current); current = [] }
                continue
            }
            if let last = current.last, abs(last.y - g.y) > 0.5 || g.x < last.x {
                words.append(current)
                current = []
            }
            current.append(g)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Splits segments until each one reproduces its glyph origins exactly when
    /// drawn with default advances. Uses scratch objects that are removed again.
    private func planSegments(_ initial: [[PinGlyph]], style: PinStyle, page: FPDF_PAGE) -> [[PinGlyph]] {
        var accepted: [[PinGlyph]] = []
        var queue = initial.filter { $0.count > 1 }
        accepted.append(contentsOf: initial.filter { $0.count == 1 })

        var rounds = 0
        while !queue.isEmpty, rounds < 24 {
            rounds += 1
            var scratch: [(object: FPDF_PAGEOBJECT, segment: [PinGlyph])] = []
            for segment in queue {
                guard let obj = makePinnedObject(segment, style: style) else { continue }
                FPDFPage_InsertObject(page, obj)
                scratch.append((obj, segment))
            }
            let origins = originsByObject(page: page, objects: Set(scratch.map { ptrID($0.object) }))
            var next: [[PinGlyph]] = []
            for (obj, segment) in scratch {
                let got = origins[ptrID(obj)] ?? []
                if let split = firstMismatch(segment, got) {
                    next.append(Array(segment[..<split]))
                    let rest = Array(segment[split...])
                    if rest.count > 1 { next.append(rest) } else { accepted.append(rest) }
                } else {
                    accepted.append(segment)
                }
                FPDFPage_RemoveObject(page, obj)
                FPDFPageObj_Destroy(obj)
            }
            // A head of length 1 can't be split further.
            accepted.append(contentsOf: next.filter { $0.count == 1 })
            queue = next.filter { $0.count > 1 }
        }
        accepted.append(contentsOf: queue)
        // Keep left-to-right, top-to-bottom order for a sensible content stream.
        return accepted.sorted {
            guard let a = $0.first, let b = $1.first else { return false }
            return abs(a.y - b.y) > 0.5 ? a.y > b.y : a.x < b.x
        }
    }

    /// Index of the first glyph that doesn't land on its target, or nil if all do.
    private func firstMismatch(_ segment: [PinGlyph], _ got: [(x: Double, y: Double)]) -> Int? {
        guard got.count == segment.count else { return max(1, min(segment.count - 1, got.count)) }
        for (k, (want, have)) in zip(segment, got).enumerated() where k > 0 {
            if abs(want.x - have.x) > 0.05 || abs(want.y - have.y) > 0.05 { return k }
        }
        return nil
    }

    private func originsByObject(page: FPDF_PAGE, objects: Set<Int>) -> [Int: [(x: Double, y: Double)]] {
        guard let textPage = FPDFText_LoadPage(page) else { return [:] }
        defer { FPDFText_ClosePage(textPage) }
        var result: [Int: [(x: Double, y: Double)]] = [:]
        let count = Int(FPDFText_CountChars(textPage))
        for i in 0..<count {
            let i32 = Int32(i)
            guard FPDFText_IsGenerated(textPage, i32) == 0,
                  let obj = FPDFText_GetTextObject(textPage, i32) else { continue }
            let id = ptrID(obj)
            guard objects.contains(id) else { continue }
            var x: Double = 0, y: Double = 0
            FPDFText_GetCharOrigin(textPage, i32, &x, &y)
            result[id, default: []].append((x, y))
        }
        return result
    }

    private func makePinnedObject(_ segment: [PinGlyph], style: PinStyle) -> FPDF_PAGEOBJECT? {
        guard let first = segment.first,
              let obj = FPDFPageObj_CreateTextObj(rawHandle, style.font, style.size) else { return nil }
        let text = String(String.UnicodeScalarView(segment.compactMap { Unicode.Scalar($0.code) }))
        setObjectText(obj, text)
        var m = FS_MATRIX(a: 1, b: 0, c: 0, d: 1, e: Float(first.x), f: Float(first.y))
        FPDFPageObj_SetMatrix(obj, &m)
        FPDFPageObj_SetFillColor(obj, style.r, style.g, style.b, style.a)
        FPDFTextObj_SetTextRenderMode(obj, style.renderMode)
        return obj
    }
}
