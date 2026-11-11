import CPDFium
import Foundation

/// Emitter-agnostic planning for a unit edit: which original objects go, and
/// which pieces of text are drawn where, in what style. The regenerating engine
/// (`replacingUnit`) still carries its own copy of this logic; the splicer uses
/// this one. Once the splicer covers every case the old copy goes.
extension PDFiumDocument {

    struct PlacedPiece {
        var text: String
        var style: Int
        var x: Double
        var baseline: Double
        var size: Float
    }

    struct UnitPlan {
        var styles: [EditStyle]
        var pieces: [PlacedPiece]
        var removedObjectIDs: Set<Int>
        /// Glyphs of removed objects that lie outside the unit (must be kept).
        var preserved: [Glyph]
        var lineDelta: Int
        var writtenBounds: PageRect?
        var isNoOp: Bool
    }

    enum UnitPlanFailure: Error {
        case noText
        case uncovered([String])
    }

    /// Plans a unit edit.
    /// - `fontCovers(style, sample)`: whether the font chosen for `style` can draw
    ///   the characters in `sample`.
    /// - `measure(text, style, size)`: advance and ink right edge of `text`.
    func planUnit(page: FPDF_PAGE, objectIndices: [Int], unitBounds: PageRect, newText: String,
                  alignment: UnitAlignment, wrapsLines: Bool, sizeScale: Double, restyling: Bool,
                  fontCovers: (Int, EditStyle, String) -> Bool,
                  measure: (String, Int, Float) -> (advance: Double, inkRight: Double)) throws -> UnitPlan {
        var targets: [Int: (index: Int, object: FPDF_PAGEOBJECT)] = [:]
        for index in Set(objectIndices) where index >= 0 {
            guard let obj = FPDFPage_GetObject(page, Int32(index)), FPDFPageObj_GetType(obj) == FPDF_PAGEOBJ_TEXT else { continue }
            targets[ptrID(obj)] = (index, obj)
        }
        guard !targets.isEmpty else { throw UnitPlanFailure.noText }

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
            if let existing = styleIndexByKey[key] { styleOfObject[id] = existing; return existing }
            let name = readCString { buf, len in FPDFFont_GetBaseFontName(font, buf, len) }
            styles.append(EditStyle(font: font, size: size, r: r, g: g, b: b, a: a, renderMode: mode, baseName: name))
            styleIndexByKey[key] = styles.count - 1
            styleOfObject[id] = styles.count - 1
            return styles.count - 1
        }

        var allGlyphs: [Glyph] = []
        do {
            guard let textPage = FPDFText_LoadPage(page) else { throw UnitPlanFailure.noText }
            defer { FPDFText_ClosePage(textPage) }
            for i in 0..<Int(FPDFText_CountChars(textPage)) {
                let i32 = Int32(i)
                guard FPDFText_IsGenerated(textPage, i32) == 0, let obj = FPDFText_GetTextObject(textPage, i32),
                      targets[ptrID(obj)] != nil else { continue }
                let code = FPDFText_GetUnicode(textPage, i32)
                if code == 0 || code == 10 || code == 13 { continue }
                guard let s = style(of: obj) else { continue }
                var x: Double = 0, y: Double = 0
                FPDFText_GetCharOrigin(textPage, i32, &x, &y)
                var box = FS_RECTF()
                FPDFText_GetLooseCharBox(textPage, i32, &box)
                allGlyphs.append(Glyph(code: code, x: x, y: y, left: Double(box.left), right: Double(box.right), style: s, objectID: ptrID(obj)))
            }
        }
        let inside = allGlyphs.filter {
            $0.x >= unitBounds.minX - 1 && $0.x <= unitBounds.maxX + 1 && $0.y >= unitBounds.minY - 1 && $0.y <= unitBounds.maxY + 1
        }
        guard !inside.isEmpty else { throw UnitPlanFailure.noText }
        let maxSize = Double(inside.map { styles[$0.style].size }.max() ?? 12)
        let lines = buildLines(inside, styles: styles, maxSize: maxSize)
        let lineCount = lines.count

