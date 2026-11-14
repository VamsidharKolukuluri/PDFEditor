import CPDFium
import Foundation

/// Converts an opaque PDFium handle into a stable integer identity for grouping.
/// The pointer is never dereferenced off the actor; only compared for equality.
func ptrID(_ p: OpaquePointer?) -> Int {
    guard let p else { return 0 }
    return Int(bitPattern: UnsafeRawPointer(p))
}

/// Common ligatures expanded for editing, per the brief.
let ligatureMap: [Character: String] = [
    "\u{FB00}": "ff", "\u{FB01}": "fi", "\u{FB02}": "fl",
    "\u{FB03}": "ffi", "\u{FB04}": "ffl", "\u{FB05}": "st", "\u{FB06}": "st",
]

extension PDFiumDocument {
    /// Extracts everything on a page into a `Sendable` `RawPageData`.
    public func extractPage(at index: Int) -> RawPageData {
        let doc = rawHandle
        guard let page = FPDF_LoadPage(doc, Int32(index)) else {
            return RawPageData(index: index, width: 0, height: 0, rotation: 0,
                               chars: [], images: [], paths: [], forms: [], annotations: [])
        }
        defer { FPDF_ClosePage(page) }

        var size = FS_SIZEF()
        FPDF_GetPageSizeByIndexF(doc, Int32(index), &size)
        let rotation = Int(FPDFPage_GetRotation(page))

        let chars = extractChars(page: page)
        let (images, paths, forms) = extractObjects(page: page)
        let annotations = extractAnnotations(page: page)

        return RawPageData(
            index: index,
            width: Double(size.width), height: Double(size.height),
            rotation: rotation,
            chars: chars, images: images, paths: paths, forms: forms,
            annotations: annotations
        )
    }

    // MARK: - Characters

    private func extractChars(page: FPDF_PAGE) -> [RawChar] {
        guard let textPage = FPDFText_LoadPage(page) else { return [] }
        defer { FPDFText_ClosePage(textPage) }

        let count = Int(FPDFText_CountChars(textPage))
        guard count > 0 else { return [] }

        // Map each text object's pointer identity to its index in the page's
        // object list, so edits can target objects stably by index.
        var objectIndexByID: [Int: Int] = [:]
        let objCount = Int(FPDFPage_CountObjects(page))
        for i in 0..<objCount {
            if let obj = FPDFPage_GetObject(page, Int32(i)) {
                objectIndexByID[ptrID(obj)] = i
            }
        }

        var fontCache: [Int: (name: String, weight: Int, flags: Int, italic: Double, embedded: Bool)] = [:]
        var renderModeCache: [Int: Bool] = [:]
        var result: [RawChar] = []
        result.reserveCapacity(count)

        for i in 0..<count {
            let i32 = Int32(i)
            let codepoint = FPDFText_GetUnicode(textPage, i32)

            var box = FS_RECTF()
            FPDFText_GetLooseCharBox(textPage, i32, &box)
            var ox: Double = 0, oy: Double = 0
            FPDFText_GetCharOrigin(textPage, i32, &ox, &oy)
            // Effective point size = nominal font size × text-matrix scale. Many
            // producers (CoreGraphics especially) set the font size to 1 and carry
            // the real size in the text matrix, so the nominal value alone is wrong.
            var matrix = FS_MATRIX()
            let matrixScale: Double = FPDFText_GetMatrix(textPage, i32, &matrix) != 0
                ? sqrt(abs(Double(matrix.a) * Double(matrix.d) - Double(matrix.b) * Double(matrix.c)))
                : 1
            let fontSize = FPDFText_GetFontSize(textPage, i32) * (matrixScale > 0 ? matrixScale : 1)
            let angle = Double(FPDFText_GetCharAngle(textPage, i32))
            let isGenerated = FPDFText_IsGenerated(textPage, i32) != 0

            var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 255
            FPDFText_GetFillColor(textPage, i32, &r, &g, &b, &a)

            let textObj = FPDFText_GetTextObject(textPage, i32)
            let objID = ptrID(textObj)

            let isInvisible: Bool
            if let cached = renderModeCache[objID] {
                isInvisible = cached
            } else {
                let mode = textObj.map { FPDFTextObj_GetTextRenderMode($0) }
                let inv = (mode == FPDF_TEXTRENDERMODE_INVISIBLE)
                renderModeCache[objID] = inv
                isInvisible = inv
            }

            let fontHandle = textObj.flatMap { FPDFTextObj_GetFont($0) }
            let fontID = ptrID(fontHandle)
            let fontInfo: (name: String, weight: Int, flags: Int, italic: Double, embedded: Bool)
            if let cached = fontCache[fontID] {
                fontInfo = cached
            } else {
                fontInfo = Self.readFontInfo(fontHandle)
                fontCache[fontID] = fontInfo
            }

            let scalar = Unicode.Scalar(codepoint).map(String.init) ?? ""
            let text = Self.expandLigatures(scalar)

            result.append(RawChar(
                text: text, unicode: codepoint,
                left: Double(box.left), top: Double(box.top),
                right: Double(box.right), bottom: Double(box.bottom),
                originX: ox, originY: oy, fontSize: fontSize, angle: angle,
                fill: RawColor(r: Double(r) / 255, g: Double(g) / 255, b: Double(b) / 255, a: Double(a) / 255),
                isGenerated: isGenerated, isInvisible: isInvisible,
                textObjectID: objID, textObjectIndex: objectIndexByID[objID] ?? -1,
                fontID: fontID, fontName: fontInfo.name,
                fontWeight: fontInfo.weight, fontFlags: fontInfo.flags,
                italicAngle: fontInfo.italic, isEmbedded: fontInfo.embedded
            ))
        }
        return result
    }

