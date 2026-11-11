import CPDFium
import Foundation

extension PDFiumDocument {
    public enum TextAlignmentHint: Sendable { case left, center, right }

    public struct ReplaceOutcome: Sendable {
        public let data: Data
        public let usedOriginalFont: Bool
        /// Whether the chosen font actually encodes every new character.
        public let coverageSatisfied: Bool
    }

    /// Replaces the text of a single text object. Reuses the object's own font when
    /// the new characters are in its coverage (pixel-identical to the surroundings);
    /// otherwise, if `fallbackFontData` is supplied, embeds that font instead. The
    /// new text is placed by `alignment` relative to the original object's box, and
    /// text objects sharing the edited baseline are frozen in place.
    ///
    /// Operates on this (copied) document; a failed/uncovered edit returns
    /// `coverageSatisfied == false` so the caller can discard it.
    public func replacingTextObject(
        pageIndex: Int,
        objectIndex: Int,
        newText: String,
        alignment: TextAlignmentHint = .left,
        fallbackFontData: Data? = nil
    ) throws -> ReplaceOutcome {
        let doc = rawHandle
        guard let page = FPDF_LoadPage(doc, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }

        guard let oldObj = FPDFPage_GetObject(page, Int32(objectIndex)),
              FPDFPageObj_GetType(oldObj) == FPDF_PAGEOBJ_TEXT,
              let originalFont = FPDFTextObj_GetFont(oldObj) else {
            throw PDFiumError.renderFailed
        }

        var nominalSize: Float = 0
        _ = FPDFTextObj_GetFontSize(oldObj, &nominalSize)
        var oldMatrix = FS_MATRIX()
        _ = FPDFPageObj_GetMatrix(oldObj, &oldMatrix)
        let matrixScale = sqrt(abs(Double(oldMatrix.a) * Double(oldMatrix.d)
            - Double(oldMatrix.b) * Double(oldMatrix.c)))
        let effectiveSize = Float(Double(nominalSize) * (matrixScale > 0 ? matrixScale : 1))

        var fr: UInt32 = 0, fg: UInt32 = 0, fb: UInt32 = 0, fa: UInt32 = 255
        _ = FPDFPageObj_GetFillColor(oldObj, &fr, &fg, &fb, &fa)
        let renderMode = FPDFTextObj_GetTextRenderMode(oldObj)

        let origin = firstGlyphOrigin(page: page, object: oldObj)
        var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
        _ = FPDFPageObj_GetBounds(oldObj, &ol, &ob, &or, &ot)
        let leftX = Double(ol), rightX = Double(or), centerX = Double(ol + or) / 2

        let siblings = captureBaselineSiblings(page: page, excludingIDs: [ptrID(oldObj)], baselines: [origin.y])
        // Coverage of the original font: the characters the page already draws
        // with it. A subset's encoding can name characters it has no glyph for.
        let drawnByOriginal = drawnCharacters(page: page, font: originalFont)

        FPDFPage_RemoveObject(page, oldObj)
        FPDFPageObj_Destroy(oldObj)

        // Load an embedded fallback font once, if provided.
        var embeddedFont: FPDF_FONT?
        if let fallbackFontData {
            embeddedFont = loadEmbeddedFont(doc: doc, program: fallbackFontData)
        }

        // Builds, positions and inserts a text object with `font`; returns it and
        // whether it round-trips (covers the text).
        func makeObject(font: FPDF_FONT) -> (object: FPDF_PAGEOBJECT, covers: Bool)? {
            guard let obj = FPDFPageObj_CreateTextObj(doc, font, effectiveSize) else { return nil }
            setObjectText(obj, newText)
            // Provisional placement at the original left/baseline.
            var m = FS_MATRIX(a: 1, b: 0, c: 0, d: 1, e: Float(leftX), f: Float(origin.y))
            FPDFPageObj_SetMatrix(obj, &m)
            FPDFPageObj_SetFillColor(obj, fr, fg, fb, fa)
            FPDFTextObj_SetTextRenderMode(obj, renderMode)

            // Re-place for centre/right using the measured width.
            var nl: Float = 0, nb: Float = 0, nr: Float = 0, nt: Float = 0
            _ = FPDFPageObj_GetBounds(obj, &nl, &nb, &nr, &nt)
            let width = Double(nr - nl)
            let x: Double
            switch alignment {
            case .left: x = origin.x
            case .center: x = centerX - width / 2
            case .right: x = rightX - width
            }
            m.e = Float(x)
            FPDFPageObj_SetMatrix(obj, &m)

            FPDFPage_InsertObject(page, obj)
            FPDFPage_GenerateContent(page)
            let covers = Self.textMatches(extracted: roundTripText(page: page, object: obj), expected: newText)
            return (obj, covers)
        }

        // Prefer the original font; fall back to the embedded font if needed.
        var usedOriginal = true
        var covered = false
        if let first = makeObject(font: originalFont) {
            let alreadyDrawn = newText.unicodeScalars.allSatisfy { drawnByOriginal.contains($0.value) }
            if first.covers && alreadyDrawn {
                covered = true
            } else if let embeddedFont {
                // Discard the uncovered original-font object, then try the fallback.
                FPDFPage_RemoveObject(page, first.object)
                FPDFPageObj_Destroy(first.object)
                if let second = makeObject(font: embeddedFont) {
                    usedOriginal = false
                    covered = second.covers
                }
            }
            // else: no fallback — keep the best-effort object; covered stays false.
        }

        reemitSiblingsPinned(doc: doc, page: page, siblings: siblings)
        let data = try finalizePage(page, pageIndex: pageIndex)
        return ReplaceOutcome(data: data, usedOriginalFont: usedOriginal, coverageSatisfied: covered)
    }

