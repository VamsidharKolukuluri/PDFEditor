import CPDFium
import Foundation
import PDFSyntax

/// Lossless edits of non-text page objects — vector paths, images (XObject and
/// inline), forms and shadings: move/resize (any affine transform), delete, and
/// for paths fill/stroke colour and line width. Each edit wraps the object's own
/// operators in `q … Q` with the extra state, or removes them, and is appended as
/// an incremental update verified against PDFium's view of the result.
extension PDFiumDocument {

    public struct ObjectRestyle: Sendable, Equatable {
        public var fill: RawColor?
        public var stroke: RawColor?
        public var lineWidth: Double?
        public init(fill: RawColor? = nil, stroke: RawColor? = nil, lineWidth: Double? = nil) {
            self.fill = fill; self.stroke = stroke; self.lineWidth = lineWidth
        }
        public var isEmpty: Bool { fill == nil && stroke == nil && lineWidth == nil }
    }

    public struct ObjectSpliceOutcome: Sendable {
        public let data: Data
        /// Page-space bounds of the edited objects afterwards (empty for delete).
        public let newBounds: [PageRect]
        /// Fonts available on the page afterwards (new or reused), for the caller's registry.
        public var fonts: [EmbeddedFontRecord] = []
    }

    /// Transforms (page space, applied to the objects' current placement), restyles
    /// or deletes the given objects. Text objects are moved/scaled by re-emitting
    /// them (see `splicingUnit(transform:)`); this entry point handles everything
    /// else and returns nil when the page or objects fall outside what it models.
    public func splicingObjects(originalData: Data, pageIndex: Int, objectIndices: [Int],
                                transform: Matrix? = nil, restyle: ObjectRestyle = ObjectRestyle(),
                                delete: Bool = false) throws -> ObjectSpliceOutcome? {
        guard !objectIndices.isEmpty, transform != nil || !restyle.isEmpty || delete else { return declineObjects() }
        let file = try PDFFile(data: originalData, password: openPassword)
        let pages = try file.pages()
        guard pageIndex < pages.count else { return declineObjects() }
        let pdfPage = pages[pageIndex]
        let streams = try file.contentStreams(of: pdfPage)
        guard !streams.isEmpty else { return declineObjects() }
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
        guard walker.problems.isEmpty else { return declineObjects() }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(walker.objects, page: page) else { return declineObjects() }

        // A translucent restyle colour needs an ExtGState resource (one for all edits).
        var update = try IncrementalUpdate(file: file)
        var alphaName: String?
        let alpha = min(restyle.fill?.a ?? 1, restyle.stroke?.a ?? 1)
        if alpha < 0.999 {
            let ref = update.add(Self.alphaState(alpha))
            alphaName = addResources(fonts: [], xobjects: [], extGStates: [ref], page: pdfPage, file: file, update: &update).extGStates.first
        }
        // Original bounds (for verification) and per-object edits.
        var edits: [(range: Range<Int>, text: String)] = []
        var expected: [(index: Int, bounds: PageRect?)] = []
        let targets = Set(objectIndices).sorted()
        for index in targets {
            guard index < walker.objects.count, let obj = FPDFPage_GetObject(page, Int32(index)) else { return declineObjects() }
            let object = walker.objects[index]
            guard object.kind != .text else { return declineObjects() } // text goes through the unit splicer
            // A shading's extent is its clip: moving the gradient alone can't move it.
            if object.kind == .shading, transform != nil { return declineObjects() }
            let startOp = operations[object.startOperationIndex], endOp = operations[object.operationIndex]
            let range = startOp.range.lowerBound..<endOp.range.upperBound
            // A path that also clips: after our `Q` the clip must be set again,
            // untransformed, so everything that follows is clipped as before.
            let clipAgain: String = {
                guard object.clipped, let w = object.clipOperator else { return "" }
                // The clip operator sits between construction and painting; keep construction only.
                let construction = String(decoding: bytes[startOp.range.lowerBound..<endOp.range.lowerBound], as: UTF8.self)
                    .replacingOccurrences(of: " W* ", with: " ").replacingOccurrences(of: " W ", with: " ")
                return " " + construction + " \(w) n"
            }()
            guard spans.contains(where: { $0.range.lowerBound <= range.lowerBound && range.upperBound <= $0.range.upperBound }) else { return declineObjects() }

            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(obj, &l, &b, &r, &t)
            let before = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))

