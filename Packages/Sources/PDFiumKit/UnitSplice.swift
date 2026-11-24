import CPDFium
import Foundation
import PDFSyntax

/// Lossless edit of a multi-object unit (paragraph, mixed-style line): the
/// unit's showing operators are neutralised in place (keeping their advance so
/// anything that follows on the same line stays put) and the new text is drawn
/// by a self-contained `q BT … ET Q` block inserted right after the text block
/// that held the first of them. Everything else in the file is untouched.
extension PDFiumDocument {

    public struct UnitSpliceOutcome: Sendable {
        public let data: Data
        public let coverageSatisfied: Bool
        public let uncoveredFontNames: [String]
        public let lineDelta: Int
        public let writtenBounds: PageRect?
        public let isNoOp: Bool
        /// Fonts available on the page afterwards (new or reused), for the caller's registry.
        public var fonts: [EmbeddedFontRecord] = []
    }

    private enum FontChoice {
        case original(encoding: LearnedEncoding, resource: String)
        case package(EmbeddedFontPackage, gidFor: [UInt32: UInt16])
    }

    /// `embeddings` are font packages keyed by the original font's base name,
    /// built for `newText`; used where the original font can't draw the text, or
    /// always when `preferEmbedding` (user picked a family). `sizeScale`, `color`
    /// and `rewriteAll` (alignment changed) restyle the whole unit.
    public func splicingUnit(originalData: Data, pageIndex: Int, objectIndices: [Int], unitBounds: PageRect,
                             newText: String, alignment: UnitAlignment, wrapsLines: Bool,
                             embeddings: [String: EmbeddedFontPackage] = [:], preferEmbedding: Bool = false,
                             sizeScale: Double = 1, color: RawColor? = nil, rewriteAll: Bool = false,
                             transform: Matrix? = nil, existingFonts: [EmbeddedFontRecord] = [],
                             duplicate: Bool = false,
                             shaping: [ShapedRun] = []) throws -> UnitSpliceOutcome? {
        // A page-space transform (move/resize of the whole unit) rewrites every
        // line; only uniform, unrotated scaling is drawn here.
        if let t = transform, abs(t.b) > 1e-9 || abs(t.c) > 1e-9 || abs(t.a - t.d) > 1e-6 || t.a <= 0 { return nil }
        let restyling = preferEmbedding || rewriteAll || abs(sizeScale - 1) > 0.001 || color != nil || transform != nil
        let file = try PDFFile(data: originalData, password: openPassword)
        let pages = try file.pages()
        guard pageIndex < pages.count else { return decline() }
        let pdfPage = pages[pageIndex]
        let streams = try file.contentStreams(of: pdfPage)
        guard !streams.isEmpty else { return decline() }
        var bytes: [UInt8] = []
        var spans: [(ref: ObjectRef, range: Range<Int>, data: Data)] = []
        for s in streams {
            if !bytes.isEmpty { bytes.append(0x0A) }
            let start = bytes.count
            bytes.append(contentsOf: s.data)
            spans.append((s.ref, start..<bytes.count, s.data))
        }
        let operations = ContentTokenizer.operations(in: bytes)
        let xobjects = file.resolve(pdfPage.resources["XObject"] ?? .null).dictValue ?? [:]
        let shadings = file.resolve(pdfPage.resources["Shading"] ?? .null).dictValue ?? [:]
        let walker = ContentWalker(operations: operations,
                                   xobjectKind: { file.resolve(xobjects[$0] ?? .null)["Subtype"]?.nameValue },
                                   hasShading: { shadings[$0] != nil })
        guard walker.problems.isEmpty else { return decline() }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(walker.objects, page: page) else { return decline() }

        // The unit's objects, each a plain showing operator we can rewrite.
        let fonts = file.resolve(pdfPage.resources["Font"] ?? .null).dictValue ?? [:]
        var targetByID: [Int: (index: Int, object: FPDF_PAGEOBJECT, showing: TextShowing, codeWidth: Int)] = [:]
        var resourceByFontID: [Int: String] = [:]
        for index in Set(objectIndices) where index >= 0 && index < walker.objects.count {
            guard let showing = walker.objects[index].text, let obj = FPDFPage_GetObject(page, Int32(index)),
                  let font = FPDFTextObj_GetFont(obj) else { return decline() }
            let op = operations[walker.objects[index].operationIndex]
            // The text matrix matters as much as the CTM: a run turned by its
            // own Tm would otherwise be rewritten flat along the page's x axis.
            guard ["Tj", "TJ", "'", "\""].contains(op.name), showing.renderMode < 4,
                  abs(showing.ctm.b) < 1e-9, abs(showing.ctm.c) < 1e-9, abs(showing.ctm.a - showing.ctm.d) < 1e-9, showing.ctm.a > 0,
                  abs(showing.matrix.b) < 1e-6, abs(showing.matrix.c) < 1e-6,
                  showing.endTextIndex > walker.objects[index].operationIndex, operations[showing.endTextIndex].name == "ET",
                  let codeWidth = codeWidth(fontDict: file.resolve(fonts[showing.fontResource] ?? .null), file: file)
            else { return decline() }
            targetByID[ptrID(obj)] = (index, obj, showing, codeWidth)
            resourceByFontID[ptrID(font)] = showing.fontResource
        }
        guard !targetByID.isEmpty else { return decline() }

        // A shaped script — Arabic, Hebrew, Devanagari, Thai — can't be laid out
        // character by character the way the planner does it, because letters
        // join, change form and move about. The whole unit is replaced by one
        // run of positioned glyphs instead, drawn in its own text block so
        // nothing depends on where the old pen ended up.
        if !shaping.isEmpty {
            return try spliceShapedUnit(shaping, pageIndex: pageIndex, newText: newText, unitBounds: unitBounds,
                                        alignment: alignment, file: file, pdfPage: pdfPage, page: page, bytes: bytes,
                                        operations: operations, walker: walker, spans: spans, fonts: fonts,
                                        targetByID: targetByID, existingFonts: existingFonts)
        }

        // Font choice per style, decided during planning.
        var encodings: [Int: LearnedEncoding] = [:]
        var choices: [Int: FontChoice] = [:]
        func encoding(for style: EditStyle) -> LearnedEncoding {
            let id = ptrID(style.font)
            if let e = encodings[id] { return e }
            let width = targetByID.values.first { FPDFTextObj_GetFont($0.object) == style.font }?.codeWidth ?? 1
            let e = learnEncoding(page: page, font: style.font, objects: walker.objects, operations: operations, codeWidth: width)
            encodings[id] = e
            return e
        }
        func packageChoice(_ pkg: EmbeddedFontPackage, covers sample: String) -> FontChoice? {
            var gidFor: [UInt32: UInt16] = [:]
            for (gid, scalars) in pkg.unicode { for u in scalars where gidFor[u] == nil { gidFor[u] = gid } }
            guard sample.unicodeScalars.allSatisfy({ Self.packageGlyphs(for: $0.value, gidFor: gidFor) != nil }) else { return nil }
            return .package(pkg, gidFor: gidFor)
        }
        let fontCovers: (Int, EditStyle, String) -> Bool = { styleIndex, style, sample in
            let pkg = embeddings[style.baseName]
            if preferEmbedding, let pkg {
                guard let c = packageChoice(pkg, covers: sample) else { return false }
                choices[styleIndex] = c
                return true
            }
            let enc = encoding(for: style)
            if enc.covers(sample), let resource = resourceByFontID[ptrID(style.font)] {
                choices[styleIndex] = .original(encoding: enc, resource: resource)
                return true
            }
            if let pkg, let c = packageChoice(pkg, covers: sample) {
                choices[styleIndex] = c
                return true
            }
            return false
        }
        let doc = rawHandle
        var stylesSnapshot: [EditStyle] = []
        let measure: (String, Int, Float) -> (advance: Double, inkRight: Double) = { text, styleIndex, size in
            if case .package(let pkg, let gidFor)? = choices[styleIndex] {
                let gids = text.unicodeScalars.flatMap { Self.packageGlyphs(for: $0.value, gidFor: gidFor) ?? [] }
                let adv = gids.reduce(0.0) { $0 + Double(pkg.widths[$1] ?? 1000) / 1000 * Double(size) }
                return (adv, adv)
            }
            guard styleIndex < stylesSnapshot.count else { return (0, 0) }
            let font = stylesSnapshot[styleIndex].font
            let inkRight = self.boundsRight(text, font: font, size: size, doc: doc)
            guard let last = text.last else { return (0, 0) }
            let advance = self.boundsRight(text + String(last), font: font, size: size, doc: doc) - self.boundsRight(String(last), font: font, size: size, doc: doc)
            return (advance, inkRight)
        }

        let plan: UnitPlan
        do {
            // The planner asks about coverage before it measures, so `measure`
            // can rely on the style table captured here.
            plan = try planUnit(page: page, objectIndices: objectIndices, unitBounds: unitBounds, newText: newText,
                                alignment: alignment, wrapsLines: wrapsLines, sizeScale: sizeScale, restyling: restyling,
                                fontCovers: { s, st, sample in stylesSnapshot = probeStyles(st, into: stylesSnapshot, index: s); return fontCovers(s, st, sample) },
                                measure: measure)
        } catch UnitPlanFailure.uncovered(let names) {
            return UnitSpliceOutcome(data: originalData, coverageSatisfied: false, uncoveredFontNames: names, lineDelta: 0, writtenBounds: nil, isNoOp: false)
        } catch {
            return decline()
        }
        if plan.isNoOp {
            return UnitSpliceOutcome(data: originalData, coverageSatisfied: true, uncoveredFontNames: [], lineDelta: 0, writtenBounds: nil, isNoOp: true)
        }
        guard plan.preserved.isEmpty else { return decline() } // an object only partly in the unit: regenerate instead
        let removed = plan.removedObjectIDs.compactMap { targetByID[$0] }
        guard removed.count == plan.removedObjectIDs.count, let first = removed.min(by: { $0.index < $1.index }) else { return decline() }

        // 1. Neutralise the removed objects' operators, keeping their advance
        //    (a duplicate leaves the originals in place).
        var edits: [(range: Range<Int>, text: String)] = []
        for t in removed where !duplicate {
            let op = operations[walker.objects[t.index].operationIndex]
            var text = ""
            if op.name == "\"", op.operands.count >= 2 {
                text += "\(Serializer.formatReal(op.operands[0].doubleValue ?? 0)) Tw \(Serializer.formatReal(op.operands[1].doubleValue ?? 0)) Tc "
            }
            if op.name == "'" || op.name == "\"" { text += "T* " }
            if t.showing.continuesIntoNext {
                guard let advance = actualAdvance(of: t.object, page: page, showing: t.showing, codeWidth: t.codeWidth) else { return decline() }
                let unit = t.showing.fontSize * t.showing.horizontalScale
                text += "[\(Serializer.formatReal(-advance * 1000 / unit))] TJ"
            }
            edits.append((op.range, text))
        }

        // 2. Fonts: new resources for packages, the page's own names otherwise.
        var update = try IncrementalUpdate(file: file)
        var packageRefs: [String: ObjectRef] = [:]
        var reusedNames: [String: String] = [:]   // postScriptName → existing resource
        var fontRecords: [EmbeddedFontRecord] = []
        for (styleIndex, choice) in choices where plan.pieces.contains(where: { $0.style == styleIndex }) {
            if case .package(let pkg, _) = choice, packageRefs[pkg.postScriptName] == nil, reusedNames[pkg.postScriptName] == nil {
                let needed = Set(pkg.widths.keys)
                if let existing = existingFonts.first(where: { $0.postScriptName == pkg.postScriptName && needed.isSubset(of: $0.glyphs) && fonts[$0.resourceName] != nil }) {
                    reusedNames[pkg.postScriptName] = existing.resourceName
                    fontRecords.append(existing)
                } else {
                    packageRefs[pkg.postScriptName] = PDFFontWriter.addFont(pkg, to: &update, tag: PDFFontWriter.subsetTag(for: pkg.program))
                }
            }
        }
        // Translucent override colour: an ExtGState carries the alpha.
        var alphaRefs: [ObjectRef] = []
        if let color, color.a < 0.999 { alphaRefs.append(update.add(Self.alphaState(color.a))) }
        let sortedPackages = Array(packageRefs.keys).sorted()
        let names = addResources(fonts: sortedPackages.map { packageRefs[$0]! }, xobjects: [], extGStates: alphaRefs, page: pdfPage, file: file, update: &update)
        var resourceForPackage = Dictionary(uniqueKeysWithValues: zip(sortedPackages, names.fonts))
        for (ps, name) in reusedNames { resourceForPackage[ps] = name }
        for ps in sortedPackages {
            if let name = resourceForPackage[ps], case .package(let pkg, _)? = choices.values.first(where: { if case .package(let p, _) = $0 { return p.postScriptName == ps } else { return false } }) {
                fontRecords.append(EmbeddedFontRecord(postScriptName: ps, resourceName: name, glyphs: Set(pkg.widths.keys)))
            }
        }
        let alphaName = names.extGStates.first

        // 3. The new text block, after the first removed object's ET.
        let representative: [Int: TextShowing] = {
            var map: [Int: TextShowing] = [:]
            for t in removed {
                if let s = styleIndex(of: t.object, in: plan.styles), map[s] == nil { map[s] = t.showing }
            }
            return map
        }()
        var block = "\nq "
        if !first.showing.ctm.isIdentity {
            guard let inv = first.showing.ctm.inverted else { return decline() }
            block += "\(inv.pdfOperands) cm "
        }
        if let alphaName { block += "/\(alphaName) gs " }
        block += "BT 0 Tc 0 Tw 100 Tz 0 Ts "
        var currentStyle = -1
        let placed: [PlacedPiece] = plan.pieces.map { piece in
            guard let t = transform else { return piece }
            var p = piece
            let moved = t.apply(x: piece.x, y: piece.baseline)
            p.x = moved.x; p.baseline = moved.y; p.size = Float(Double(piece.size) * t.a)
            return p
        }
        for piece in placed {
            if piece.style != currentStyle {
                currentStyle = piece.style
                let style = plan.styles[piece.style]
                if let rep = representative[piece.style] {
                    for opIndex in rep.fillColorOperations where color == nil || operations[opIndex].name == "gs" {
                        block += String(decoding: bytes[operations[opIndex].range], as: UTF8.self) + " "
                    }
                }
                if let color {
                    block += "\(Serializer.formatReal(color.r)) \(Serializer.formatReal(color.g)) \(Serializer.formatReal(color.b)) rg "
                }
                let resource: String
                switch choices[piece.style] {
                case .package(let pkg, _)?: resource = resourceForPackage[pkg.postScriptName] ?? ""
                case .original(_, let res)?: resource = res
                default: return decline()
                }
                guard !resource.isEmpty else { return decline() }
                block += "/\(resource) \(Serializer.formatReal(Double(piece.size))) Tf "
                if style.renderMode.rawValue != 0 { block += "\(style.renderMode.rawValue) Tr " }
            }
            let codes: [UInt8]
            switch choices[piece.style] {
            case .original(let enc, _)?:
                guard let c = enc.codes(for: piece.text) else { return decline() }
                codes = c
            case .package(_, let gidFor)?:
                var gids: [UInt16] = []
                for u in piece.text.unicodeScalars { guard let g = Self.packageGlyphs(for: u.value, gidFor: gidFor) else { return decline() }; gids += g }
                codes = EmbeddedFontPackage.codes(for: gids)
            default: return decline()
            }
            block += "1 0 0 1 \(Serializer.formatReal(piece.x)) \(Serializer.formatReal(piece.baseline)) Tm <"
                + codes.map { String(format: "%02X", $0) }.joined() + "> Tj "
        }
        block += "ET Q\n"
        let insertAt = operations[first.showing.endTextIndex].range.upperBound
        edits.append((insertAt..<insertAt, block))

        // 4. Apply edits per owning stream (descending so offsets stay valid).
        var modified: [Int: [UInt8]] = [:]
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            guard let spanIndex = spans.firstIndex(where: { $0.range.lowerBound <= edit.range.lowerBound && edit.range.upperBound <= $0.range.upperBound }) else { return decline() }
            var data = modified[spanIndex] ?? [UInt8](spans[spanIndex].data)
            let lo = edit.range.lowerBound - spans[spanIndex].range.lowerBound
            let hi = edit.range.upperBound - spans[spanIndex].range.lowerBound
            data.replaceSubrange(lo..<hi, with: Array(edit.text.utf8))
            modified[spanIndex] = data
        }
        for (spanIndex, data) in modified {
            var dict = (try file.fetch(spans[spanIndex].ref)).dictValue ?? [:]
            dict["Filter"] = .name("FlateDecode")
            dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
            update.replace(spans[spanIndex].ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(data))))
        }
        let updated = update.data()

        // 5. Verify: untouched glyphs identical; the new glyphs spell the rewritten lines.
        guard try verifyUnit(updated: updated, pageIndex: pageIndex, originalPage: page,
                             removedObjects: duplicate ? [] : Set(removed.map { ptrID($0.object) }),
                             newText: plan.pieces.map(\.text).joined()) else { return nil } // reason set by verifyUnit
        let written = plan.writtenBounds.map { r -> PageRect in
            guard let t = transform else { return r }
            return Self.transformed(r, by: t)
        }
        return UnitSpliceOutcome(data: updated, coverageSatisfied: true, uncoveredFontNames: [],
                                 lineDelta: plan.lineDelta, writtenBounds: written, isNoOp: false, fonts: fontRecords)
    }

    // MARK: - Helpers

    /// Where the last `splicingUnit` call declined (file:line), for logging.
    @PDFiumActor public static var lastSpliceDecline: String?

    #if DEBUG
    /// The bytes a splice produced just before verification refused them. Only
    /// a diagnostic: it is the file the editor would have written, so a refused
    /// edit can be opened and looked at instead of guessed about.
    @PDFiumActor static var lastRefusedAttempt: Data?
    #endif

    private func decline(_ line: Int = #line) -> UnitSpliceOutcome? {
        Self.lastSpliceDecline = "UnitSplice.swift:\(line)"
        return nil
    }

    /// Glyphs for a scalar in a package; ligatures the package lacks are written
    /// as their component letters.
    static func packageGlyphs(for scalar: UInt32, gidFor: [UInt32: UInt16]) -> [UInt16]? {
        if let g = gidFor[scalar] { return [g] }
        let parts: [UInt32]
        switch scalar {
        case 0xFB00: parts = [0x66, 0x66]
        case 0xFB01: parts = [0x66, 0x69]
        case 0xFB02: parts = [0x66, 0x6C]
        case 0xFB03: parts = [0x66, 0x66, 0x69]
        case 0xFB04: parts = [0x66, 0x66, 0x6C]
        default: return nil
        }
        var out: [UInt16] = []
        for p in parts { guard let g = gidFor[p] else { return nil }; out.append(g) }
        return out
    }

    /// Keeps a parallel copy of the planner's style table as it grows.
    private func probeStyles(_ style: EditStyle, into snapshot: [EditStyle], index: Int) -> [EditStyle] {
        var s = snapshot
        while s.count <= index { s.append(style) }
        s[index] = style
        return s
    }

    private func styleIndex(of object: FPDF_PAGEOBJECT, in styles: [EditStyle]) -> Int? {
        guard let font = FPDFTextObj_GetFont(object) else { return nil }
        var nominal: Float = 0
        _ = FPDFTextObj_GetFontSize(object, &nominal)
        var m = FS_MATRIX()
        _ = FPDFPageObj_GetMatrix(object, &m)
        let scale = sqrt(abs(Double(m.a) * Double(m.d) - Double(m.b) * Double(m.c)))
        let size = Float(Double(nominal) * (scale > 0 ? scale : 1))
        var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 255
        _ = FPDFPageObj_GetFillColor(object, &r, &g, &b, &a)
        let mode = FPDFTextObj_GetTextRenderMode(object)
        return styles.firstIndex {
            $0.font == font && abs($0.size - size) < 0.05 && $0.r == r && $0.g == g && $0.b == b && $0.a == a && $0.renderMode == mode
        }
    }

    /// Registers several fonts in the page's /Resources /Font dictionary at once.
    func addFontResources(_ refs: [ObjectRef], page: PDFFile.Page, file: PDFFile, update: inout IncrementalUpdate) -> [String] {
        guard !refs.isEmpty else { return [] }
        var resources = page.resources
        var fontDict = file.resolve(resources["Font"] ?? .null).dictValue ?? [:]
        var names: [String] = []
        var n = 1
        for ref in refs {
            while fontDict["PDFEdF\(n)"] != nil { n += 1 }
            fontDict["PDFEdF\(n)"] = .reference(ref)
            names.append("PDFEdF\(n)")
            n += 1
        }
        resources["Font"] = .dictionary(fontDict)
        if case .reference(let resRef)? = page.dict["Resources"], case .dictionary = file.resolve(.reference(resRef)) {
            update.replace(resRef, with: .dictionary(resources))
        } else {
            var pageDict = page.dict
            pageDict["Resources"] = .dictionary(resources)
            update.replace(page.ref, with: .dictionary(pageDict))
        }
        return names
    }

    private func verifyUnit(updated: Data, pageIndex: Int, originalPage: FPDF_PAGE, removedObjects: Set<Int>, newText: String) throws -> Bool {
        struct G: Hashable { let code: UInt32; let x: Int; let y: Int }
        func glyphs(_ page: FPDF_PAGE, excluding: Set<Int>) -> [(G, Double, Double)] {
            guard let textPage = FPDFText_LoadPage(page) else { return [] }
            defer { FPDFText_ClosePage(textPage) }
            var out: [(G, Double, Double)] = []
            for i in 0..<Int(FPDFText_CountChars(textPage)) {
                let i32 = Int32(i)
                guard FPDFText_IsGenerated(textPage, i32) == 0, let obj = FPDFText_GetTextObject(textPage, i32),
                      !excluding.contains(ptrID(obj)) else { continue }
                var x: Double = 0, y: Double = 0
                FPDFText_GetCharOrigin(textPage, i32, &x, &y)
                out.append((G(code: FPDFText_GetUnicode(textPage, i32), x: Int((x * 50).rounded()), y: Int((y * 50).rounded())), x, y))
            }
            return out
        }
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let page = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return false }
        defer { FPDF_ClosePage(page) }
        let kept = glyphs(originalPage, excluding: removedObjects)
        var after = glyphs(page, excluding: [])
        // Every kept glyph must still be there, in place.
        var remaining = Dictionary(grouping: after.indices, by: { after[$0].0 })
        for (g, x, y) in kept {
            guard var list = remaining[g], let idx = list.popLast() else {
                Self.lastSpliceDecline = "verify: kept glyph U+\(String(g.code, radix: 16)) at \(x),\(y) missing or moved"
                return false
            }
            remaining[g] = list
            after[idx].0 = G(code: 0, x: 0, y: 0) // consumed
        }
        // What's left is the new text; read it in line order.
        let fresh = after.filter { $0.0.code != 0 }
        var lines: [[(G, Double, Double)]] = []
        for g in fresh.sorted(by: { $0.2 > $1.2 }) {
            if let i = lines.firstIndex(where: { abs($0[0].2 - g.2) < 2 }) { lines[i].append(g) } else { lines.append([g]) }
        }
        let read = lines.map { $0.sorted { $0.1 < $1.1 }.map { String(UnicodeScalar($0.0.code).map(Character.init) ?? "?") }.joined() }.joined()
        let normalize = { (s: String) in String(s.unicodeScalars.filter { $0 != " " && $0 != "\n" }).replacingOccurrences(of: "ﬁ", with: "fi").replacingOccurrences(of: "ﬂ", with: "fl") }
        if normalize(read) != normalize(newText) {
            Self.lastSpliceDecline = "verify: read back [\(read.prefix(120))] expected [\(newText.prefix(120))]"
            return false
        }
        return true
    }
}