        // Flatten old lines into one stream separated by line-break spaces.
        var oldChars: [EditChar] = []
        var lineRanges: [Range<Int>] = []
        var oldDisplay: [Character] = []
        var charToUnit: [Int] = []
        for (li, line) in lines.enumerated() {
            if li > 0, let last = oldChars.last {
                oldChars.append(EditChar(display: " ", write: " ", style: last.style, yOffset: 0, kind: .space))
                oldDisplay.append(" ")
                charToUnit.append(oldChars.count - 1)
            }
            let start = oldDisplay.count
            for ch in line.chars {
                oldChars.append(ch)
                for c in ch.display { oldDisplay.append(c); charToUnit.append(oldChars.count - 1) }
            }
            lineRanges.append(start..<oldDisplay.count)
        }
        var unitStart = [Int](repeating: 0, count: oldChars.count)
        for (offset, unit) in charToUnit.enumerated().reversed() { unitStart[unit] = offset }

        let newDisplay = Array(newText)
        let oldCount = oldDisplay.count, newCount = newDisplay.count
        var p = 0
        while p < oldCount, p < newCount, oldDisplay[p] == newDisplay[p] { p += 1 }
        if p == oldCount, p == newCount, !restyling {
            return UnitPlan(styles: styles, pieces: [], removedObjectIDs: [], preserved: [], lineDelta: 0, writtenBounds: nil, isNoOp: true)
        }
        var s = 0
        while s < min(oldCount, newCount) - p, oldDisplay[oldCount - 1 - s] == newDisplay[newCount - 1 - s] { s += 1 }

        var newChars: [EditChar] = []
        func appendPlain(_ c: Character, style: Int, yOffset: Double, at index: Int) {
            let kind: EditChar.Kind = c == "\n" ? .lineBreak : (c == " " ? .space : .glyph)
            newChars.append(EditChar(display: String(c), write: String(c), style: style, yOffset: yOffset, kind: kind, newStart: index))
        }
        var i = 0
        while i < p {
            let u = charToUnit[i]
            let unit = oldChars[u]
            let end = unitStart[u] + unit.display.count
            if end <= p {
                var copy = unit; copy.newStart = i; newChars.append(copy); i = end
            } else {
                for k in i..<p { appendPlain(oldDisplay[k], style: unit.style, yOffset: unit.yOffset, at: k) }
                i = p
            }
        }
        let donor = oldChars[charToUnit[max(0, min(p, oldCount) - 1)]]
        for k in p..<(newCount - s) { appendPlain(newDisplay[k], style: donor.style, yOffset: donor.yOffset, at: k) }
        let suffixStartOld = oldCount - s
        var j = suffixStartOld
        while j < oldCount {
            let u = charToUnit[j]
            let unit = oldChars[u]
            let newIndex = newCount - (oldCount - j)
            if unitStart[u] >= suffixStartOld {
                var copy = unit; copy.newStart = newIndex; newChars.append(copy); j = unitStart[u] + unit.display.count
            } else {
                appendPlain(oldDisplay[j], style: unit.style, yOffset: unit.yOffset, at: newIndex); j += 1
            }
        }

        var keptPrefix = 0
        for li in 0..<(lineCount - 1) where lineRanges[li].upperBound + 1 <= p { keptPrefix = li + 1 }
        var keptSuffix = 0
        if lineCount > 1 {
            for li in stride(from: lineCount - 1, through: 1, by: -1) {
                if lineRanges[li].lowerBound - 1 >= suffixStartOld, li >= keptPrefix + 1 { keptSuffix += 1 } else { break }
            }
        }
        if restyling { keptPrefix = 0; keptSuffix = 0 }
        let firstChanged = min(keptPrefix, lineCount - 1)
        let lastChangedExclusive = max(firstChanged + 1, lineCount - keptSuffix)
        let newStart = firstChanged == 0 ? 0 : lineRanges[firstChanged].lowerBound
        let newEnd = lastChangedExclusive < lineCount ? newCount - (oldCount - (lineRanges[lastChangedExclusive].lowerBound - 1)) : newCount
        func trimmed(_ chars: [EditChar]) -> [EditChar] {
            var c = chars
            while c.first?.kind == .space { c.removeFirst() }
            while c.last?.kind == .space { c.removeLast() }
            return c
        }
        let changedSlice = trimmed(newChars.filter { $0.newStart >= newStart && $0.newStart < newEnd })
        let tailSlice = trimmed(newChars.filter { $0.newStart >= newStart })