    /// Regenerates a page's content with no edits and returns the saved bytes.
    /// Used to characterize `FPDFPage_GenerateContent`'s re-encoding behaviour.
    public func regenerateOnly(pageIndex: Int) throws -> Data {
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        FPDFPage_GenerateContent(page)
        return try saveToData()
    }

    struct CapturedGlyph { let text: String; let x: Double; let y: Double }
    struct CapturedSibling {
        let object: FPDF_PAGEOBJECT
        let font: FPDF_FONT
        let size: Float
        let r: UInt32, g: UInt32, b: UInt32, a: UInt32
        let renderMode: FPDF_TEXT_RENDERMODE
        let glyphs: [CapturedGlyph]
    }

    /// Captures text objects (other than `excludingIDs`) whose first glyph sits on
    /// one of `baselines` — the same visual lines as the edit — recording each
    /// glyph's character and exact origin so they can be re-emitted pinned.
    func captureBaselineSiblings(page: FPDF_PAGE, excludingIDs: Set<Int>, baselines: [Double]) -> [CapturedSibling] {
        guard !baselines.isEmpty, let textPage = FPDFText_LoadPage(page) else { return [] }
        defer { FPDFText_ClosePage(textPage) }

        let count = Int(FPDFText_CountChars(textPage))
        // Group glyphs by owning object pointer, preserving order.
        var order: [Int] = []
        var byObject: [Int: (handle: FPDF_PAGEOBJECT, glyphs: [CapturedGlyph])] = [:]
        for i in 0..<count {
            let i32 = Int32(i)
            guard let obj = FPDFText_GetTextObject(textPage, i32), !excludingIDs.contains(ptrID(obj)) else { continue }
            let code = FPDFText_GetUnicode(textPage, i32)
            if code == 10 || code == 13 { continue }   // keep spaces (code 32)
            var x: Double = 0, y: Double = 0
            FPDFText_GetCharOrigin(textPage, i32, &x, &y)
            let id = Int(bitPattern: UnsafeRawPointer(obj))
            let text = Unicode.Scalar(code).map(String.init) ?? ""
            if byObject[id] == nil { byObject[id] = (obj, []); order.append(id) }
            byObject[id]?.glyphs.append(CapturedGlyph(text: text, x: x, y: y))
        }

        var result: [CapturedSibling] = []
        for id in order {
            guard let entry = byObject[id], let first = entry.glyphs.first else { continue }
            guard baselines.contains(where: { abs(first.y - $0) < 2.0 }) else { continue }
            guard let font = FPDFTextObj_GetFont(entry.handle) else { continue }
            var nominal: Float = 0
            _ = FPDFTextObj_GetFontSize(entry.handle, &nominal)
            var m = FS_MATRIX()
            _ = FPDFPageObj_GetMatrix(entry.handle, &m)
            let scale = sqrt(abs(Double(m.a) * Double(m.d) - Double(m.b) * Double(m.c)))
            let size = Float(Double(nominal) * (scale > 0 ? scale : 1))
            var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 255
            _ = FPDFPageObj_GetFillColor(entry.handle, &r, &g, &b, &a)
            let mode = FPDFTextObj_GetTextRenderMode(entry.handle)
            result.append(CapturedSibling(object: entry.handle, font: font, size: size,
                                          r: r, g: g, b: b, a: a, renderMode: mode, glyphs: entry.glyphs))
        }
        return result
    }

    /// Removes each captured sibling and re-creates its glyphs as individual text
    /// objects pinned to their exact origins, so GenerateContent can't shift them.
    func reemitSiblingsPinned(doc: FPDF_DOCUMENT, page: FPDF_PAGE, siblings: [CapturedSibling]) {
        for sibling in siblings {
            FPDFPage_RemoveObject(page, sibling.object)
            FPDFPageObj_Destroy(sibling.object)
            let style = PinStyle(font: sibling.font, size: sibling.size, r: sibling.r, g: sibling.g,
                                 b: sibling.b, a: sibling.a, renderMode: sibling.renderMode)
            let glyphs = sibling.glyphs.compactMap { g -> PinGlyph? in
                guard let scalar = g.text.unicodeScalars.first else { return nil }
                return PinGlyph(code: scalar.value, x: g.x, y: g.y)
            }
            emitPinned(glyphs, style: style, page: page, at: nil)
        }
    }