            if delete {
                edits.append((range, clipAgain.trimmingCharacters(in: .whitespaces)))
                expected.append((index, nil))
                continue
            }
            var prefix = "q "
            if let transform {
                // Page-space T becomes user-space M with M × CTM = CTM × T.
                guard let inverse = object.ctm.inverted else { return declineObjects() }
                let m = object.ctm.concatenated(transform).concatenated(inverse)
                prefix += "\(m.pdfOperands) cm "
            }
            var painting = String(decoding: bytes[endOp.range], as: UTF8.self)
            if let alphaName, object.kind == .path, !restyle.isEmpty { prefix += "/\(alphaName) gs " }
            if object.kind == .path, !restyle.isEmpty {
                if let f = restyle.fill {
                    prefix += "\(Serializer.formatReal(f.r)) \(Serializer.formatReal(f.g)) \(Serializer.formatReal(f.b)) rg "
                    painting = Self.paintingOperator(painting, addFill: true)
                }
                if let s = restyle.stroke {
                    prefix += "\(Serializer.formatReal(s.r)) \(Serializer.formatReal(s.g)) \(Serializer.formatReal(s.b)) RG "
                    painting = Self.paintingOperator(painting, addStroke: true)
                }
                if let w = restyle.lineWidth {
                    // Line width is in user space: undo the CTM's scale.
                    prefix += "\(Serializer.formatReal(w / max(object.ctm.xScale, 1e-9))) w "
                }
            } else if !restyle.isEmpty {
                return declineObjects() // colour/width only mean something for paths
            }
            let body = String(decoding: bytes[startOp.range.lowerBound..<endOp.range.lowerBound], as: UTF8.self)
            edits.append((range, prefix + body + painting + " Q" + clipAgain))
            expected.append((index, transform.map { Self.transformed(before, by: $0) } ?? before))
        }

        // Apply edits per owning stream, highest offset first.
        var modified: [Int: [UInt8]] = [:]
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            guard let spanIndex = spans.firstIndex(where: { $0.range.lowerBound <= edit.range.lowerBound && edit.range.upperBound <= $0.range.upperBound }) else { return declineObjects() }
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

        // Verify against a fresh parse.
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declineObjects() }
        defer { FPDF_ClosePage(newPage) }
        let oldCount = Int(FPDFPage_CountObjects(page)), newCount = Int(FPDFPage_CountObjects(newPage))
        guard newCount == oldCount - (delete ? targets.count : 0) else { return declineObjects() }
        var newBounds: [PageRect] = []
        var shift = 0
        let targetSet = Set(targets)
        for i in 0..<oldCount {
            guard let old = FPDFPage_GetObject(page, Int32(i)) else { return declineObjects() }
            if delete, targetSet.contains(i) { shift += 1; continue }
            guard let new = FPDFPage_GetObject(newPage, Int32(i - shift)) else { return declineObjects() }
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(new, &l, &b, &r, &t)
            let got = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))
            if let want = expected.first(where: { $0.index == i })?.bounds {
                // Bounds include the stroke, so allow slack for width changes.
                let slack = 1.0 + (restyle.lineWidth ?? 0) + (restyle.stroke != nil ? 1.0 : 0)
                guard Self.close(got, want, tolerance: slack) else {
                    Self.lastSpliceDecline = "ObjectSplice verify: object \(i) bounds \(got) vs expected \(want)"
                    return nil
                }
                newBounds.append(got)
            } else {
                var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
                FPDFPageObj_GetBounds(old, &ol, &ob, &or, &ot)
                let was = PageRect(minX: Double(ol), minY: Double(ob), maxX: Double(or), maxY: Double(ot))
                guard Self.close(got, was, tolerance: 0.05), FPDFPageObj_GetType(old) == FPDFPageObj_GetType(new) else { return declineObjects() }
            }
        }
        return ObjectSpliceOutcome(data: updated, newBounds: newBounds)
    }

    // MARK: - Helpers

    /// Number of page objects on a page (for tests and diagnostics).
    public func pageObjectCount(at index: Int) -> Int {
        guard let page = FPDF_LoadPage(rawHandle, Int32(index)) else { return 0 }
        defer { FPDF_ClosePage(page) }
        return Int(FPDFPage_CountObjects(page))
    }

    private func declineObjects(_ line: Int = #line) -> ObjectSpliceOutcome? {
        Self.lastSpliceDecline = "ObjectSplice.swift:\(line)"
        return nil
    }

    nonisolated static func transformed(_ r: PageRect, by t: Matrix) -> PageRect {
        let corners = [(r.minX, r.minY), (r.maxX, r.minY), (r.minX, r.maxY), (r.maxX, r.maxY)].map { t.apply(x: $0.0, y: $0.1) }
        return PageRect(minX: corners.map(\.x).min()!, minY: corners.map(\.y).min()!,
                        maxX: corners.map(\.x).max()!, maxY: corners.map(\.y).max()!)
    }

    nonisolated static func close(_ a: PageRect, _ b: PageRect, tolerance: Double) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.maxX - b.maxX) <= tolerance && abs(a.maxY - b.maxY) <= tolerance
    }

    /// Adjusts a path-painting operator so it also fills / strokes.
    nonisolated static func paintingOperator(_ op: String, addFill: Bool = false, addStroke: Bool = false) -> String {
        var name = op.trimmingCharacters(in: .whitespaces)
        if addFill {
            switch name {
            case "S": name = "B"
            case "s": name = "b"
            case "n": name = "f"
            default: break
            }
        }
        if addStroke {
            switch name {
            case "f", "F": name = "B"
            case "f*": name = "B*"
            case "n": name = "S"
            default: break
            }
        }
        return name
    }

    /// Translation + scale about an anchor, in page space: the common
    /// move/resize gesture.
    nonisolated public static func transform(moving dx: Double, _ dy: Double, scalingX sx: Double = 1, _ sy: Double = 1,
                                 about anchor: (x: Double, y: Double) = (0, 0)) -> Matrix {
        Matrix(a: sx, b: 0, c: 0, d: sy, e: anchor.x - sx * anchor.x + dx, f: anchor.y - sy * anchor.y + dy)
    }
}