        let rightEdge = unitBounds.maxX
        let bodyX = lineCount > 1 ? lines[1].x : lines[0].x
        let pitch: Double = {
            guard lineCount > 1 else { return 1.2 * maxSize }
            let diffs = zip(lines, lines.dropFirst()).map { $0.baseline - $1.baseline }.sorted()
            return diffs[diffs.count / 2]
        }() * sizeScale
        let spaceAdvance = measuredSpaceAdvance(lines: lines, size: maxSize) * sizeScale
        func writeSize(_ style: Int) -> Float { styles[style].size * Float(sizeScale) }

        enum Plan { case singleLine, wrap, noWrap }
        let rewrittenLines: Range<Int>
        let plan: Plan
        let content: [EditChar]
        if !wrapsLines {
            plan = .noWrap; rewrittenLines = firstChanged..<lastChangedExclusive; content = changedSlice
        } else if lastChangedExclusive - firstChanged == 1, !changedSlice.contains(where: { $0.kind == .lineBreak }), !changedSlice.isEmpty {
            plan = .singleLine; rewrittenLines = firstChanged..<(firstChanged + 1); content = changedSlice
        } else {
            plan = .wrap; rewrittenLines = firstChanged..<lineCount; content = tailSlice
        }

        func checkCoverage(_ chars: [EditChar]) -> [String] {
            var uncovered: [String] = []
            for styleIndex in Set(chars.filter { $0.kind == .glyph }.map(\.style)).sorted() {
                let sample = String(Set(chars.filter { $0.style == styleIndex && $0.kind == .glyph }.map(\.write)).sorted().joined())
                if !sample.isEmpty, !fontCovers(styleIndex, styles[styleIndex], sample) { uncovered.append(styles[styleIndex].baseName) }
            }
            return uncovered
        }
        let uncovered = checkCoverage(content)
        if !uncovered.isEmpty { throw UnitPlanFailure.uncovered(Array(Set(uncovered)).sorted()) }

        var advanceCache: [String: (advance: Double, inkRight: Double)] = [:]
        func measured(_ text: String, style: Int) -> (advance: Double, inkRight: Double) {
            let key = "\(style)|\(text)"
            if let c = advanceCache[key] { return c }
            let m = measure(text, style, writeSize(style))
            let r = (max(m.advance, 0), m.inkRight)
            advanceCache[key] = r
            return r
        }