    private static func expandLigatures(_ s: String) -> String {
        guard s.count == 1, let ch = s.first, let expanded = ligatureMap[ch] else { return s }
        return expanded
    }

    private static func readFontInfo(_ font: FPDF_FONT?) -> (name: String, weight: Int, flags: Int, italic: Double, embedded: Bool) {
        guard let font else { return ("", 400, 0, 0, false) }
        let name = readCString { buf, len in FPDFFont_GetBaseFontName(font, buf, len) }
        let weight = Int(FPDFFont_GetWeight(font))
        let flags = Int(FPDFFont_GetFlags(font))
        var italic: Int32 = 0
        FPDFFont_GetItalicAngle(font, &italic)
        let embedded = FPDFFont_GetIsEmbedded(font) == 1
        return (name, weight > 0 ? weight : 400, flags, Double(italic), embedded)
    }

    // MARK: - Page objects

    private func extractObjects(page: FPDF_PAGE) -> ([RawImage], [RawPath], [RawFormObject]) {
        var images: [RawImage] = []
        var paths: [RawPath] = []
        var forms: [RawFormObject] = []

        let count = Int(FPDFPage_CountObjects(page))
        for i in 0..<count {
            guard let obj = FPDFPage_GetObject(page, Int32(i)) else { continue }
            let type = FPDFPageObj_GetType(obj)
            var l: Float = 0, bm: Float = 0, rt: Float = 0, tp: Float = 0
            FPDFPageObj_GetBounds(obj, &l, &bm, &rt, &tp)

            switch type {
            case FPDF_PAGEOBJ_IMAGE:
                var w: UInt32 = 0, h: UInt32 = 0
                FPDFImageObj_GetImagePixelSize(obj, &w, &h)
                images.append(RawImage(left: Double(l), bottom: Double(bm), right: Double(rt), top: Double(tp),
                                       pixelWidth: Int(w), pixelHeight: Int(h), objectIndex: i))
            case FPDF_PAGEOBJ_PATH:
                let hasStroke = objHasStroke(obj)
                let hasFill = objHasFill(obj)
                let rules = horizontalRules(obj: obj, bounds: (Double(l), Double(bm), Double(rt), Double(tp)),
                                            hasStroke: hasStroke, hasFill: hasFill)
                var width: Float = 0
                FPDFPageObj_GetStrokeWidth(obj, &width)
                var fr: UInt32 = 0, fg: UInt32 = 0, fb: UInt32 = 0, fa: UInt32 = 0
                let hasFillColor = FPDFPageObj_GetFillColor(obj, &fr, &fg, &fb, &fa) != 0
                var sr: UInt32 = 0, sg: UInt32 = 0, sb: UInt32 = 0, sa: UInt32 = 0
                let hasStrokeColor = FPDFPageObj_GetStrokeColor(obj, &sr, &sg, &sb, &sa) != 0
                paths.append(RawPath(left: Double(l), bottom: Double(bm), right: Double(rt), top: Double(tp),
                                     hasStroke: hasStroke, hasFill: hasFill, horizontalRules: rules, objectIndex: i,
                                     lineWidth: hasStroke ? Double(width) : 0,
                                     fillColor: hasFill && hasFillColor ? RawColor(r: Double(fr) / 255, g: Double(fg) / 255, b: Double(fb) / 255, a: Double(fa) / 255) : nil,
                                     strokeColor: hasStroke && hasStrokeColor ? RawColor(r: Double(sr) / 255, g: Double(sg) / 255, b: Double(sb) / 255, a: Double(sa) / 255) : nil))
            case FPDF_PAGEOBJ_FORM:
                forms.append(RawFormObject(left: Double(l), bottom: Double(bm), right: Double(rt), top: Double(tp), objectIndex: i))
            default:
                break
            }
        }
        return (images, paths, forms)
    }