    /// Re-applies every path and text object's fill and stroke colours so a full
    /// GenerateContent re-encode writes them (otherwise it drops them: filled
    /// backgrounds and coloured text turn black).
    func preserveObjectColors(page: FPDF_PAGE) {
        let count = Int(FPDFPage_CountObjects(page))
        for i in 0..<count {
            guard let obj = FPDFPage_GetObject(page, Int32(i)) else { continue }
            let type = FPDFPageObj_GetType(obj)
            // Paths and text both lose fill colour on a full re-encode.
            guard type == FPDF_PAGEOBJ_PATH || type == FPDF_PAGEOBJ_TEXT else { continue }
            var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 0
            if FPDFPageObj_GetFillColor(obj, &r, &g, &b, &a) != 0 {
                FPDFPageObj_SetFillColor(obj, r, g, b, a)
            }
            var sr: UInt32 = 0, sg: UInt32 = 0, sb: UInt32 = 0, sa: UInt32 = 0
            if FPDFPageObj_GetStrokeColor(obj, &sr, &sg, &sb, &sa) != 0 {
                FPDFPageObj_SetStrokeColor(obj, sr, sg, sb, sa)
            }
        }
    }

    /// Loads a font program for embedding as a CID font. Bare CFF (PostScript
    /// outlines, e.g. SF Mono) goes in as CIDFontType0C; everything else as TrueType.
    func loadEmbeddedFont(doc: FPDF_DOCUMENT, program: Data) -> FPDF_FONT? {
        let isCFF = program.count > 4 && program[program.startIndex] == 1 && program[program.startIndex + 1] == 0
            && (1...4).contains(program[program.startIndex + 3])
        return program.withUnsafeBytes { raw in
            FPDFText_LoadFont(doc, raw.bindMemory(to: UInt8.self).baseAddress, UInt32(program.count),
                              isCFF ? FPDF_FONT_TYPE1 : FPDF_FONT_TRUETYPE, 1)
        }
    }

    /// The characters drawn with `font` anywhere on the page.
    func drawnCharacters(page: FPDF_PAGE, font: FPDF_FONT) -> Set<UInt32> {
        guard let textPage = FPDFText_LoadPage(page) else { return [] }
        defer { FPDFText_ClosePage(textPage) }
        var result = Set<UInt32>()
        let count = Int(FPDFText_CountChars(textPage))
        for i in 0..<count {
            let i32 = Int32(i)
            guard FPDFText_IsGenerated(textPage, i32) == 0,
                  let obj = FPDFText_GetTextObject(textPage, i32),
                  FPDFTextObj_GetFont(obj) == font else { continue }
            result.insert(FPDFText_GetUnicode(textPage, i32))
        }
        return result
    }

    /// Finds the baseline origin of the first glyph belonging to `object`.
    func firstGlyphOrigin(page: FPDF_PAGE, object: FPDF_PAGEOBJECT) -> (x: Double, y: Double) {
        guard let textPage = FPDFText_LoadPage(page) else { return (0, 0) }
        defer { FPDFText_ClosePage(textPage) }
        let count = Int(FPDFText_CountChars(textPage))
        for i in 0..<count where FPDFText_GetTextObject(textPage, Int32(i)) == object {
            var x: Double = 0, y: Double = 0
            FPDFText_GetCharOrigin(textPage, Int32(i), &x, &y)
            return (x, y)
        }
        return (0, 0)
    }

    /// Sets a text object's string from a Swift `String` (UTF-16LE, NUL-terminated).
    func setObjectText(_ object: FPDF_PAGEOBJECT, _ text: String) {
        var utf16 = Array(text.utf16)
        utf16.append(0)
        utf16.withUnsafeBufferPointer { buf in
            _ = FPDFText_SetText(object, buf.baseAddress)
        }
    }

    /// Reads a text object's string back (UTF-16LE), for coverage verification.
    /// Whether text read back from an object is the text that was set. PDFium's
    /// extractor adds a generated space when another object continues the same
    /// baseline (e.g. the next table cell), so extra whitespace at the ends is not
    /// a coverage failure.
    static func textMatches(extracted: String, expected: String) -> Bool {
        if extracted == expected { return true }
        let trimmed = extracted.trimmingCharacters(in: .whitespaces)
        return trimmed == expected.trimmingCharacters(in: .whitespaces)
    }

    func roundTripText(page: FPDF_PAGE, object: FPDF_PAGEOBJECT) -> String {
        guard let textPage = FPDFText_LoadPage(page) else { return "" }
        defer { FPDFText_ClosePage(textPage) }

        let byteLen = FPDFTextObj_GetText(object, textPage, nil, 0)
        guard byteLen > 0 else { return "" }
        let unitCount = Int(byteLen) / 2
        var buffer = [UInt16](repeating: 0, count: unitCount)
        let written = buffer.withUnsafeMutableBufferPointer { ptr in
            FPDFTextObj_GetText(object, textPage, ptr.baseAddress, byteLen)
        }
        guard written > 0 else { return "" }
        // Drop the trailing NUL.
        if buffer.last == 0 { buffer.removeLast() }
        return String(decoding: buffer, as: UTF16.self)
    }
}