        struct Piece { var text: String; var style: Int; var yOffset: Double; var advance: Double; var inkRight: Double }
        struct Word {
            var pieces: [Piece]; var spacesBefore: Int; var breakBefore: Bool
            var advance: Double { pieces.reduce(0) { $0 + $1.advance } }
            var inkWidth: Double {
                guard let last = pieces.last else { return 0 }
                return pieces.dropLast().reduce(0) { $0 + $1.advance } + last.inkRight
            }
        }
        func words(from chars: [EditChar]) -> [Word] {
            var result: [Word] = []
            var current: [EditChar] = []
            var pendingSpaces = 0, pendingBreak = false
            func flush() {
                guard !current.isEmpty else { return }
                var pieces: [Piece] = []
                for ch in current {
                    if var last = pieces.last, last.style == ch.style, last.yOffset == ch.yOffset {
                        last.text += ch.write; pieces[pieces.count - 1] = last
                    } else {
                        pieces.append(Piece(text: ch.write, style: ch.style, yOffset: ch.yOffset, advance: 0, inkRight: 0))
                    }
                }
                for k in pieces.indices {
                    let m = measured(pieces[k].text, style: pieces[k].style)
                    pieces[k].advance = m.advance; pieces[k].inkRight = m.inkRight
                }
                result.append(Word(pieces: pieces, spacesBefore: pendingSpaces, breakBefore: pendingBreak))
                current = []; pendingSpaces = 0; pendingBreak = false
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
        struct LaidLine { var words: [Word]; var width: Double; var gaps: Int }
        func lineWidth(_ ws: [Word]) -> (width: Double, gaps: Int) {
            var x = 0.0, ink = 0.0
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
                    if lineX + lineWidth(current + [w]).width > rightEdge + 0.5 {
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

        var laid: [LaidLine]
        var effectiveRewritten = rewrittenLines
        var effectivePlan = plan
        switch plan {
        case .singleLine:
            laid = layout(words(from: content), firstX: lines[firstChanged].x, otherX: bodyX, wrap: false)
            if lines[firstChanged].x + (laid.first?.width ?? 0) > rightEdge + 0.5 {
                effectivePlan = .wrap
                effectiveRewritten = firstChanged..<lineCount
                let more = checkCoverage(tailSlice)
                if !more.isEmpty { throw UnitPlanFailure.uncovered(Array(Set(more)).sorted()) }
                laid = layout(words(from: tailSlice), firstX: lines[firstChanged].x, otherX: bodyX, wrap: true)
            }
        case .wrap:
            laid = layout(words(from: content), firstX: lines[firstChanged].x, otherX: bodyX, wrap: true)
        case .noWrap:
            laid = layout(words(from: content), firstX: lines[firstChanged].x, otherX: lines[firstChanged].x, wrap: false)
        }

        var rewrittenGlyphIDs = Set<String>()
        for li in effectiveRewritten { for g in lines[li].glyphs { rewrittenGlyphIDs.insert(glyphKey(g)) } }
        let removedObjectIDs = Set(effectiveRewritten.flatMap { lines[$0].glyphs.map(\.objectID) })
        let preserved = allGlyphs.filter { removedObjectIDs.contains($0.objectID) && !rewrittenGlyphIDs.contains(glyphKey($0)) }

        let firstBaseline = lines[firstChanged].baseline
        let isLastLineOfUnit: (Int) -> Bool = { k in
            effectivePlan == .wrap ? k == laid.count - 1 : effectiveRewritten.upperBound == lineCount
        }
        var pieces: [PlacedPiece] = []
        var written: PageRect?
        for (k, line) in laid.enumerated() {
            let baseline = firstBaseline - Double(k) * pitch
            let lineStartX = k == 0 ? lines[firstChanged].x : bodyX
            var x: Double
            var gapExtra = 0.0
            switch alignment {
            case .left: x = lineStartX
            case .right:
                x = (effectivePlan == .noWrap ? lines[firstChanged].inkRight : rightEdge) - line.width
            case .center:
                let center = effectivePlan == .noWrap ? (lines[firstChanged].x + lines[firstChanged].inkRight) / 2 : (unitBounds.minX + unitBounds.maxX) / 2
                x = center - line.width / 2
            case .justify:
                x = lineStartX
                let available = rightEdge - lineStartX
                let slack = available - line.width
                if !isLastLineOfUnit(k), line.gaps > 0, slack > 0, slack < 0.3 * available { gapExtra = slack / Double(line.gaps) }
            }
            let lineLeft = x
            for (wi, word) in line.words.enumerated() {
                if wi > 0 { x += spaceAdvance * Double(max(1, word.spacesBefore)) + gapExtra }
                for piece in word.pieces {
                    pieces.append(PlacedPiece(text: piece.text, style: piece.style, x: x,
                                              baseline: baseline + piece.yOffset * sizeScale, size: writeSize(piece.style)))
                    x += piece.advance
                }
            }
            let lineRect = PageRect(minX: lineLeft, minY: baseline - 0.25 * maxSize * sizeScale,
                                    maxX: lineLeft + line.width + gapExtra * Double(line.gaps), maxY: baseline + 0.8 * maxSize * sizeScale)
            written = written.map {
                PageRect(minX: min($0.minX, lineRect.minX), minY: min($0.minY, lineRect.minY),
                         maxX: max($0.maxX, lineRect.maxX), maxY: max($0.maxY, lineRect.maxY))
            } ?? lineRect
        }
        let newLineCount: Int
        switch effectivePlan {
        case .wrap: newLineCount = firstChanged + laid.count
        case .singleLine: newLineCount = lineCount
        case .noWrap: newLineCount = lineCount - effectiveRewritten.count + laid.count
        }
        return UnitPlan(styles: styles, pieces: pieces, removedObjectIDs: removedObjectIDs, preserved: preserved,
                        lineDelta: newLineCount - lineCount, writtenBounds: written, isNoOp: false)
    }
}
