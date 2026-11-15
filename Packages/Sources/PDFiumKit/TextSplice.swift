import CPDFium
import Foundation
import PDFSyntax

/// Lossless text replacement: rewrites only the showing operator of one text
/// object inside the page's content stream and appends the result as an
/// incremental update. Every other byte of the file is left exactly as it was.
///
/// PDFium is used for what it is good at — parsing, glyph positions, metrics and
/// verification — never for serializing the page. When anything about the page
/// falls outside what the splicer models, it returns nil and the caller uses the
/// regenerating engine instead.
extension PDFiumDocument {

    public struct SpliceOutcome: Sendable {
        public let data: Data
        /// False when no available font can encode every new character; the
        /// file was not changed.
        public let coverageSatisfied: Bool
        /// Whether a new (subset) font was written into the file for this edit.
        public let usedEmbedding: Bool
        /// Fonts available on the page afterwards (new or reused), for the caller's registry.
        public var fonts: [EmbeddedFontRecord] = []
    }

    /// Replaces the text of the text object at `objectIndex` on `pageIndex`.
    /// `originalData` must be the bytes this document was opened from.
    ///
    /// `embedding` is a font package (built for `newText`) to use when the
    /// original font can't draw the text — or always, when `preferEmbedding` is
    /// set (the user picked a family). It is written into the file as a new
    /// Type0 font resource and the operator is wrapped in `Tf … Tf`.
    public func splicingTextObject(originalData: Data, pageIndex: Int, objectIndex: Int,
                                   newText: String, alignment: TextAlignmentHint,
                                   embedding: EmbeddedFontPackage? = nil, preferEmbedding: Bool = false,
                                   existingFonts: [EmbeddedFontRecord] = []) throws -> SpliceOutcome? {
        let file = try PDFFile(data: originalData, password: openPassword)
        let pages = try file.pages()
        guard pageIndex < pages.count else { return declineText("no such page") }
        let pdfPage = pages[pageIndex]

        // Concatenate the content streams (PDFium does the same) remembering where
        // each one lands so an edit can be written back to its own stream.
        let streams = try file.contentStreams(of: pdfPage)
        guard !streams.isEmpty else { return declineText("the page has no content stream") }
        var bytes: [UInt8] = []
        var spans: [(ref: ObjectRef, range: Range<Int>, data: Data)] = []
        for s in streams {
            if !bytes.isEmpty { bytes.append(0x0A) }
            let start = bytes.count
            bytes.append(contentsOf: s.data)
            spans.append((s.ref, start..<bytes.count, s.data))
        }

        // Model the page the way PDFium does and prove it by comparing object kinds.
        let operations = ContentTokenizer.operations(in: bytes)
        let xobjects = file.resolve(pdfPage.resources["XObject"] ?? .null).dictValue ?? [:]
        let shadings = file.resolve(pdfPage.resources["Shading"] ?? .null).dictValue ?? [:]
        let walker = ContentWalker(operations: operations,
                                   xobjectKind: { file.resolve(xobjects[$0] ?? .null)["Subtype"]?.nameValue },
                                   hasShading: { shadings[$0] != nil })
        guard walker.problems.isEmpty else { return declineText("content stream uses operators the splicer doesn't model: \(walker.problems.prefix(2).joined(separator: ", "))") }

        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(walker.objects, page: page) else { return declineText("the page model doesn't agree with PDFium's object list") }
        guard objectIndex >= 0, objectIndex < walker.objects.count, let showing = walker.objects[objectIndex].text,
              let target = FPDFPage_GetObject(page, Int32(objectIndex)), let font = FPDFTextObj_GetFont(target) else {
            return declineText("object \(objectIndex) isn't a text object with a font")
        }
        let op = operations[walker.objects[objectIndex].operationIndex]
        guard ["Tj", "TJ", "'", "\""].contains(op.name), showing.renderMode < 4, // no clipping modes
              abs(showing.matrix.b) < 1e-6, abs(showing.matrix.c) < 1e-6,          // no rotation/skew
              showing.matrix.xScale > 0, showing.fontSize > 0,
              let span = spans.first(where: { $0.range.contains(op.range.lowerBound) && $0.range.contains(op.range.upperBound - 1) })
        else { return declineText("the text is rotated, skewed, clipped, or its operator straddles two streams") }

        // How many bytes make one character code in this font.
        let fonts = file.resolve(pdfPage.resources["Font"] ?? .null).dictValue ?? [:]
        guard let codeWidth = codeWidth(fontDict: file.resolve(fonts[showing.fontResource] ?? .null), file: file) else { return declineText("the font's encoding isn't one the splicer can write (\(showing.fontResource))") }

        // Learn code ↔ unicode from every showing of this font on the page.
        let encoding = learnEncoding(page: page, font: font, objects: walker.objects, operations: operations, codeWidth: codeWidth)
        guard !encoding.isEmpty else { return declineText("couldn't learn the font's code-to-character mapping from the page") }
        var newCodes: [UInt8] = []
        var useEmbedding = preferEmbedding && embedding != nil
        if !useEmbedding {
            if let codes = encoding.codes(for: newText) {
                newCodes = codes
            } else {
                useEmbedding = embedding != nil
                newCodes = []
            }
        }
        var embeddedAdvance: Double? = nil
        if useEmbedding, let embedding {
            // Glyph ids for the text from the package's own unicode map.
            var gidFor: [UInt32: UInt16] = [:]
            for (gid, scalars) in embedding.unicode { for u in scalars where gidFor[u] == nil { gidFor[u] = gid } }
            var gids: [UInt16] = []
            for scalar in newText.unicodeScalars {
                guard let gid = gidFor[scalar.value] else { return SpliceOutcome(data: originalData, coverageSatisfied: false, usedEmbedding: false) }
                gids.append(gid)
            }
            newCodes = EmbeddedFontPackage.codes(for: gids)
            let glyphAdvance = gids.reduce(0.0) { $0 + Double(embedding.widths[$1] ?? 1000) / 1000 * showing.fontSize }
            embeddedAdvance = (glyphAdvance + Double(gids.count) * showing.charSpacing) * showing.horizontalScale
        } else if newCodes.isEmpty, !newText.isEmpty {
            return SpliceOutcome(data: originalData, coverageSatisfied: false, usedEmbedding: false)
        }

        // Advances (text space, before Tm): the old one from the glyphs as they
        // sit on the page (so kerning in the original is honoured), the new one
        // from a scratch layout; Tc/Tw are added analytically.
        guard let oldAdvance = actualAdvance(of: target, page: page, showing: showing, codeWidth: codeWidth),
              let newAdvance = embeddedAdvance ?? measureAdvance(newText, font: font, page: page, showing: showing, codeWidth: codeWidth)
        else { return declineText("couldn't measure the old or new text's advance") }

        // Shift for centre/right alignment (text-space units before Tm).
        let shift: Double = switch alignment {
        case .left: 0
        case .center: (oldAdvance - newAdvance) / 2
        case .right: oldAdvance - newAdvance
        }
        let unit = showing.fontSize * showing.horizontalScale // one TJ unit = -1/1000 of this
        func tj(_ translation: Double) -> String { Serializer.formatReal(-translation * 1000 / unit) }

        var update = try IncrementalUpdate(file: file)
        var replacement = ""
        var restoreFont = ""
        var fontRecords: [EmbeddedFontRecord] = []
        if useEmbedding, let embedding {
            // Reuse a font this editor already wrote if its subset has every glyph;
            // otherwise a new font resource. Switch to it for this operator only.
            let needed = Set(embedding.widths.keys)
            let resourceName: String
            if let existing = existingFonts.first(where: { $0.postScriptName == embedding.postScriptName && needed.isSubset(of: $0.glyphs) && fonts[$0.resourceName] != nil }) {
                resourceName = existing.resourceName
                fontRecords.append(existing)
            } else {
                let fontRef = PDFFontWriter.addFont(embedding, to: &update, tag: PDFFontWriter.subsetTag(for: embedding.program))
                guard let name = addFontResource(fontRef, page: pdfPage, file: file, update: &update) else { return declineText("couldn't add a font resource to the page") }
                resourceName = name
                fontRecords.append(EmbeddedFontRecord(postScriptName: embedding.postScriptName, resourceName: name, glyphs: needed))
            }
            replacement += "/\(resourceName) \(Serializer.formatReal(showing.fontSize)) Tf "
            restoreFont = " /\(showing.fontResource) \(Serializer.formatReal(showing.fontSize)) Tf"
        }
        if op.name == "\"", op.operands.count >= 2 {
            replacement += "\(Serializer.formatReal(op.operands[0].doubleValue ?? 0)) Tw \(Serializer.formatReal(op.operands[1].doubleValue ?? 0)) Tc "
        }
        if op.name == "'" || op.name == "\"" { replacement += "T* " }
        replacement += "["
        if abs(shift) > 1e-6 { replacement += tj(shift) + " " }
        replacement += "<" + newCodes.map { String(format: "%02X", $0) }.joined() + ">"
        if showing.continuesIntoNext {
            // The next showing starts where the old string ended: compensate.
            let remaining = oldAdvance - shift - newAdvance
            if abs(remaining) > 1e-6 { replacement += " " + tj(remaining) }
        }
        replacement += "] TJ" + restoreFont

        // Splice into the owning stream and append an incremental update.
        let local = (op.range.lowerBound - span.range.lowerBound)..<(op.range.upperBound - span.range.lowerBound)
        var streamBytes = [UInt8](span.data)
        streamBytes.replaceSubrange(local, with: Array(replacement.utf8))
        let original = try file.fetch(span.ref)
        var dict = original.dictValue ?? [:]
        dict["Filter"] = .name("FlateDecode")
        dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
        update.replace(span.ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(streamBytes))))
        let updated = update.data()

        // Verify with a fresh parse: the edited object reads as the new text and
        // no other glyph on the page moved or changed.
        #if DEBUG
        Self.lastRefusedAttempt = updated
        #endif
        guard try verify(updated: updated, pageIndex: pageIndex, objectIndex: objectIndex, newText: newText,
                         originalPage: page) else { return nil }
        return SpliceOutcome(data: updated, coverageSatisfied: true, usedEmbedding: useEmbedding, fonts: fontRecords)
    }

    /// Declines with a reason a person reading the log can act on. The verify
    /// step records its own, more specific reasons.
    private func declineText(_ reason: String) -> SpliceOutcome? {
        Self.lastSpliceDecline = reason
        return nil
    }

    // MARK: - Pieces

    /// Registers `fontRef` under an unused name in the page's /Resources /Font
    /// dictionary, writing the page (or its resources object) into the update.
    func addFontResource(_ fontRef: ObjectRef, page: PDFFile.Page, file: PDFFile, update: inout IncrementalUpdate) -> String? {
        var resources = page.resources
        var fonts = file.resolve(resources["Font"] ?? .null).dictValue ?? [:]
        var n = 1
        while fonts["PDFEdF\(n)"] != nil { n += 1 }
        let name = "PDFEdF\(n)"
        fonts[name] = .reference(fontRef)
        resources["Font"] = .dictionary(fonts)
        if case .reference(let resRef)? = page.dict["Resources"], case .dictionary = file.resolve(.reference(resRef)) {
            update.replace(resRef, with: .dictionary(resources))
        } else {
            var pageDict = page.dict
            pageDict["Resources"] = .dictionary(resources) // direct or inherited: now page-level
            update.replace(page.ref, with: .dictionary(pageDict))
        }
        return name
    }

    func objectsMatchPDFium(_ objects: [PaintedObject], page: FPDF_PAGE) -> Bool {
        let count = Int(FPDFPage_CountObjects(page))
        guard count == objects.count else { return false }
        for (i, object) in objects.enumerated() {
            guard let obj = FPDFPage_GetObject(page, Int32(i)) else { return false }
            let type = FPDFPageObj_GetType(obj)
            let expected: Int32 = switch object.kind {
            case .text: FPDF_PAGEOBJ_TEXT
            case .path: FPDF_PAGEOBJ_PATH
            case .image: FPDF_PAGEOBJ_IMAGE
            case .shading: FPDF_PAGEOBJ_SHADING
            case .form: FPDF_PAGEOBJ_FORM
            }
            if type != expected { return false }
        }
        return true
    }

    /// 1 for simple fonts, 2 for Identity-encoded composite fonts; nil when the
    /// encoding isn't one we can write.
    func codeWidth(fontDict: PDFObject, file: PDFFile) -> Int? {
        guard let dict = fontDict.dictValue else { return nil }
        switch dict["Subtype"]?.nameValue {
        case "Type1", "TrueType", "MMType1":
            return 1
        case "Type0":
            let enc = file.resolve(dict["Encoding"] ?? .null).nameValue
            return enc == "Identity-H" ? 2 : nil
        default:
            return nil // Type3 and exotic CMaps: leave to the regenerating engine
        }
    }

    /// Code bytes for each unicode scalar this font draws on the page, aligned
    /// from the operators' string bytes and PDFium's per-character unicode.
    /// What the page taught us about writing with one of its fonts: a code for
    /// each character seen, and a code for each ligature seen — a subset font
    /// made by a typesetter often has an "fi" glyph and no "f" of its own.
    struct LearnedEncoding {
        var byScalar: [UInt32: [UInt8]] = [:]
        var bySequence: [[UInt32]: [UInt8]] = [:]
        var isEmpty: Bool { byScalar.isEmpty && bySequence.isEmpty }

        /// Codes for `text`, taking a ligature where the font has one and the
        /// characters allow it, or nil if some character can't be written.
        func codes(for text: String) -> [UInt8]? {
            let scalars = text.unicodeScalars.map(\.value)
            var out: [UInt8] = []
            var i = 0
            while i < scalars.count {
                var took = false
                for length in [3, 2] where i + length <= scalars.count {
                    if let code = bySequence[Array(scalars[i..<i + length])] { out += code; i += length; took = true; break }
                }
                if took { continue }
                guard let code = byScalar[scalars[i]] else { return nil }
                out += code; i += 1
            }
            return out
        }

        func covers(_ text: String) -> Bool { codes(for: text) != nil }
    }

    /// Character sequences a font is likely to draw as one glyph. When a
    /// showing has more characters than codes, these are the only ways the
    /// difference is allowed to be made up.
    private static let ligatureSequences: [[UInt32]] = ["ffi", "ffl", "ff", "fi", "fl", "ft", "st", "Th"]
        .map { $0.unicodeScalars.map(\.value) }

    func learnEncoding(page: FPDF_PAGE, font: FPDF_FONT, objects: [PaintedObject],
                               operations: [ContentOperation], codeWidth: Int) -> LearnedEncoding {
        guard let textPage = FPDFText_LoadPage(page) else { return LearnedEncoding() }
        defer { FPDFText_ClosePage(textPage) }
        // unicode per object pointer, in order
        var unicodeByObject: [Int: [UInt32]] = [:]
        let count = Int(FPDFText_CountChars(textPage))
        for i in 0..<count {
            let i32 = Int32(i)
            guard FPDFText_IsGenerated(textPage, i32) == 0, let obj = FPDFText_GetTextObject(textPage, i32) else { continue }
            unicodeByObject[ptrID(obj), default: []].append(FPDFText_GetUnicode(textPage, i32))
        }
        var result = LearnedEncoding()
        // A non-embedded simple font (the standard 14, or a system font the viewer
        // supplies) has every ASCII glyph, and Standard/WinAnsi/MacRoman all agree
        // on 0x20–0x7E except the two quote marks — so those codes are known
        // without having been drawn.
        if codeWidth == 1, FPDFFont_GetIsEmbedded(font) == 0 {
            for code in UInt32(0x20)...UInt32(0x7E) where code != 0x27 && code != 0x60 { result.byScalar[code] = [UInt8(code)] }
        }
        for (index, object) in objects.enumerated() where object.kind == .text {
            guard let obj = FPDFPage_GetObject(page, Int32(index)), FPDFTextObj_GetFont(obj) == font else { continue }
            let op = operations[object.operationIndex]
            var stringBytes: [UInt8] = []
            if op.name == "TJ" {
                for element in op.operands.last?.arrayValue ?? [] { if let s = element.stringValue { stringBytes += s } }
            } else if let s = op.operands.last?.stringValue {
                stringBytes += s
            }
            guard stringBytes.count % codeWidth == 0 else { continue }
            let codes = stride(from: 0, to: stringBytes.count, by: codeWidth).map { Array(stringBytes[$0..<$0 + codeWidth]) }
            let unicode = unicodeByObject[ptrID(obj)] ?? []
            // Line the codes up with the characters. More characters than codes
            // means ligatures: one code drew "fi". Each surplus character must be
            // explained by a known ligature at that spot, or the showing is not
            // learned from at all — a dropped glyph would teach the wrong thing.
            var pairs: [(scalars: [UInt32], code: [UInt8])] = []
            var surplus = unicode.count - codes.count
            guard surplus >= 0 else { continue }
            var j = 0
            var aligned = true
            for code in codes {
                guard j < unicode.count else { aligned = false; break }
                var length = 1
                if surplus > 0 {
                    for sequence in Self.ligatureSequences where sequence.count - 1 <= surplus && j + sequence.count <= unicode.count {
                        if Array(unicode[j..<j + sequence.count]) == sequence { length = sequence.count; break }
                    }
                }
                pairs.append((Array(unicode[j..<j + length]), code))
                surplus -= length - 1
                j += length
            }
            guard aligned, j == unicode.count, surplus == 0 else { continue }
            for (scalars, code) in pairs {
                if scalars.count == 1 {
                    let u = scalars[0]
                    if result.byScalar[u] == nil || (u >= 0x20 && u <= 0x7E && result.byScalar[u] == [UInt8(u)]) { result.byScalar[u] = code }
                } else if result.bySequence[scalars] == nil {
                    result.bySequence[scalars] = code
                }
            }
        }
        return result
    }

    /// Advance of `text` in text-space units (before Tm) when shown with this
    /// state: glyph widths from a scratch object PDFium lays out, plus the
    /// character and word spacing the stream applies.
    func measureAdvance(_ text: String, font: FPDF_FONT, page: FPDF_PAGE, showing: TextShowing, codeWidth: Int) -> Double? {
        guard !text.isEmpty else { return 0 }
        // A sentinel glyph after the text gives the last character's advance.
        let sentinel = text.first(where: { !$0.isWhitespace }) ?? text.first!
        // Measure at a comfortable size and scale back. Many producers set the
        // font at 1pt and carry the real size in the text matrix; at 1pt the
        // text page can't tell two glyphs apart and the count check below
        // fails, which refused every edit in those files. Advances are linear
        // in size, so the result is the same as measuring at the real size.
        let measureSize: Double = 100
        guard let obj = FPDFPageObj_CreateTextObj(rawHandle, font, Float(measureSize)) else { return nil }
        setObjectText(obj, text + String(sentinel))
        var m = FS_MATRIX(a: 1, b: 0, c: 0, d: 1, e: 0, f: 0)
        FPDFPageObj_SetMatrix(obj, &m)
        FPDFPage_InsertObject(page, obj)
        defer {
            FPDFPage_RemoveObject(page, obj)
            FPDFPageObj_Destroy(obj)
        }
        guard let textPage = FPDFText_LoadPage(page) else { return nil }
        defer { FPDFText_ClosePage(textPage) }
        var xs: [Double] = []
        let count = Int(FPDFText_CountChars(textPage))
        for i in 0..<count {
            let i32 = Int32(i)
            guard FPDFText_IsGenerated(textPage, i32) == 0, FPDFText_GetTextObject(textPage, i32) == obj else { continue }
            var x: Double = 0, y: Double = 0
            FPDFText_GetCharOrigin(textPage, i32, &x, &y)
            xs.append(x)
        }
        let glyphCount = text.unicodeScalars.count
        guard xs.count == glyphCount + 1 else { return nil }
        let glyphAdvance = (xs.last! - xs.first!) * showing.fontSize / measureSize
        let spaces = codeWidth == 1 ? text.unicodeScalars.filter { $0 == " " }.count : 0
        return (glyphAdvance + Double(glyphCount) * showing.charSpacing + Double(spaces) * showing.wordSpacing)
            * showing.horizontalScale
    }

    /// The object's advance as drawn: first to last glyph origin, plus the last
    /// glyph's own advance.
    func actualAdvance(of object: FPDF_PAGEOBJECT, page: FPDF_PAGE, showing: TextShowing, codeWidth: Int) -> Double? {
        guard let font = FPDFTextObj_GetFont(object), let textPage = FPDFText_LoadPage(page) else { return nil }
        // Characters come out in reading order, which for a right-to-left script
        // runs the opposite way to the page. Measure the extent instead: from
        // the leftmost origin to the rightmost, plus that glyph's own advance.
        var glyphs: [(x: Double, unicode: UInt32, index: Int32)] = []
        for i in 0..<Int(FPDFText_CountChars(textPage)) {
            let i32 = Int32(i)
            guard FPDFText_IsGenerated(textPage, i32) == 0, FPDFText_GetTextObject(textPage, i32) == object else { continue }
            var x: Double = 0, y: Double = 0
            FPDFText_GetCharOrigin(textPage, i32, &x, &y)
            glyphs.append((x, FPDFText_GetUnicode(textPage, i32), i32))
        }
        FPDFText_ClosePage(textPage)
        guard let leftmost = glyphs.min(by: { $0.x < $1.x }), let rightmost = glyphs.max(by: { $0.x < $1.x }),
              let scalar = UnicodeScalar(rightmost.unicode) else { return nil }
        // The last glyph's own advance: measured in a scratch object when that
        // works, and from the text page's advance box when it doesn't — which
        // is whenever the line ends in a space, since the text page drops a
        // whitespace-only scratch run and the measurement comes back empty.
        // That single case refused every edit in a whole family of files.
        let lastAdvance: Double
        if let measured = measureAdvance(String(Character(scalar)), font: font, page: page, showing: showing, codeWidth: codeWidth) {
            lastAdvance = measured
        } else if let loose = looseAdvance(of: rightmost.index, page: page), showing.matrix.xScale > 0 {
            let spacing = showing.charSpacing + (codeWidth == 1 && scalar == " " ? showing.wordSpacing : 0)
            lastAdvance = loose / showing.matrix.xScale + spacing * showing.horizontalScale
        } else {
            return nil
        }
        return (rightmost.x - leftmost.x) / showing.matrix.xScale + lastAdvance
    }

    /// The page-space width of a character's advance box — origin to the next
    /// glyph's origin, which is defined for a space as much as for a letter.
    private func looseAdvance(of index: Int32, page: FPDF_PAGE) -> Double? {
        guard let textPage = FPDFText_LoadPage(page) else { return nil }
        defer { FPDFText_ClosePage(textPage) }
        var rect = FS_RECTF()
        guard FPDFText_GetLooseCharBox(textPage, index, &rect) != 0 else { return nil }
        let width = Double(rect.right - rect.left)
        return width > 0 ? width : nil
    }

    /// Opens the updated bytes and checks the result object by object.
    private func verify(updated: Data, pageIndex: Int, objectIndex: Int, newText: String, originalPage: FPDF_PAGE) throws -> Bool {
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let page = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return false }
        defer { FPDF_ClosePage(page) }
        guard FPDFPage_CountObjects(page) == FPDFPage_CountObjects(originalPage),
              let edited = FPDFPage_GetObject(page, Int32(objectIndex)) else {
            Self.lastSpliceDecline = "verify: the page no longer has the same objects"
            return false
        }
        let extracted = reloaded.roundTripText(page: page, object: edited)
        guard Self.textMatches(extracted: extracted, expected: newText) else {
            Self.lastSpliceDecline = "verify: reads back as “\(extracted)”, not “\(newText)”"
            return false
        }

        func glyphs(_ p: FPDF_PAGE, skipping index: Int) -> [(UInt32, Double, Double)] {
            guard let skip = FPDFPage_GetObject(p, Int32(index)), let textPage = FPDFText_LoadPage(p) else { return [] }
            defer { FPDFText_ClosePage(textPage) }
            var out: [(UInt32, Double, Double)] = []
            for i in 0..<Int(FPDFText_CountChars(textPage)) {
                let i32 = Int32(i)
                guard FPDFText_IsGenerated(textPage, i32) == 0, let obj = FPDFText_GetTextObject(textPage, i32), obj != skip else { continue }
                var x: Double = 0, y: Double = 0
                FPDFText_GetCharOrigin(textPage, i32, &x, &y)
                out.append((FPDFText_GetUnicode(textPage, i32), x, y))
            }
            return out
        }
        let before = glyphs(originalPage, skipping: objectIndex)
        let after = glyphs(page, skipping: objectIndex)
        guard before.count == after.count else {
            Self.lastSpliceDecline = "verify: \(before.count) glyphs elsewhere on the page became \(after.count)"
            return false
        }
        for (b, a) in zip(before, after) where b.0 != a.0 || abs(b.1 - a.1) > 0.02 || abs(b.2 - a.2) > 0.02 {
            Self.lastSpliceDecline = "verify: glyph U+\(String(b.0, radix: 16)) at \(b.1),\(b.2) → U+\(String(a.0, radix: 16)) at \(a.1),\(a.2)"
            return false
        }
        return true
    }
}
