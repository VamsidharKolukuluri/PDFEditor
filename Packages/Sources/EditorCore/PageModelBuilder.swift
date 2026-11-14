import Foundation
import PDFiumKit

/// Reconstructs editable units from a page's raw characters and objects.
///
/// The PDF has no notion of paragraph / heading / table cell, and PDFium's own
/// grouping lumps a whole table row together, so this rebuilds the structure per
/// the brief: line segments (split on column gaps) → runs → paragraphs → units.
public enum PageModelBuilder {

    public static func build(from raw: RawPageData) -> PageModel {
        let pageRotated = raw.isRotated
        let rules = raw.paths.flatMap(\.horizontalRules)

        let segments = buildSegments(chars: raw.chars, pageRotation: raw.rotation)
        let units = buildUnits(
            segments: segments, rules: rules,
            pageWidth: raw.width, pageRotated: pageRotated
        )

        let shapes = buildShapes(paths: raw.paths)
        let images = raw.images.enumerated().map { (i, img) in
            DetectedImage(
                id: i,
                bounds: EdgeRect(minX: img.left, minY: img.bottom, maxX: img.right, maxY: img.top),
                pixelWidth: img.pixelWidth, pixelHeight: img.pixelHeight, objectIndex: img.objectIndex
            )
        }
        let annotations = raw.annotations.enumerated().map { (i, a) in
            DetectedAnnotation(
                id: i, subtype: a.subtype,
                bounds: EdgeRect(minX: a.left, minY: a.bottom, maxX: a.right, maxY: a.top)
            )
        }

        let forms = raw.forms.enumerated().map { (i, f) in
            DetectedForm(id: i, bounds: EdgeRect(minX: f.left, minY: f.bottom, maxX: f.right, maxY: f.top), objectIndex: f.objectIndex)
        }
        var model = PageModel(
            index: raw.index, width: raw.width, height: raw.height, rotation: raw.rotation,
            units: units, images: images, shapes: shapes, annotations: annotations, rules: rules, forms: forms
        )
        if raw.rotation != 0 {
            // Extraction is in the page's user space; the app shows the page as
            // PDFium renders it (rotated). Report every box in that displayed
            // space so hit-testing and Arrange line up. Text is read-only on
            // these pages — see the note by `isUprightOnScreen` for why the
            // obvious relaxation doesn't work.
            let space = PageSpace(rotation: raw.rotation, displayWidth: raw.width, displayHeight: raw.height)
            func map(_ r: EdgeRect) -> EdgeRect {
                let d = space.toDisplay(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
                return EdgeRect(minX: d.minX, minY: d.minY, maxX: d.maxX, maxY: d.maxY)
            }
            model.units = model.units.map { unit in
                var u = unit
                u.bounds = map(unit.bounds)
                u.lines = unit.lines.map { line in var l = line; l.bounds = map(line.bounds); return l }
                u.editable = false
                u.notEditableReason = u.notEditableReason
                    ?? String(localized: "Text on a rotated page can’t be edited yet. It can be moved, restyled or deleted.")
                return u
            }
            model.images = model.images.map { var i = $0; i.bounds = map($0.bounds); return i }
            model.forms = model.forms.map { var f = $0; f.bounds = map($0.bounds); return f }
            model.annotations = model.annotations.map { var a = $0; a.bounds = map($0.bounds); return a }
            model.shapes = model.shapes.map { shape in
                var sh = shape
                sh.bounds = map(shape.bounds)
                sh.parts = shape.parts.map { var p = $0; p.bounds = map($0.bounds); return p }
                return sh
            }
            model.rules = []
        }
        return model
    }

    // MARK: - Segments

    /// Internal view of a segment during construction.
    struct WorkSegment {
        var runs: [Run]
        var baselineY: Double
        var bounds: EdgeRect
        var fontSize: Double
        var hasRotatedGlyph: Bool
        var sharesBaseline: Bool   // another segment on the same line (table row)
    }

    static func buildSegments(chars: [RawChar], pageRotation: Int = 0) -> [WorkSegment] {
        // Visible glyphs only; generated chars are break hints, not glyphs.
        let visible = chars.filter { !$0.isGenerated && !$0.isInvisible && !$0.text.isEmpty }
        guard !visible.isEmpty else { return [] }

        // Cluster into lines by baseline (chars sorted top-to-bottom).
        let sorted = visible.sorted { $0.originY > $1.originY }
        var lines: [[RawChar]] = []
        var lineBaseline: [Double] = []
        for ch in sorted {
            let tol = max(2.0, 0.45 * max(ch.fontSize, 1))
            if let last = lineBaseline.last, abs(last - ch.originY) <= tol {
                lines[lines.count - 1].append(ch)
            } else {
                lines.append([ch])
                lineBaseline.append(ch.originY)
            }
        }

        var segments: [WorkSegment] = []
        for line in lines {
            let ordered = line.sorted { $0.originX < $1.originX }
            var lineSegments = splitLineIntoSegments(ordered, pageRotation: pageRotation)
            // Glyphs sit on the page left to right whatever the script, so a
            // right-to-left line comes out of that sort backwards. Put its runs
            // back into reading order, which is the order a person typed them
            // and the only order worth showing in an editor or handing to a
            // shaper. Runs keep their own geometry; only the sequence changes.
            for i in lineSegments.indices where isRightToLeft(lineSegments[i].runs) {
                lineSegments[i].runs = logicalOrder(of: lineSegments[i].runs)
            }
            let sharesBaseline = lineSegments.count > 1
            for var seg in lineSegments {
                seg.sharesBaseline = sharesBaseline
                segments.append(seg)
            }
        }
        return segments
    }

    /// Splits a baseline's characters into segments on large horizontal gaps
    /// (table columns), then builds runs and trims trailing spaces.
    /// Whether a glyph drawn at `angle` in page space reads left to right once
    /// the page's own rotation has been applied.
    ///
    /// This is the right question to ask of a sheet scanned sideways and set
    /// upright by a `/Rotate`: its text reads normally on screen. It is not yet
    /// what decides whether text can be edited, because the splicers lay out
    /// along the page's x axis and cannot write a line that runs at an angle —
    /// so text that looks editable would fail at the last step. The two cases
    /// are opposites: text that splices cleanly is the text that shows up
    /// sideways, and text that reads normally is the text drawn at an angle.
    static func isUprightOnScreen(angle: Double, pageRotation: Int) -> Bool {
        let degrees = angle * 180 / .pi - Double(pageRotation) * 90
        let normalized = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        return normalized < 0.01 || normalized > 359.99
    }

    private static func splitLineIntoSegments(_ chars: [RawChar], pageRotation: Int) -> [WorkSegment] {
        var groups: [[RawChar]] = []
        var current: [RawChar] = []
        var lastNonSpaceRight: Double?

        for ch in chars {
            let isSpace = ch.unicode == 32 || ch.text == " "
            if let prevRight = lastNonSpaceRight, !isSpace {
                let gap = ch.left - prevRight
                let size = max(ch.fontSize, 1)
                if gap > 0.9 * size {
                    groups.append(current)
                    current = []
                }
            }
            current.append(ch)
            if !isSpace { lastNonSpaceRight = ch.right }
        }
        if !current.isEmpty { groups.append(current) }

        return groups.compactMap { makeSegment(insertingWordBreaks(trimSpaces($0)), pageRotation: pageRotation) }
    }

    private static func trimSpaces(_ chars: [RawChar]) -> [RawChar] {
        var result = chars
        while let last = result.last, last.unicode == 32 || last.text == " " { result.removeLast() }
        while let first = result.first, first.unicode == 32 || first.text == " " { result.removeFirst() }
        return result
    }

    /// Spaces are often not glyphs: PDFium infers them (generated chars) and many
    /// producers — and our own edits — position words individually. Insert a word
    /// break wherever two visible glyphs are separated by a word-sized gap (more
    /// than 0.15 × size) with no space glyph between them. The edit engine uses the
    /// same rule, so model text and engine text always agree.
    private static func insertingWordBreaks(_ chars: [RawChar]) -> [RawChar] {
        var result: [RawChar] = []
        result.reserveCapacity(chars.count)
        for ch in chars {
            let isSpace = ch.unicode == 32 || ch.text == " "
            if !isSpace, let prev = result.last, prev.unicode != 32, prev.text != " ",
               ch.left - prev.right > 0.15 * max(ch.fontSize, 1) {
                var space = prev
                space.text = " "
                space.unicode = 32
                space.left = prev.right
                space.right = ch.left
                result.append(space)
            }
            result.append(ch)
        }
        return result
    }

    private static func makeSegment(_ chars: [RawChar], pageRotation: Int) -> WorkSegment? {
        guard !chars.isEmpty else { return nil }

        // Dominant baseline and size from non-space glyphs.
        let body = chars.filter { $0.unicode != 32 && $0.text != " " }
        let baseline = mode(body.map { ($0.originY * 10).rounded() / 10 }) ?? chars[0].originY
        let fontSize = mode(body.map { ($0.fontSize * 10).rounded() / 10 }) ?? chars[0].fontSize

        var runs: [Run] = []
        var runChars: [RawChar] = []

        func flush() {
            guard !runChars.isEmpty else { return }
            let boxes = runChars.map { EdgeRect(minX: $0.left, minY: $0.bottom, maxX: $0.right, maxY: $0.top) }
            let bounds = EdgeRect.bounding(boxes)!
            let runBaseline = mode(runChars.filter { $0.unicode != 32 }.map { $0.originY }) ?? baseline
            let first = runChars[0]
            runs.append(Run(
                text: runChars.map(\.text).joined(),
                fontName: first.fontName, fontSize: first.fontSize,
                color: first.fill, fontWeight: first.fontWeight,
                italic: first.italicAngle != 0 || (first.fontFlags & 0x40) != 0,
                isEmbedded: first.isEmbedded, fontID: first.fontID,
                textObjectIndex: first.textObjectIndex,
                objectIndices: Array(Set(runChars.map(\.textObjectIndex))).sorted(),
                baselineOffset: runBaseline - baseline,
                minX: bounds.minX, maxX: bounds.maxX
            ))
            runChars = []
        }

        for ch in chars {
            if let prev = runChars.last, !sameStyle(prev, ch) {
                flush()
            }
            runChars.append(ch)
        }
        flush()

        guard !runs.isEmpty else { return nil }
        let allBoxes = chars.map { EdgeRect(minX: $0.left, minY: $0.bottom, maxX: $0.right, maxY: $0.top) }
        // What matters is how the text sits on the screen, not in the page's
        // own coordinates. A sheet scanned sideways has every glyph turned and
        // a /Rotate that turns it back; the reader sees ordinary upright text,
        // and so should the editor.
        let hasRotated = chars.contains { !isUprightOnScreen(angle: $0.angle, pageRotation: pageRotation) }
        return WorkSegment(
            runs: runs, baselineY: baseline, bounds: EdgeRect.bounding(allBoxes)!,
            fontSize: fontSize, hasRotatedGlyph: hasRotated, sharesBaseline: false
        )
    }

    private static func sameStyle(_ a: RawChar, _ b: RawChar) -> Bool {
        a.fontID == b.fontID
            && abs(a.fontSize - b.fontSize) < 0.1
            && a.fill == b.fill
            && a.fontName == b.fontName
    }

    // MARK: - Units (paragraphs)

    static func buildUnits(segments: [WorkSegment], rules: [HorizontalRule], pageWidth: Double, pageRotated: Bool) -> [TextUnit] {
        guard !segments.isEmpty else { return [] }
        // Process top-to-bottom.
        let order = segments.indices.sorted {
            if abs(segments[$0].baselineY - segments[$1].baselineY) > 0.5 {
                return segments[$0].baselineY > segments[$1].baselineY
            }
            return segments[$0].bounds.minX < segments[$1].bounds.minX
        }

        var paragraphs: [[Int]] = []   // each: segment indices, top-to-bottom

        for idx in order {
            let s = segments[idx]
            var bestPara = -1
            var bestGap = Double.greatestFiniteMagnitude

            for (pi, para) in paragraphs.enumerated() {
                let lastIdx = para.last!
                let last = segments[lastIdx]
                guard last.baselineY > s.baselineY else { continue }
                let gap = last.baselineY - s.baselineY
                guard gap <= 3 * s.fontSize else { continue }
                guard last.bounds.overlapsHorizontally(s.bounds) else { continue }
                guard canJoin(last: last, para: para, segments: segments, s: s, rules: rules) else { continue }
                if gap < bestGap { bestGap = gap; bestPara = pi }
            }

            if bestPara >= 0 {
                paragraphs[bestPara].append(idx)
            } else {
                paragraphs.append([idx])
            }
        }

        let medianSize = median(segments.map(\.fontSize)) ?? 12
        var units: [TextUnit] = []
        for (uid, para) in paragraphs.enumerated() {
            let segs = para.map { segments[$0] }
            let lines = segs.map { LineSegment(runs: $0.runs, baselineY: $0.baselineY, bounds: $0.bounds, fontSize: $0.fontSize) }
            let bounds = EdgeRect.bounding(lines.map(\.bounds))!
            let alignment = detectAlignment(segs: segs, pageWidth: pageWidth)
            let kind = classify(segs: segs, medianSize: medianSize, alignment: alignment)

            var editable = true
            var reason: String?
            if pageRotated {
                editable = false
                reason = "Text on a rotated page can’t be edited yet. It can be moved, restyled or deleted."
            } else if segs.contains(where: { $0.hasRotatedGlyph }) {
                editable = false; reason = "Rotated text can’t be edited yet."
            }
            // Right-to-left and Indic text is reordered and shaped between the
            // characters and the glyphs on the page, so it is edited through a
            // shaper: the text is reshaped and redrawn, never patched. A
            // paragraph is rebroken into lines by CoreText, which knows where
            // each language allows a break.
            var shapedScript: String? = nil
            if editable, let script = complexScript(in: lines) { shapedScript = script }

            // A character the engine couldn't attribute to an object comes back
            // as -1; it is not an object anyone can edit, so it never counts.
            let objectIndices = Set(segs.flatMap { $0.runs.flatMap(\.objectIndices) }).filter { $0 >= 0 }
            let primaryObjectIndex = objectIndices.count == 1 ? objectIndices.first : nil

            units.append(TextUnit(
                id: uid, kind: kind, lines: lines, alignment: alignment,
                bounds: bounds, editable: editable, notEditableReason: reason,
                primaryObjectIndex: primaryObjectIndex, shapedScript: shapedScript
            ))
        }
        return units
    }

    private static func canJoin(last: WorkSegment, para: [Int], segments: [WorkSegment], s: WorkSegment, rules: [HorizontalRule]) -> Bool {
        let size = s.fontSize
        let gap = last.baselineY - s.baselineY

        // Baseline gap window.
        guard gap >= 0.85 * size, gap <= 1.75 * size else { return false }

        // Pitch consistency when the paragraph already has >= 2 lines.
        if para.count >= 2 {
            let prevPitch = segments[para[para.count - 2]].baselineY - last.baselineY
            if abs(prevPitch - gap) > 0.25 * size { return false }
        }

        // Font size similarity (within 12%).
        guard abs(last.fontSize - size) <= 0.12 * max(last.fontSize, size) else { return false }

        // Alignment of the two lines.
        let leftOK: Bool = {
            let indentAllowance = para.count == 1 ? 4 * size : 0.5 * size
            return abs(last.bounds.minX - s.bounds.minX) <= max(0.5 * size, indentAllowance)
        }()
        let centerOK = abs(last.bounds.midX - s.bounds.midX) <= 0.5 * size
        let rightOK = abs(last.bounds.maxX - s.bounds.maxX) <= 0.5 * size
        guard leftOK || centerOK || rightOK else { return false }

        // No horizontal rule between them overlapping S horizontally. Only
        // something a reader would see as a line counts: a page can be full of
        // box edges that happen to be horizontal and separate nothing.
        let yLow = min(last.baselineY, s.baselineY)
        let yHigh = max(last.baselineY, s.baselineY)
        for rule in rules where rule.y > yLow && rule.y < yHigh && rule.looksLikeASeparator {
            if rule.x1 >= s.bounds.minX && rule.x0 <= s.bounds.maxX { return false }
        }
        return true
    }

    private static func detectAlignment(segs: [WorkSegment], pageWidth: Double) -> TextAlignment {
        let size = segs.map(\.fontSize).max() ?? 12
        if segs.count == 1 {
            let center = segs[0].bounds.midX
            return abs(center - pageWidth / 2) <= 1.5 ? .center : .left
        }
        let lefts = segs.map { $0.bounds.minX }
        let rights = segs.map { $0.bounds.maxX }
        let centers = segs.map { $0.bounds.midX }
        let leftAligned = (lefts.max()! - lefts.min()!) <= 0.5 * size
        let rightAligned = (rights.max()! - rights.min()!) <= 0.5 * size
        let centerAligned = (centers.max()! - centers.min()!) <= 0.5 * size

        if leftAligned && segs.count >= 3 {
            let nonLast = rights.dropLast()
            if let mn = nonLast.min(), let mx = nonLast.max(), (mx - mn) <= 1.0 {
                return .justify
            }
        }
        if leftAligned { return .left }
        if rightAligned { return .right }
        if centerAligned { return .center }
        return .left
    }

    private static func classify(segs: [WorkSegment], medianSize: Double, alignment: TextAlignment) -> UnitKind {
        if segs.count > 1 { return .paragraph }
        let s = segs[0]
        if s.sharesBaseline { return .tableCell }
        if s.fontSize >= 1.2 * medianSize || (alignment == .center && s.fontSize > medianSize) {
            return .heading
        }
        return .line
    }

    // MARK: - Shapes

    static func buildShapes(paths: [RawPath]) -> [DetectedShape] {
        guard !paths.isEmpty else { return [] }
        let rects = paths.map { EdgeRect(minX: $0.left, minY: $0.bottom, maxX: $0.right, maxY: $0.top) }

        // Union-find: merge touching paths into one shape (table rules → one shape).
        var parent = Array(paths.indices)
        func find(_ x: Int) -> Int { var r = x; while parent[r] != r { parent[r] = parent[parent[r]]; r = parent[r] }; return r }
        func union(_ a: Int, _ b: Int) { parent[find(a)] = find(b) }

        let slop = 2.0
        for i in paths.indices {
            for j in (i + 1)..<paths.count {
                if rects[i].touches(rects[j], slop: slop) { union(i, j) }
            }
        }

        var groups: [Int: [Int]] = [:]
        for i in paths.indices { groups[find(i), default: []].append(i) }

        var shapes: [DetectedShape] = []
        var id = 0
        for (_, members) in groups.sorted(by: { $0.key < $1.key }) {
            let bounds = EdgeRect.bounding(members.map { rects[$0] })!
            let hasStroke = members.contains { paths[$0].hasStroke }
            let hasFill = members.contains { paths[$0].hasFill }
            let parts = members.sorted().map { m in
                ShapePart(objectIndex: paths[m].objectIndex, bounds: rects[m], hasStroke: paths[m].hasStroke, hasFill: paths[m].hasFill,
                          lineWidth: paths[m].lineWidth, fillColor: paths[m].fillColor, strokeColor: paths[m].strokeColor)
            }
            shapes.append(DetectedShape(id: id, bounds: bounds, hasStroke: hasStroke, hasFill: hasFill, parts: parts))
            id += 1
        }
        return shapes
    }

    /// Whether a line reads right to left: more of its directional characters
    /// are Arabic or Hebrew than are Latin. Neutrals — digits, punctuation,
    /// spaces — don't vote.
    static func isRightToLeft(_ runs: [Run]) -> Bool {
        var rtl = 0, ltr = 0
        for run in runs {
            for scalar in run.text.unicodeScalars {
                if isRightToLeftScalar(scalar.value) { rtl += 1 }
                else if (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
                            || (0x00C0...0x024F).contains(scalar.value) { ltr += 1 }
            }
        }
        return rtl > ltr
    }

    static func isRightToLeftScalar(_ value: UInt32) -> Bool {
        switch value {
        case 0x0590...0x05FF, 0x0600...0x06FF, 0x0700...0x074F, 0x0750...0x077F,
             0x0780...0x07BF, 0x07C0...0x07FF, 0x08A0...0x08FF,
             0xFB1D...0xFB4F, 0xFB50...0xFDFF, 0xFE70...0xFEFF: return true
        default: return false
        }
    }

    /// Turns a right-to-left line's runs from the order they are drawn in into
    /// the order they are read in. Runs of each direction are found in the
    /// visual sequence, the sequence of runs is reversed, and the text inside a
    /// right-to-left run is reversed with it. A left-to-right stretch — a brand
    /// name, a version number — keeps its own direction, as it should.
    static func logicalOrder(of runs: [Run]) -> [Run] {
        var groups: [(rtl: Bool, runs: [Run])] = []
        for run in runs {
            let rtl = isRightToLeft([run]) || run.text.unicodeScalars.allSatisfy { !isStrong($0.value) }
            if var last = groups.last, last.rtl == rtl {
                last.runs.append(run); groups[groups.count - 1] = last
            } else {
                groups.append((rtl, [run]))
            }
        }
        // Trailing neutrals belong with the text before them, not after.
        return groups.reversed().flatMap { group -> [Run] in
            guard group.rtl else { return group.runs }
            return group.runs.reversed().map { run in
                var reversed = run
                reversed.text = String(run.text.reversed())
                return reversed
            }
        }
    }

    /// Whether a character has a direction of its own, rather than taking one
    /// from its neighbours the way digits and punctuation do.
    static func isStrong(_ value: UInt32) -> Bool {
        if isRightToLeftScalar(value) { return true }
        return (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value) || (0x00C0...0x02AF).contains(value)
            || (0x0370...0x058F).contains(value) || (0x0900...0x1FFF).contains(value)
    }

    /// The name of a script in `lines` that needs shaping or reordering, if any.
    static func complexScript(in lines: [LineSegment]) -> String? {
        for line in lines {
            if let script = complexScript(inText: line.text) { return script }
        }
        return nil
    }

    /// The same question asked of a plain string — what someone has just typed,
    /// which decides how it has to be written even if the line it replaces was
    /// in a script that needed no shaping at all.
    public static func complexScript(inText text: String) -> String? {
        do {
            for scalar in text.unicodeScalars {
                switch scalar.value {
                case 0x0590...0x05FF, 0xFB1D...0xFB4F: return String(localized: "Hebrew")
                case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
                    return String(localized: "Arabic")
                case 0x0700...0x074F: return String(localized: "Syriac")
                case 0x0780...0x07BF: return String(localized: "Thaana")
                case 0x07C0...0x07FF: return String(localized: "NKo")
                case 0x0900...0x097F: return String(localized: "Devanagari")
                case 0x0980...0x09FF: return String(localized: "Bengali")
                case 0x0A00...0x0A7F: return String(localized: "Gurmukhi")
                case 0x0A80...0x0AFF: return String(localized: "Gujarati")
                case 0x0B00...0x0B7F: return String(localized: "Odia")
                case 0x0B80...0x0BFF: return String(localized: "Tamil")
                case 0x0C00...0x0C7F: return String(localized: "Telugu")
                case 0x0C80...0x0CFF: return String(localized: "Kannada")
                case 0x0D00...0x0D7F: return String(localized: "Malayalam")
                case 0x0D80...0x0DFF: return String(localized: "Sinhala")
                case 0x0E00...0x0E7F: return String(localized: "Thai")
                case 0x0E80...0x0EFF: return String(localized: "Lao")
                case 0x0F00...0x0FFF: return String(localized: "Tibetan")
                case 0x1780...0x17FF: return String(localized: "Khmer")
                case 0x1000...0x109F: return String(localized: "Myanmar")
                default: continue
                }
            }
        }
        return nil
    }

    // MARK: - Small statistics helpers

    private static func mode<T: Hashable>(_ values: [T]) -> T? {
        guard !values.isEmpty else { return nil }
        var counts: [T: Int] = [:]
        for v in values { counts[v, default: 0] += 1 }
        return counts.max { $0.value < $1.value }?.key
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        let m = s.count / 2
        return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
    }
}
