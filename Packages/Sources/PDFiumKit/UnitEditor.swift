import CPDFium
import Foundation

/// Edits a whole text unit — a paragraph, heading or multi-run line — that may
/// span several text objects and several lines.
///
/// The planner works per the brief:
/// - The unit's glyphs are read from all its objects and grouped into lines; each
///   character keeps its style (font object, size, colour, render mode, baseline
///   offset).
/// - A character-level diff maps the new text onto those styles: the unchanged
///   prefix and suffix keep theirs and typed text inherits the style of the
///   character before the insertion point, so mixed styles survive.
/// - Lines that lie wholly in the unchanged prefix or suffix are not touched at
///   all. A single changed line that still fits is rewritten in place; otherwise
///   the paragraph is re-wrapped from that line to its end (greedy, same pitch,
///   same body indent, justified non-last lines when the unit is justified).
/// - Each original font is replaced by exactly one font for the whole unit: the
///   original if it round-trips every character it must draw, else the supplied
///   fallback for that font name.
extension PDFiumDocument {

    public enum UnitAlignment: Sendable { case left, center, right, justify }

    /// A rectangle in page space (y up).
    public struct PageRect: Sendable, Equatable {
        public var minX: Double, minY: Double, maxX: Double, maxY: Double
        public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
            self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY
        }
        nonisolated public var width: Double { maxX - minX }
        nonisolated public var height: Double { maxY - minY }
    }

    /// Style changes chosen in the editor's toolbar. Any override rewrites the whole
    /// unit, since unchanged lines would otherwise keep the old style.
    public struct StyleOverrides: Sendable, Equatable {
        /// Replacement faces keyed by original base font name (each run gets the face
        /// of the chosen family with its own weight and italic).
        public var fontsByBaseName: [String: Data] = [:]
        /// Multiplies every run's size (and the line pitch and word spacing).
        public var sizeScale: Double?
        /// Replaces every run's fill colour.
        public var color: RawColor?
        /// Rewrite every line even without a font/size/colour change (e.g. the
        /// user changed only the alignment).
        public var rewriteAll: Bool
        public init(fontsByBaseName: [String: Data] = [:], sizeScale: Double? = nil, color: RawColor? = nil,
                    rewriteAll: Bool = false) {
            self.fontsByBaseName = fontsByBaseName
            self.sizeScale = sizeScale
            self.color = color
            self.rewriteAll = rewriteAll
        }
        public var isEmpty: Bool { fontsByBaseName.isEmpty && sizeScale == nil && color == nil && !rewriteAll }
    }

    public struct UnitEditOutcome: Sendable {
        /// The edited document, or nil when nothing changed or coverage failed.
        public let data: Data?
        /// Base font names whose characters couldn't be drawn (no usable fallback).
        public let uncoveredFontNames: [String]
        /// New line count minus old line count.
        public let lineDelta: Int
        /// Where the new text was written, for overlap warnings.
        public let writtenBounds: PageRect?
        public var changed: Bool { data != nil }
        public var coverageSatisfied: Bool { uncoveredFontNames.isEmpty }
    }

    // MARK: - Internal model

    struct EditStyle {
        let font: FPDF_FONT
        let size: Float
        let r: UInt32, g: UInt32, b: UInt32, a: UInt32
        let renderMode: FPDF_TEXT_RENDERMODE
        let baseName: String
    }

    struct Glyph {
        let code: UInt32
        let x: Double, y: Double        // baseline origin
        let left: Double, right: Double // loose box
        let style: Int
        let objectID: Int
    }

    /// One editable character (a ligature glyph counts once but displays as two).
    struct EditChar {
        var display: String
        var write: String
        var style: Int
        var yOffset: Double
        var kind: Kind
        /// Index of the first character of this unit in the new text.
        var newStart: Int = 0
        enum Kind { case glyph, space, lineBreak }
    }

    struct OldLine {
        var glyphs: [Glyph]
        var baseline: Double
        var x: Double
        var inkRight: Double
        var chars: [EditChar]
    }

    // MARK: - Entry point

    public func replacingUnit(
        pageIndex: Int,
        objectIndices: [Int],
        unitBounds: PageRect,
        newText: String,
        alignment: UnitAlignment,
        wrapsLines: Bool,
        fallbackFonts: [String: Data] = [:],
        overrides: StyleOverrides = StyleOverrides()
    ) throws -> UnitEditOutcome {
        let restyling = !overrides.isEmpty
        let sizeScale = overrides.sizeScale ?? 1
        let doc = rawHandle
        guard let page = FPDF_LoadPage(doc, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }

        // Resolve the unit's text objects.
        var targets: [Int: (index: Int, object: FPDF_PAGEOBJECT)] = [:]
        for index in Set(objectIndices) where index >= 0 {
            guard let obj = FPDFPage_GetObject(page, Int32(index)),
                  FPDFPageObj_GetType(obj) == FPDF_PAGEOBJ_TEXT else { continue }
            targets[ptrID(obj)] = (index, obj)
        }
        guard !targets.isEmpty else { throw PDFiumError.renderFailed }

        // Styles, one per distinct (font, size, colour, render mode).
        var styles: [EditStyle] = []
        var styleIndexByKey: [String: Int] = [:]
        var styleOfObject: [Int: Int] = [:]
        func style(of obj: FPDF_PAGEOBJECT) -> Int? {
            let id = ptrID(obj)
            if let s = styleOfObject[id] { return s }
            guard let font = FPDFTextObj_GetFont(obj) else { return nil }
            var nominal: Float = 0
            _ = FPDFTextObj_GetFontSize(obj, &nominal)
            var m = FS_MATRIX()
            _ = FPDFPageObj_GetMatrix(obj, &m)
            let scale = sqrt(abs(Double(m.a) * Double(m.d) - Double(m.b) * Double(m.c)))
            let size = Float(Double(nominal) * (scale > 0 ? scale : 1))
            var r: UInt32 = 0, g: UInt32 = 0, b: UInt32 = 0, a: UInt32 = 255
            _ = FPDFPageObj_GetFillColor(obj, &r, &g, &b, &a)
            let mode = FPDFTextObj_GetTextRenderMode(obj)
            let key = "\(ptrID(font))|\(Int((size * 10).rounded()))|\(r),\(g),\(b),\(a)|\(mode.rawValue)"
            if let existing = styleIndexByKey[key] {
                styleOfObject[id] = existing
                return existing
            }
            let name = readCString { buf, len in FPDFFont_GetBaseFontName(font, buf, len) }
            styles.append(EditStyle(font: font, size: size, r: r, g: g, b: b, a: a, renderMode: mode, baseName: name))
            let index = styles.count - 1
            styleIndexByKey[key] = index
            styleOfObject[id] = index
            return index
        }

        // Read every glyph of the target objects, and the characters each font
        // already draws anywhere on the page (its coverage: subsets only contain
        // those glyphs, even when the encoding could name others).
        var allGlyphs: [Glyph] = []
        var drawnByFont: [Int: Set<UInt32>] = [:]
        do {
            guard let textPage = FPDFText_LoadPage(page) else { throw PDFiumError.renderFailed }
            defer { FPDFText_ClosePage(textPage) }
            let count = Int(FPDFText_CountChars(textPage))
            for i in 0..<count {
                let i32 = Int32(i)
                guard FPDFText_IsGenerated(textPage, i32) == 0,
                      let obj = FPDFText_GetTextObject(textPage, i32) else { continue }
                if let font = FPDFTextObj_GetFont(obj) {
                    drawnByFont[ptrID(font), default: []].insert(FPDFText_GetUnicode(textPage, i32))
                }
                guard targets[ptrID(obj)] != nil else { continue }
                let code = FPDFText_GetUnicode(textPage, i32)
                if code == 0 || code == 10 || code == 13 { continue }
                guard let s = style(of: obj) else { continue }
                var x: Double = 0, y: Double = 0
                FPDFText_GetCharOrigin(textPage, i32, &x, &y)
                var box = FS_RECTF()
                FPDFText_GetLooseCharBox(textPage, i32, &box)
                allGlyphs.append(Glyph(code: code, x: x, y: y, left: Double(box.left), right: Double(box.right),
                                       style: s, objectID: ptrID(obj)))
            }
        }

        // Glyphs inside the unit form its lines; any others belong to content that
        // merely shares an object with the unit and must be preserved in place.
        let inside = allGlyphs.filter {
            $0.x >= unitBounds.minX - 1 && $0.x <= unitBounds.maxX + 1
                && $0.y >= unitBounds.minY - 1 && $0.y <= unitBounds.maxY + 1
        }
        guard !inside.isEmpty else { throw PDFiumError.renderFailed }
        let maxSize = Double(inside.map { styles[$0.style].size }.max() ?? 12)
        let lines = buildLines(inside, styles: styles, maxSize: maxSize)
        let lineCount = lines.count

        // Flatten old lines into one stream separated by line-break spaces.
        var oldChars: [EditChar] = []
        var lineRanges: [Range<Int>] = []      // character ranges in the flattened text
        var oldDisplay: [Character] = []
        var charToUnit: [Int] = []
        for (li, line) in lines.enumerated() {
            if li > 0, let last = oldChars.last {
                let sep = EditChar(display: " ", write: " ", style: last.style, yOffset: 0, kind: .space)
                oldChars.append(sep)
                oldDisplay.append(" ")
                charToUnit.append(oldChars.count - 1)
            }
            let start = oldDisplay.count
            for ch in line.chars {
                oldChars.append(ch)
                for c in ch.display {
                    oldDisplay.append(c)
                    charToUnit.append(oldChars.count - 1)
                }
            }
            lineRanges.append(start..<oldDisplay.count)
        }
        // Character offset where each unit starts in the flattened text.
        var unitStart = [Int](repeating: 0, count: oldChars.count)
        for (offset, unit) in charToUnit.enumerated().reversed() { unitStart[unit] = offset }

        let newDisplay = Array(newText)
        let oldCount = oldDisplay.count, newCount = newDisplay.count

        // Common prefix and (non-overlapping) suffix.
        var p = 0
        while p < oldCount, p < newCount, oldDisplay[p] == newDisplay[p] { p += 1 }
        if p == oldCount, p == newCount, !restyling {
            return UnitEditOutcome(data: nil, uncoveredFontNames: [], lineDelta: 0, writtenBounds: nil)
        }
        var s = 0
        while s < min(oldCount, newCount) - p,
              oldDisplay[oldCount - 1 - s] == newDisplay[newCount - 1 - s] { s += 1 }

        // Build the new character stream with styles.
        var newChars: [EditChar] = []
        func appendPlain(_ c: Character, style: Int, yOffset: Double, at index: Int) {
            let kind: EditChar.Kind = c == "\n" ? .lineBreak : (c == " " ? .space : .glyph)
            newChars.append(EditChar(display: String(c), write: String(c), style: style, yOffset: yOffset,
                                     kind: kind, newStart: index))
        }
        // Prefix.
        var i = 0
        while i < p {
            let u = charToUnit[i]
            let unit = oldChars[u]
            let end = unitStart[u] + unit.display.count
            if end <= p {
                var copy = unit
                copy.newStart = i
                newChars.append(copy)
                i = end
            } else {
                for k in i..<p { appendPlain(oldDisplay[k], style: unit.style, yOffset: unit.yOffset, at: k) }
                i = p
            }
        }
        // Typed middle inherits the style of the character before the cursor.
        let donor = oldChars[charToUnit[max(0, min(p, oldCount) - 1)]]
        for k in p..<(newCount - s) {
            appendPlain(newDisplay[k], style: donor.style, yOffset: donor.yOffset, at: k)
        }
        // Suffix.
        let suffixStartOld = oldCount - s
        var j = suffixStartOld
        while j < oldCount {
            let u = charToUnit[j]
            let unit = oldChars[u]
            let newIndex = newCount - (oldCount - j)
            if unitStart[u] >= suffixStartOld {
                var copy = unit
                copy.newStart = newIndex
                newChars.append(copy)
                j = unitStart[u] + unit.display.count
            } else {
                appendPlain(oldDisplay[j], style: unit.style, yOffset: unit.yOffset, at: newIndex)
                j += 1
            }
        }

        // Which old lines are untouched?
        var keptPrefix = 0
        for li in 0..<(lineCount - 1) where lineRanges[li].upperBound + 1 <= p { keptPrefix = li + 1 }
        var keptSuffix = 0
        if lineCount > 1 {
            for li in stride(from: lineCount - 1, through: 1, by: -1) {
                if lineRanges[li].lowerBound - 1 >= suffixStartOld, li >= keptPrefix + 1 { keptSuffix += 1 } else { break }
            }
        }
        if restyling { keptPrefix = 0; keptSuffix = 0 }   // a restyle rewrites every line
        let firstChanged = min(keptPrefix, lineCount - 1)
        let lastChangedExclusive = max(firstChanged + 1, lineCount - keptSuffix)

        // New characters belonging to the changed region.
        let newStart = firstChanged == 0 ? 0 : lineRanges[firstChanged].lowerBound
        let newEnd: Int
        if lastChangedExclusive < lineCount {
            newEnd = newCount - (oldCount - (lineRanges[lastChangedExclusive].lowerBound - 1))
        } else {
            newEnd = newCount
        }
        func trimmed(_ chars: [EditChar]) -> [EditChar] {
            var c = chars
            while c.first?.kind == .space { c.removeFirst() }
            while c.last?.kind == .space { c.removeLast() }
            return c
        }
        let changedSlice = trimmed(newChars.filter { $0.newStart >= newStart && $0.newStart < newEnd })
        let tailSlice = trimmed(newChars.filter { $0.newStart >= newStart })

        // Geometry.
        let rightEdge = unitBounds.maxX
        let bodyX = lineCount > 1 ? lines[1].x : lines[0].x
        let pitch: Double = {
            guard lineCount > 1 else { return 1.2 * maxSize }
            let diffs = zip(lines, lines.dropFirst()).map { $0.baseline - $1.baseline }.sorted()
            return diffs[diffs.count / 2]
        }() * sizeScale
        let spaceAdvance = measuredSpaceAdvance(lines: lines, size: maxSize) * sizeScale
        func writeSize(_ style: Int) -> Float { styles[style].size * Float(sizeScale) }

        // Decide the plan.
        enum Plan { case singleLine, wrap, noWrap }
        let rewrittenLines: Range<Int>
        let plan: Plan
        let content: [EditChar]
        if !wrapsLines {
            plan = .noWrap
            rewrittenLines = firstChanged..<lastChangedExclusive
            content = changedSlice
        } else if lastChangedExclusive - firstChanged == 1, !changedSlice.contains(where: { $0.kind == .lineBreak }),
                  !changedSlice.isEmpty {
            plan = .singleLine     // may still fall back to .wrap if it doesn't fit
            rewrittenLines = firstChanged..<(firstChanged + 1)
            content = changedSlice
        } else {
            plan = .wrap
            rewrittenLines = firstChanged..<lineCount
            content = tailSlice
        }

        // Font coverage per style (one font per original font for the unit).
        var writeFonts: [Int: FPDF_FONT] = [:]
        var uncovered: [String] = []
        var embeddedCache: [String: FPDF_FONT] = [:]
        let usedStyles = Set(content.filter { $0.kind == .glyph }.map(\.style))
        for styleIndex in usedStyles.sorted() {
            let st = styles[styleIndex]
            let sample = String(Set(content.filter { $0.style == styleIndex && $0.kind == .glyph }.map(\.write))
                .sorted().joined())
            if let forced = overrides.fontsByBaseName[st.baseName] {
                // The user picked a family: always use it (if it can draw the text).
                let font: FPDF_FONT? = embeddedCache["pick|" + st.baseName] ?? loadEmbeddedFont(doc: doc, program: forced)
                if let font {
                    embeddedCache["pick|" + st.baseName] = font
                    if sample.isEmpty || covers(font: font, size: st.size, text: sample, doc: doc, page: page) {
                        writeFonts[styleIndex] = font
                        continue
                    }
                }
                uncovered.append(st.baseName)
                continue
            }
            let drawn = drawnByFont[ptrID(st.font)] ?? []
            let alreadyDrawn = sample.unicodeScalars.allSatisfy { drawn.contains($0.value) }
            if sample.isEmpty || (alreadyDrawn && covers(font: st.font, size: st.size, text: sample, doc: doc, page: page)) {
                writeFonts[styleIndex] = st.font
                continue
            }
            if let data = fallbackFonts[st.baseName] {
                let font: FPDF_FONT? = embeddedCache[st.baseName] ?? loadEmbeddedFont(doc: doc, program: data)
                if let font {
                    embeddedCache[st.baseName] = font
                    if covers(font: font, size: st.size, text: sample, doc: doc, page: page) {
                        writeFonts[styleIndex] = font
                        continue
                    }
                }
            }
            uncovered.append(st.baseName)
        }
        if !uncovered.isEmpty {
            return UnitEditOutcome(data: nil, uncoveredFontNames: Array(Set(uncovered)).sorted(),
                                   lineDelta: 0, writtenBounds: nil)
        }

        // Measurement with the chosen fonts.
        var advanceCache: [String: (advance: Double, inkRight: Double)] = [:]
        func measure(_ text: String, style: Int) -> (advance: Double, inkRight: Double) {
            let key = "\(style)|\(text)"
            if let cached = advanceCache[key] { return cached }
            let st = styles[style]
            let font = writeFonts[style] ?? st.font
            let inkRight = boundsRight(text, font: font, size: writeSize(style), doc: doc)
            let advance: Double
            if let last = text.last {
                advance = boundsRight(text + String(last), font: font, size: writeSize(style), doc: doc)
                    - boundsRight(String(last), font: font, size: writeSize(style), doc: doc)
            } else {
                advance = 0
            }
            let result = (max(advance, 0), inkRight)
            advanceCache[key] = result
            return result
        }

        // Words → pieces (maximal same-style runs) with measurements.
        struct Piece { var text: String; var style: Int; var yOffset: Double; var advance: Double; var inkRight: Double }
        struct Word { var pieces: [Piece]; var spacesBefore: Int; var breakBefore: Bool
            var advance: Double { pieces.reduce(0) { $0 + $1.advance } }
            var inkWidth: Double {
                guard let last = pieces.last else { return 0 }
                return pieces.dropLast().reduce(0) { $0 + $1.advance } + last.inkRight
            }
        }
        func words(from chars: [EditChar]) -> [Word] {
            var result: [Word] = []
            var current: [EditChar] = []
            var pendingSpaces = 0
            var pendingBreak = false
            func flush() {
                guard !current.isEmpty else { return }
                var pieces: [Piece] = []
                for ch in current {
                    if var last = pieces.last, last.style == ch.style, last.yOffset == ch.yOffset {
                        last.text += ch.write
                        pieces[pieces.count - 1] = last
                    } else {
                        pieces.append(Piece(text: ch.write, style: ch.style, yOffset: ch.yOffset, advance: 0, inkRight: 0))
                    }
                }
                for k in pieces.indices {
                    let m = measure(pieces[k].text, style: pieces[k].style)
                    pieces[k].advance = m.advance
                    pieces[k].inkRight = m.inkRight
                }
                result.append(Word(pieces: pieces, spacesBefore: pendingSpaces, breakBefore: pendingBreak))
                current = []
                pendingSpaces = 0
                pendingBreak = false
            }
            for ch in chars {
                switch ch.kind {
                case .glyph: current.append(ch)
                case .space: flush(); pendingSpaces += 1
                case .lineBreak: flush(); pendingBreak = true; pendingSpaces = 0
                }
            }
            flush()
            return result
        }

        // Lay out into lines: each line is (words, width).
        struct LaidLine { var words: [Word]; var width: Double; var gaps: Int }
        func lineWidth(_ ws: [Word]) -> (width: Double, gaps: Int) {
            var x = 0.0
            var ink = 0.0
            var gaps = 0
            for (k, w) in ws.enumerated() {
                if k > 0 { x += spaceAdvance * Double(max(1, w.spacesBefore)); gaps += 1 }
                ink = x + w.inkWidth
                x += w.advance
            }
            return (ink, gaps)
        }
        func layout(_ ws: [Word], firstX: Double, otherX: Double, wrap: Bool) -> [LaidLine] {
            var out: [LaidLine] = []
            var current: [Word] = []
            for w in ws {
                if w.breakBefore, !current.isEmpty {
                    let m = lineWidth(current); out.append(LaidLine(words: current, width: m.width, gaps: m.gaps)); current = []
                }
                if wrap, !current.isEmpty {
                    let lineX = out.isEmpty ? firstX : otherX
                    let candidate = lineWidth(current + [w]).width
                    if lineX + candidate > rightEdge + 0.5 {
                        let m = lineWidth(current); out.append(LaidLine(words: current, width: m.width, gaps: m.gaps)); current = []
                    }
                }
                current.append(w)
            }
            if !current.isEmpty || out.isEmpty {
                let m = lineWidth(current); out.append(LaidLine(words: current, width: m.width, gaps: m.gaps))
            }
            return out
        }

        let allWords = words(from: content)
        var laid: [LaidLine]
        var effectiveRewritten = rewrittenLines
        var effectivePlan = plan
        switch plan {
        case .singleLine:
            laid = layout(allWords, firstX: lines[firstChanged].x, otherX: bodyX, wrap: false)
            if lines[firstChanged].x + (laid.first?.width ?? 0) > rightEdge + 0.5 {
                // Overflow: re-wrap from this line to the paragraph's end.
                effectivePlan = .wrap
                effectiveRewritten = firstChanged..<lineCount
                laid = layout(words(from: tailSlice), firstX: lines[firstChanged].x, otherX: bodyX, wrap: true)
            }
        case .wrap:
            laid = layout(allWords, firstX: lines[firstChanged].x, otherX: bodyX, wrap: true)
        case .noWrap:
            laid = layout(allWords, firstX: lines[firstChanged].x, otherX: lines[firstChanged].x, wrap: false)
        }

        // Re-check coverage if the overflow fallback pulled in more styles.
        if effectivePlan == .wrap, plan != .wrap {
            for ch in tailSlice where ch.kind == .glyph && writeFonts[ch.style] == nil {
                let st = styles[ch.style]
                let sample = String(Set(tailSlice.filter { $0.style == ch.style && $0.kind == .glyph }.map(\.write))
                    .sorted().joined())
                let drawn = drawnByFont[ptrID(st.font)] ?? []
                if sample.unicodeScalars.allSatisfy({ drawn.contains($0.value) }),
                   covers(font: st.font, size: st.size, text: sample, doc: doc, page: page) {
                    writeFonts[ch.style] = st.font
                } else {
                    return UnitEditOutcome(data: nil, uncoveredFontNames: [st.baseName], lineDelta: 0, writtenBounds: nil)
                }
            }
        }

        // Objects to remove: every target object with a glyph on a rewritten line.
        let rewrittenBaselines = effectiveRewritten.map { lines[$0].baseline }
        var rewrittenGlyphIDs = Set<String>()
        for li in effectiveRewritten {
            for g in lines[li].glyphs { rewrittenGlyphIDs.insert(glyphKey(g)) }
        }
        let removedObjectIDs = Set(effectiveRewritten.flatMap { lines[$0].glyphs.map(\.objectID) })
        // Glyphs of removed objects that are not being rewritten are re-emitted pinned.
        let preserved = allGlyphs.filter { removedObjectIDs.contains($0.objectID) && !rewrittenGlyphIDs.contains(glyphKey($0)) }
        // Other objects on the rewritten lines are frozen too (kerned showings).
        let siblings = captureBaselineSiblings(page: page, excludingIDs: Set(targets.keys), baselines: rewrittenBaselines)

        // Remove the old objects, remembering where the first one sat.
        var insertIndex = Int.max
        for (id, target) in targets where removedObjectIDs.contains(id) {
            insertIndex = min(insertIndex, target.index)
        }
        for (id, target) in targets where removedObjectIDs.contains(id) {
            FPDFPage_RemoveObject(page, target.object)
            FPDFPageObj_Destroy(target.object)
        }
        if insertIndex == Int.max { insertIndex = Int(FPDFPage_CountObjects(page)) }
        insertIndex = min(insertIndex, Int(FPDFPage_CountObjects(page)))

        // Write the new lines.
        let firstBaseline = lines[firstChanged].baseline
        let isLastLineOfUnit: (Int) -> Bool = { k in
            effectivePlan == .wrap ? k == laid.count - 1 : effectiveRewritten.upperBound == lineCount
        }
        var written: PageRect?
        for (k, line) in laid.enumerated() {
            let baseline = firstBaseline - Double(k) * pitch
            let lineStartX = k == 0 ? lines[firstChanged].x : bodyX
            var x: Double
            var gapExtra = 0.0
            switch alignment {
            case .left:
                x = lineStartX
            case .right:
                let edge = effectivePlan == .noWrap ? lines[firstChanged].inkRight : rightEdge
                x = edge - line.width
            case .center:
                let center = effectivePlan == .noWrap
                    ? (lines[firstChanged].x + lines[firstChanged].inkRight) / 2
                    : (unitBounds.minX + unitBounds.maxX) / 2
                x = center - line.width / 2
            case .justify:
                x = lineStartX
                let available = rightEdge - lineStartX
                let slack = available - line.width
                if !isLastLineOfUnit(k), line.gaps > 0, slack > 0, slack < 0.3 * available {
                    gapExtra = slack / Double(line.gaps)
                }
            }
            let lineLeft = x
            for (wi, word) in line.words.enumerated() {
                if wi > 0 { x += spaceAdvance * Double(max(1, word.spacesBefore)) + gapExtra }
                for piece in word.pieces {
                    let st = styles[piece.style]
                    let font = writeFonts[piece.style] ?? st.font
                    guard let obj = FPDFPageObj_CreateTextObj(doc, font, writeSize(piece.style)) else { continue }
                    setObjectText(obj, piece.text)
                    var m = FS_MATRIX(a: 1, b: 0, c: 0, d: 1, e: Float(x), f: Float(baseline + piece.yOffset * sizeScale))
                    FPDFPageObj_SetMatrix(obj, &m)
                    if let c = overrides.color {
                        FPDFPageObj_SetFillColor(obj, UInt32((c.r * 255).rounded()), UInt32((c.g * 255).rounded()),
                                                 UInt32((c.b * 255).rounded()), UInt32((c.a * 255).rounded()))
                    } else {
                        FPDFPageObj_SetFillColor(obj, st.r, st.g, st.b, st.a)
                    }
                    FPDFTextObj_SetTextRenderMode(obj, st.renderMode)
                    FPDFPage_InsertObjectAtIndex(page, obj, insertIndex)
                    insertIndex += 1
                    x += piece.advance
                }
            }
            let lineRect = PageRect(minX: lineLeft, minY: baseline - 0.25 * maxSize * sizeScale,
                                    maxX: lineLeft + line.width + gapExtra * Double(line.gaps),
                                    maxY: baseline + 0.8 * maxSize * sizeScale)
            written = written.map {
                PageRect(minX: min($0.minX, lineRect.minX), minY: min($0.minY, lineRect.minY),
                         maxX: max($0.maxX, lineRect.maxX), maxY: max($0.maxY, lineRect.maxY))
            } ?? lineRect
        }

        // Re-emit preserved glyphs of removed objects, pinned to their origins,
        // grouped by original object so each keeps its own style.
        var preservedOrder: [Int] = []
        var preservedByObject: [Int: [Glyph]] = [:]
        for g in preserved {
            if preservedByObject[g.objectID] == nil { preservedOrder.append(g.objectID) }
            preservedByObject[g.objectID, default: []].append(g)
        }
        for id in preservedOrder {
            guard let group = preservedByObject[id], let first = group.first else { continue }
            let st = styles[first.style]
            let style = PinStyle(font: st.font, size: st.size, r: st.r, g: st.g, b: st.b, a: st.a,
                                 renderMode: st.renderMode)
            emitPinned(group.map { PinGlyph(code: $0.code, x: $0.x, y: $0.y) }, style: style, page: page, at: nil)
        }
        reemitSiblingsPinned(doc: doc, page: page, siblings: siblings)
        let finalData = try finalizePage(page, pageIndex: pageIndex)

        let newLineCount: Int
        switch effectivePlan {
        case .wrap: newLineCount = firstChanged + laid.count
        case .singleLine: newLineCount = lineCount
        case .noWrap: newLineCount = lineCount - effectiveRewritten.count + laid.count
        }
        return UnitEditOutcome(data: finalData, uncoveredFontNames: [],
                               lineDelta: newLineCount - lineCount, writtenBounds: written)
    }

    // MARK: - Helpers

    func glyphKey(_ g: Glyph) -> String {
        "\(g.objectID)|\(Int((g.x * 100).rounded()))|\(Int((g.y * 100).rounded()))|\(g.code)"
    }

    /// Groups glyphs into baselines (top to bottom) and builds each line's
    /// characters, inserting a space where a word gap has no space glyph.
    func buildLines(_ glyphs: [Glyph], styles: [EditStyle], maxSize: Double) -> [OldLine] {
        let tolerance = max(2.0, 0.45 * maxSize)
        var groups: [[Glyph]] = []
        var groupY: [Double] = []
        for g in glyphs.sorted(by: { $0.y > $1.y }) {
            if let i = groupY.firstIndex(where: { abs($0 - g.y) <= tolerance }) {
                groups[i].append(g)
            } else {
                groups.append([g])
                groupY.append(g.y)
            }
        }
        var lines: [OldLine] = []
        for group in groups {
            let ordered = group.sorted { $0.x < $1.x }
            var counts: [Int: Int] = [:]
            for g in ordered where g.code != 32 { counts[Int((g.y * 10).rounded()), default: 0] += 1 }
            let baseline = Double(counts.max { $0.value < $1.value }?.key ?? Int((ordered[0].y * 10).rounded())) / 10
            var chars: [EditChar] = []
            var prevRight: Double?
            var prevWasSpace = true
            for g in ordered {
                let size = Double(styles[g.style].size)
                let isSpace = g.code == 32
                if !isSpace, !prevWasSpace, let pr = prevRight, g.left - pr > 0.15 * size, let last = chars.last {
                    chars.append(EditChar(display: " ", write: " ", style: last.style, yOffset: 0, kind: .space))
                }
                let scalar = Unicode.Scalar(g.code).map(String.init) ?? ""
                let display = scalar.count == 1 ? (ligatureMap[Character(scalar)] ?? scalar) : scalar
                let offset = abs(g.y - baseline) < 0.5 ? 0 : g.y - baseline
                chars.append(EditChar(display: display, write: scalar, style: g.style, yOffset: offset,
                                      kind: isSpace ? .space : .glyph))
                if !isSpace { prevRight = g.right }
                prevWasSpace = isSpace
            }
            while chars.first?.kind == .space { chars.removeFirst() }
            while chars.last?.kind == .space { chars.removeLast() }
            let visible = ordered.filter { $0.code != 32 }
            lines.append(OldLine(glyphs: ordered, baseline: baseline,
                                 x: visible.first?.x ?? ordered[0].x,
                                 inkRight: visible.map(\.right).max() ?? ordered[0].right,
                                 chars: chars))
        }
        return lines.sorted { $0.baseline > $1.baseline }
    }

    /// The space advance used between words: the median distance from a word's
    /// last glyph (loose right edge) to the next word's origin in the original.
    func measuredSpaceAdvance(lines: [OldLine], size: Double) -> Double {
        let fallback = 0.25 * size
        var gaps: [Double] = []
        for line in lines {
            let visible = line.glyphs.sorted { $0.x < $1.x }
            var prev: Glyph?
            var sawSpace = false
            for g in visible {
                if g.code == 32 { sawSpace = true; continue }
                if let p = prev {
                    let gap = g.x - p.right
                    if sawSpace || gap > 0.15 * size { gaps.append(gap) }
                }
                prev = g
                sawSpace = false
            }
        }
        let positive = gaps.filter { $0 > 0 }.sorted()
        return positive.isEmpty ? fallback : positive[positive.count / 2]
    }

    /// Whether `font` draws `text` exactly (round trip through a scratch object).
    func covers(font: FPDF_FONT, size: Float, text: String, doc: FPDF_DOCUMENT, page: FPDF_PAGE) -> Bool {
        guard let obj = FPDFPageObj_CreateTextObj(doc, font, size) else { return false }
        setObjectText(obj, text)
        FPDFPage_InsertObject(page, obj)
        let back = roundTripText(page: page, object: obj)
        FPDFPage_RemoveObject(page, obj)
        FPDFPageObj_Destroy(obj)
        return Self.textMatches(extracted: expandLigatures(back), expected: expandLigatures(text))
    }

    func expandLigatures(_ s: String) -> String {
        String(s.flatMap { ligatureMap[$0] ?? String($0) })
    }

    /// Right edge of `text`'s ink when drawn at the origin with `font` at `size`.
    func boundsRight(_ text: String, font: FPDF_FONT, size: Float, doc: FPDF_DOCUMENT) -> Double {
        guard let obj = FPDFPageObj_CreateTextObj(doc, font, size) else { return 0 }
        defer { FPDFPageObj_Destroy(obj) }
        setObjectText(obj, text)
        var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
        guard FPDFPageObj_GetBounds(obj, &l, &b, &r, &t) != 0 else { return 0 }
        return Double(r)
    }
}