// MARK: - Shaped scripts

extension PDFiumDocument {

    /// Replaces a whole unit with one shaped run. The unit's showing operators
    /// are neutralised exactly as they are for a Latin edit — each keeps its
    /// advance, so anything sharing its line stays put — and the new glyphs are
    /// drawn by a self-contained text block positioned from the unit's own
    /// bounds. Right-to-left runs are anchored to the right edge, which is where
    /// their reader's eye starts.
    func spliceShapedUnit(_ lines: [ShapedRun], pageIndex: Int, newText: String, unitBounds: PageRect, alignment: UnitAlignment,
                          file: PDFFile, pdfPage: PDFFile.Page, page: FPDF_PAGE, bytes: [UInt8],
                          operations: [ContentOperation], walker: ContentWalker,
                          spans: [(ref: ObjectRef, range: Range<Int>, data: Data)],
                          fonts: [String: PDFObject],
                          targetByID: [Int: (index: Int, object: FPDF_PAGEOBJECT, showing: TextShowing, codeWidth: Int)],
                          existingFonts: [EmbeddedFontRecord]) throws -> UnitSpliceOutcome? {
        let removed = targetByID.values.sorted { $0.index < $1.index }
        guard let first = removed.first, !lines.isEmpty else { return decline() }
        // Every operator being replaced has to sit on one baseline of its own.
        // A producer can put two lines' worth of text in a single showing
        // operator, and removing that would take away a line nobody asked to
        // edit — and then redraw it, overprinted, somewhere else.
        if let textPage = FPDFText_LoadPage(page) {
            defer { FPDFText_ClosePage(textPage) }
            let band = max(1.0, 0.4 * (first.showing.fontSize * first.showing.matrix.xScale))
            var expected: [Int: Double] = [:]
            for t in removed { expected[ptrID(t.object)] = t.showing.matrix.f }
            for i in 0..<Int(FPDFText_CountChars(textPage)) {
                let i32 = Int32(i)
                guard FPDFText_IsGenerated(textPage, i32) == 0, let obj = FPDFText_GetTextObject(textPage, i32),
                      let want = expected[ptrID(obj)] else { continue }
                var x: Double = 0, y: Double = 0
                FPDFText_GetCharOrigin(textPage, i32, &x, &y)
                if abs(y - want) > band {
                    return declining("the text to replace shares an operator with another line")
                }
            }
        }

        // 1. Neutralise the old operators. An operator's advance only has to be
        //    kept when something still drawn later in the same text block is
        //    placed by the pen it leaves behind; when the whole block is going,
        //    there is nothing left to hold in place.
        let removedIndices = Set(removed.map { $0.index })
        func somethingFollows(_ t: (index: Int, object: FPDF_PAGEOBJECT, showing: TextShowing, codeWidth: Int)) -> Bool {
            let at = walker.objects[t.index].operationIndex
            return walker.objects.contains { other in
                guard let s = other.text, !removedIndices.contains(walker.objects.firstIndex(where: { $0.operationIndex == other.operationIndex }) ?? -1) else { return false }
                return s.endTextIndex == t.showing.endTextIndex && other.operationIndex > at
            }
        }
        var edits: [(range: Range<Int>, text: String)] = []
        for t in removed {
            let op = operations[walker.objects[t.index].operationIndex]
            var text = ""
            if op.name == "\"", op.operands.count >= 2 {
                text += "\(Serializer.formatReal(op.operands[0].doubleValue ?? 0)) Tw \(Serializer.formatReal(op.operands[1].doubleValue ?? 0)) Tc "
            }
            if op.name == "'" || op.name == "\"" { text += "T* " }
            if t.showing.continuesIntoNext && somethingFollows(t) {
                // Prefer the file's own widths: they answer for every run,
                // including ones the engine reports no characters for.
                let fromFile = file.widths(ofFont: fonts[t.showing.fontResource] ?? .null)
                    .flatMap { op.advance(widths: $0, showing: t.showing) }
                guard let advance = fromFile ?? actualAdvance(of: t.object, page: page, showing: t.showing, codeWidth: t.codeWidth) else {
                    return declining("couldn't measure what the old text advanced by")
                }
                let unit = t.showing.fontSize * t.showing.horizontalScale
                text += "[\(Serializer.formatReal(-advance * 1000 / unit))] TJ"
            }
            edits.append((op.range, text))
        }

        // 2. The fonts: one resource per face the lines use. Each is reused
        //    from an earlier edit when that subset already has every glyph,
        //    otherwise the subset the shaper asked for is embedded.
        var update = try IncrementalUpdate(file: file)
        var fontRecords: [EmbeddedFontRecord] = []
        let faces = lines.first?.faces ?? []
        guard lines.allSatisfy({ $0.faces.count == faces.count }) else { return declining("lines disagree about their faces") }
        var resourceNames: [String?] = Array(repeating: nil, count: faces.count)
        var toAdd: [(index: Int, ref: ObjectRef)] = []
        for (i, face) in faces.enumerated() {
            let needed = Set(face.package.widths.keys)
            if let existing = existingFonts.first(where: {
                $0.postScriptName == face.package.postScriptName && needed.isSubset(of: $0.glyphs) && fonts[$0.resourceName] != nil
            }) {
                resourceNames[i] = existing.resourceName
                fontRecords.append(existing)
            } else {
                toAdd.append((i, PDFFontWriter.addFont(face.package, to: &update, tag: PDFFontWriter.subsetTag(for: face.package.program))))
            }
        }
        if !toAdd.isEmpty {
            let names = addResources(fonts: toAdd.map(\.ref), xobjects: [], extGStates: [], page: pdfPage, file: file, update: &update)
            guard names.fonts.count == toAdd.count else { return declining("no room for the font resources") }
            for (slot, name) in zip(toAdd, names.fonts) {
                resourceNames[slot.index] = name
                fontRecords.append(EmbeddedFontRecord(postScriptName: faces[slot.index].package.postScriptName,
                                                      resourceName: name, glyphs: Set(faces[slot.index].package.widths.keys)))
            }
        }
        let resourceNameList = resourceNames.compactMap { $0 }
        guard resourceNameList.count == faces.count else { return declining("a face has no font resource") }

        // 3. Where to draw. Undoing the CTM puts the block in page space, so the
        //    unit's own bounds give the anchors directly.
        guard let inverse = first.showing.ctm.inverted else { return declining("the text block's matrix can't be undone") }
        // The size most of the unit's characters are set in, not the first
        // object's: a paragraph that opens with a larger heading would
        // otherwise come back set throughout at the heading's size.
        var charactersAtSize: [Double: Int] = [:]
        for t in removed {
            let drawn = t.showing.fontSize * t.showing.matrix.xScale
            guard drawn > 0 else { continue }
            let op = operations[walker.objects[t.index].operationIndex]
            var count = 0
            func tally(_ operand: PDFObject) {
                switch operand {
                case .string(let d): count += max(1, d.count / t.codeWidth)
                case .array(let items): items.forEach(tally)
                default: break
                }
            }
            if let last = op.operands.last { tally(last) }
            charactersAtSize[(drawn * 100).rounded() / 100, default: 0] += count
        }
        let size = charactersAtSize.max { a, b in
            a.value != b.value ? a.value < b.value : a.key < b.key
        }?.key ?? (first.showing.fontSize * first.showing.matrix.xScale)
        guard size > 0 else { return declining("the original text has no size") }

        // The paragraph keeps the rhythm it already had: its topmost baseline
        // and the spacing between the ones below. A one-line unit has no
        // spacing to copy, so the font's own line height stands in.
        let oldBaselines = Array(Set(removed.map { ($0.showing.matrix.f * 100).rounded() / 100 })).sorted(by: >)
        let firstBaseline = oldBaselines.first ?? first.showing.matrix.f
        let pitch: Double = {
            guard oldBaselines.count > 1 else { return size * 1.2 }
            let gaps = zip(oldBaselines, oldBaselines.dropFirst()).map { $0 - $1 }.sorted()
            return gaps[gaps.count / 2]
        }()

        var block = "\nq "
        if !first.showing.ctm.isIdentity { block += "\(inverse.pdfOperands) cm " }
        block += "BT 100 Tz 0 Ts "
        // Carry the colour the unit was drawn in, by repeating the very
        // operators that set it rather than trying to re-derive the value.
        for opIndex in first.showing.fillColorOperations {
            block += String(decoding: bytes[operations[opIndex].range], as: UTF8.self) + " "
        }
        // A justified paragraph keeps its justification: every line but the
        // last is stretched back out to the column it came from. The last line
        // of a paragraph is set as it falls, as any typesetter would.
        let columnWidth = (unitBounds.maxX - unitBounds.minX) / size * 1000
        var drawn: [PageRect] = []
        for (index, line) in lines.enumerated() {
            let justifyTo: Double? = (alignment == .justify && index < lines.count - 1) ? columnWidth : nil
            // A justified line fills the column, unless it was already wider,
            // in which case it keeps the width it has rather than being shrunk.
            let widthInEm = justifyTo.map { max($0, line.penAdvance) } ?? line.penAdvance
            let lineWidth = widthInEm / 1000 * size
            let anchor: Double = switch (line.rightToLeft, alignment) {
            case (true, _), (_, .right): unitBounds.maxX - lineWidth    // reads from the right edge
            case (_, .center): (unitBounds.minX + unitBounds.maxX - lineWidth) / 2
            default: unitBounds.minX
            }
            let baseline = firstBaseline - pitch * Double(index)
            block += "1 0 0 1 \(Serializer.formatReal(anchor)) \(Serializer.formatReal(baseline)) Tm "
            block += ShapedText.fragment(line, resourceNames: resourceNameList, fontSize: size,
                                         justifyTo: justifyTo).operators + " "
            drawn.append(PageRect(minX: anchor, minY: baseline, maxX: anchor + lineWidth, maxY: baseline + size))
        }
        block += "ET Q\n"

        let insertAt = operations[first.showing.endTextIndex].range.upperBound
        edits.append((insertAt..<insertAt, block))

        // 4. Write the edits back into their own streams.
        var modified: [Int: [UInt8]] = [:]
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            guard let spanIndex = spans.firstIndex(where: { $0.range.lowerBound <= edit.range.lowerBound && edit.range.upperBound <= $0.range.upperBound }) else {
                return declining("an operator spans two content streams")
            }
            var data = modified[spanIndex] ?? [UInt8](spans[spanIndex].data)
            let lo = edit.range.lowerBound - spans[spanIndex].range.lowerBound
            let hi = edit.range.upperBound - spans[spanIndex].range.lowerBound
            data.replaceSubrange(lo..<hi, with: Array(edit.text.utf8))
            modified[spanIndex] = data
        }
        for (spanIndex, data) in modified {
            var dict = (try file.fetch(spans[spanIndex].ref)).dictValue ?? [:]
            dict["Filter"] = .name("FlateDecode")
            dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
            update.replace(spans[spanIndex].ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(data))))
        }
        let updated = update.data()

        #if DEBUG
        Self.lastRefusedAttempt = updated
        #endif
        guard try verifyShapedUnit(updated: updated, pageIndex: pageIndex, originalPage: page,
                                   removedObjects: Set(removed.map { ptrID($0.object) }),
                                   lines: lines.map(\.text)) else { return nil }
        let written = PageRect(minX: drawn.map(\.minX).min() ?? unitBounds.minX,
                               minY: drawn.map(\.minY).min() ?? unitBounds.minY,
                               maxX: drawn.map(\.maxX).max() ?? unitBounds.maxX,
                               maxY: drawn.map(\.maxY).max() ?? unitBounds.maxY)
        return UnitSpliceOutcome(data: updated, coverageSatisfied: true, uncoveredFontNames: [],
                                 lineDelta: lines.count - max(1, oldBaselines.count),
                                 writtenBounds: written, isNoOp: false, fonts: fontRecords)
    }

    /// Checks a shaped edit: nothing else on the page moved, and the new text
    /// object reads back as the text that was typed. Reading the object rather
    /// than sorting loose glyphs by position is the only honest check here —
    /// in these scripts the glyphs are deliberately not in the typed order.
    private func verifyShapedUnit(updated: Data, pageIndex: Int, originalPage: FPDF_PAGE,
                                  removedObjects: Set<Int>, lines: [String]) throws -> Bool {
        struct G: Hashable { let code: UInt32; let x: Int; let y: Int }
        func chars(_ page: FPDF_PAGE, excluding: Set<Int>) -> [(key: G, object: FPDF_PAGEOBJECT, y: Double)] {
            guard let textPage = FPDFText_LoadPage(page) else { return [] }
            defer { FPDFText_ClosePage(textPage) }
            var out: [(G, FPDF_PAGEOBJECT, Double)] = []
            for i in 0..<Int(FPDFText_CountChars(textPage)) {
                let i32 = Int32(i)
                guard FPDFText_IsGenerated(textPage, i32) == 0, let obj = FPDFText_GetTextObject(textPage, i32),
                      !excluding.contains(ptrID(obj)) else { continue }
                var x: Double = 0, y: Double = 0
                FPDFText_GetCharOrigin(textPage, i32, &x, &y)
                out.append((G(code: FPDFText_GetUnicode(textPage, i32), x: Int((x * 50).rounded()), y: Int((y * 50).rounded())), obj, y))
            }
            return out
        }
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let page = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return false }
        defer { FPDF_ClosePage(page) }

        let kept = chars(originalPage, excluding: removedObjects)
        var after = chars(page, excluding: [])
        var pool = Dictionary(grouping: after.indices, by: { after[$0].key })
        var consumed = Set<Int>()
        for (g, _, _) in kept {
            guard var list = pool[g], let idx = list.popLast() else {
                Self.lastSpliceDecline = "verify: a glyph elsewhere on the page moved or changed"
                return false
            }
            pool[g] = list
            consumed.insert(idx)
        }
        let fresh = after.indices.filter { !consumed.contains($0) }
        guard !fresh.isEmpty else {
            Self.lastSpliceDecline = "verify: the new text didn't reach the page"
            return false
        }
        // The new text is one showing operator per line, so read it back a
        // baseline at a time and compare line for line.
        // Group what is new by the baseline it sits on rather than by which
        // object it landed in: one line is normally one operator, but a stray
        // pairing elsewhere on the page shouldn't be read as an extra line.
        var rows: [(y: Double, objects: [FPDF_PAGEOBJECT])] = []
        for i in fresh {
            let y = after[i].y
            if let at = rows.firstIndex(where: { abs($0.y - y) < 1.5 }) {
                if !rows[at].objects.contains(where: { $0 == after[i].object }) { rows[at].objects.append(after[i].object) }
            } else {
                rows.append((y, [after[i].object]))
            }
        }
        let ordered = rows.sorted { $0.y > $1.y }
        guard ordered.count == lines.count else {
            Self.lastSpliceDecline = "verify: the new text landed on \(ordered.count) lines, not \(lines.count)"
            return false
        }
        for (entry, expected) in zip(ordered, lines) {
            let read = entry.objects
                .map { reloaded.roundTripText(page: page, object: $0) }
                .joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let want = expected.trimmingCharacters(in: .whitespacesAndNewlines)
            // Spacing is not stored in a PDF, it is inferred from the gaps
            // between glyphs, so where a reader puts a space is its own
            // business and no basis for refusing an edit.
            if Self.withoutSpacing(read) == Self.withoutSpacing(want) { continue }
            // A line that mixes directions — an Arabic sentence quoting a
            // product name in Latin — has no single order that both a writer
            // and a reader agree on: the file stores glyphs left to right,
            // every reader puts them back by its own reckoning, and the
            // answers differ at the seams. What can still be insisted on is
            // that nothing was lost, gained or swapped, so for these the
            // characters are compared as a set.
            if Self.mixesDirections(want), Self.sameCharacters(read, want) { continue }
            Self.lastSpliceDecline = "verify: reads back as “\(read)”, not “\(want)”"
            return false
        }
        return true
    }

    /// A string with every kind of space taken out.
    static func withoutSpacing(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
    }

    /// Whether a string contains both right-to-left and left-to-right letters.
    static func mixesDirections(_ text: String) -> Bool {
        var rtl = false, ltr = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: rtl = true
            case 0x41...0x5A, 0x61...0x7A, 0x00C0...0x02AF, 0x0370...0x058F: ltr = true
            default: break
            }
            if rtl && ltr { return true }
        }
        return false
    }

    /// Brackets and quotes that come in a left and a right form. Which one is
    /// drawn in right-to-left text is a matter of rendering — a reader mirrors
    /// them — so the pair is counted as one character when comparing content.
    private static let mirrored: [UInt32: UInt32] = [
        0x29: 0x28, 0x5D: 0x5B, 0x7D: 0x7B, 0x3E: 0x3C,        // ) ] } >
        0xBB: 0xAB, 0x203A: 0x2039,                            // » ›
        0x2019: 0x2018, 0x201D: 0x201C,                        // ’ ”
    ]

    /// Whether two strings are made of the same characters, ignoring the order,
    /// any spacing, the invisible marks readers insert to record direction, and
    /// which way round a bracket faces.
    static func sameCharacters(_ a: String, _ b: String) -> Bool {
        func bag(_ s: String) -> [UInt32: Int] {
            var counts: [UInt32: Int] = [:]
            for scalar in s.unicodeScalars {
                switch scalar.value {
                case 0x20, 0x0A, 0x0D, 0x09, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x00A0: continue
                default: counts[mirrored[scalar.value] ?? scalar.value, default: 0] += 1
                }
            }
            return counts
        }
        return bag(a) == bag(b)
    }

    /// Declines with a reason a person could act on.
    func declining(_ reason: String) -> UnitSpliceOutcome? {
        Self.lastSpliceDecline = reason
        return nil
    }
}