    /// What a path is actually painted with. The colours in the graphics state
    /// say nothing about this on their own: a path used only to set a clip is
    /// never painted, yet it carries whatever stroke and fill colour happened
    /// to be current, and would otherwise be taken for a drawn shape.
    private func objHasStroke(_ obj: FPDF_PAGEOBJECT) -> Bool {
        guard painted(obj).stroke else { return false }
        var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 0
        guard FPDFPageObj_GetStrokeColor(obj, &r, &g, &b, &a) != 0 else { return false }
        return a > 0
    }

    private func objHasFill(_ obj: FPDF_PAGEOBJECT) -> Bool {
        guard painted(obj).fill else { return false }
        var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 0
        guard FPDFPageObj_GetFillColor(obj, &r, &g, &b, &a) != 0 else { return false }
        return a > 0
    }

    /// The painting operator the path was drawn with. When PDFium can't say,
    /// both are assumed, which is the older and more forgiving reading.
    private func painted(_ obj: FPDF_PAGEOBJECT) -> (fill: Bool, stroke: Bool) {
        var fillMode: Int32 = 0
        var stroke: FPDF_BOOL = 0
        guard FPDFPath_GetDrawMode(obj, &fillMode, &stroke) != 0 else { return (true, true) }
        return (fillMode != FPDF_FILLMODE_NONE, stroke != 0)
    }

    /// Extracts horizontal rules from a path: any near-horizontal line segment,
    /// transformed into page space by the object matrix.
    private func horizontalRules(obj: FPDF_PAGEOBJECT, bounds: (Double, Double, Double, Double),
                                 hasStroke: Bool, hasFill: Bool) -> [HorizontalRule] {
        // Nothing painted, nothing to see: a clip path is not a line on a page.
        guard hasStroke || hasFill else { return [] }
        let pathHeight = bounds.3 - bounds.1
        var matrix = FS_MATRIX()
        let hasMatrix = FPDFPageObj_GetMatrix(obj, &matrix) != 0
        func tx(_ x: Double, _ y: Double) -> (Double, Double) {
            guard hasMatrix else { return (x, y) }
            return (Double(matrix.a) * x + Double(matrix.c) * y + Double(matrix.e),
                    Double(matrix.b) * x + Double(matrix.d) * y + Double(matrix.f))
        }

        let segCount = Int(FPDFPath_CountSegments(obj))
        var rules: [HorizontalRule] = []
        var prev: (Double, Double)?
        let yTol = 0.6
        for s in 0..<segCount {
            guard let seg = FPDFPath_GetPathSegment(obj, Int32(s)) else { continue }
            var px: Float = 0, py: Float = 0
            FPDFPathSegment_GetPoint(seg, &px, &py)
            let pt = tx(Double(px), Double(py))
            let type = FPDFPathSegment_GetType(seg)
            if type == FPDF_SEGMENT_LINETO, let p0 = prev, abs(p0.1 - pt.1) < yTol {
                rules.append(HorizontalRule(y: (p0.1 + pt.1) / 2,
                                            x0: min(p0.0, pt.0), x1: max(p0.0, pt.0),
                                            pathHeight: pathHeight, stroked: hasStroke))
            }
            prev = pt
        }

        // Thin stroked rectangle / line with no explicit horizontal LINETO: use
        // the top and bottom edges of the bounding box.
        let (l, b, r, t) = bounds
        if rules.isEmpty && hasStroke {
            let height = t - b
            if height < yTol {
                rules.append(HorizontalRule(y: (t + b) / 2, x0: l, x1: r, pathHeight: height, stroked: hasStroke))
            } else {
                rules.append(HorizontalRule(y: t, x0: l, x1: r, pathHeight: height, stroked: hasStroke))
                rules.append(HorizontalRule(y: b, x0: l, x1: r, pathHeight: height, stroked: hasStroke))
            }
        }
        return rules
    }

    // MARK: - Annotations

    private func extractAnnotations(page: FPDF_PAGE) -> [RawAnnotation] {
        let count = Int(FPDFPage_GetAnnotCount(page))
        var result: [RawAnnotation] = []
        for i in 0..<count {
            guard let annot = FPDFPage_GetAnnot(page, Int32(i)) else { continue }
            defer { FPDFPage_CloseAnnot(annot) }
            let subtype = Int(FPDFAnnot_GetSubtype(annot))
            var rect = FS_RECTF()
            guard FPDFAnnot_GetRect(annot, &rect) != 0 else { continue }
            result.append(RawAnnotation(subtype: subtype,
                                        left: Double(rect.left), bottom: Double(rect.bottom),
                                        right: Double(rect.right), top: Double(rect.top)))
        }
        return result
    }
}

/// Reads a PDFium string accessor that follows the (buffer, length)→length
/// convention for `char*` buffers (length includes the NUL terminator).
func readCString(_ accessor: (UnsafeMutablePointer<CChar>?, Int) -> Int) -> String {
    let needed = accessor(nil, 0)
    guard needed > 1 else { return "" }
    var buffer = [CChar](repeating: 0, count: needed)
    let written = accessor(&buffer, needed)
    guard written > 0 else { return "" }
    let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}
