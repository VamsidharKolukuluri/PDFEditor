import CPDFium
import Foundation
import PDFSyntax

/// Point-level editing of vector paths: read a path's grab points in page
/// space, move some of them, and write the construction operators back —
/// nothing else in the file changes. This is what makes a table's rules
/// individually draggable (column/row resize) and arbitrary shapes reshapeable.
extension PDFiumDocument {

    public struct PathPoint: Sendable, Equatable {
        public var index: Int
        public var x: Double
        public var y: Double
        public var isControl: Bool
        public init(index: Int, x: Double, y: Double, isControl: Bool) {
            self.index = index; self.x = x; self.y = y; self.isControl = isControl
        }
    }

    /// The editable points of a path object, in page space (points, y up).
    /// Nil when the object isn't a plain path the splicer can rewrite.
    public func pathPoints(originalData: Data, pageIndex: Int, objectIndex: Int) throws -> [PathPoint]? {
        guard let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard objectIndex < ctx.walker.objects.count else { return nil }
        let object = ctx.walker.objects[objectIndex]
        guard object.kind == .path, !object.clipped,
              let geometry = PathGeometry.parse(ctx.operations[object.startOperationIndex..<object.operationIndex]) else { return nil }
        return geometry.points.enumerated().map { i, p in
            let page = object.ctm.apply(x: p.x, y: p.y)
            return PathPoint(index: i, x: page.x, y: page.y, isControl: p.role == .control)
        }
    }

    /// Moves points of one or more path objects. `moves` maps object index →
    /// (point index → new page-space position).
    public func splicingPathPoints(originalData: Data, pageIndex: Int, moves: [Int: [Int: (x: Double, y: Double)]]) throws -> ObjectSpliceOutcome? {
        guard !moves.isEmpty, let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(ctx.walker.objects, page: page) else { return declinePath() }

        var edits: [(range: Range<Int>, text: String)] = []
        var expected: [Int: PageRect] = [:]
        for (objectIndex, pointMoves) in moves {
            guard objectIndex < ctx.walker.objects.count else { return declinePath() }
            let object = ctx.walker.objects[objectIndex]
            guard object.kind == .path, !object.clipped, let inverse = object.ctm.inverted,
                  let geometry = PathGeometry.parse(ctx.operations[object.startOperationIndex..<object.operationIndex]) else { return declinePath() }
            // Page → user space for the new positions.
            var userMoves: [Int: (x: Double, y: Double)] = [:]
            for (i, target) in pointMoves {
                let u = inverse.apply(x: target.x, y: target.y)
                userMoves[i] = (u.x, u.y)
            }
            let edited = geometry.moving(userMoves)
            let start = ctx.operations[object.startOperationIndex].range.lowerBound
            let end = ctx.operations[object.operationIndex].range.lowerBound
            edits.append((start..<end, edited.operatorText))
            if let b = edited.bounds {
                let corners = [(b.minX, b.minY), (b.maxX, b.minY), (b.minX, b.maxY), (b.maxX, b.maxY)].map { object.ctm.apply(x: $0.0, y: $0.1) }
                expected[objectIndex] = PageRect(minX: corners.map(\.x).min()!, minY: corners.map(\.y).min()!,
                                                 maxX: corners.map(\.x).max()!, maxY: corners.map(\.y).max()!)
            }
        }
        guard let updated = try ctx.applying(edits) else { return declinePath() }

        // Verify: edited paths land where the points say (± stroke), nothing else moved.
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declinePath() }
        defer { FPDF_ClosePage(newPage) }
        let count = Int(FPDFPage_CountObjects(page))
        guard Int(FPDFPage_CountObjects(newPage)) == count else { return declinePath() }
        var newBounds: [PageRect] = []
        for i in 0..<count {
            guard let old = FPDFPage_GetObject(page, Int32(i)), let new = FPDFPage_GetObject(newPage, Int32(i)) else { return declinePath() }
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(new, &l, &b, &r, &t)
            let got = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))
            if let want = expected[i] {
                var w: Float = 0
                FPDFPageObj_GetStrokeWidth(new, &w)
                guard Self.close(got, want, tolerance: Double(w) + 1.0) else {
                    Self.lastSpliceDecline = "PathSplice verify: object \(i) bounds \(got) vs \(want)"
                    return nil
                }
                newBounds.append(got)
            } else {
                var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
                FPDFPageObj_GetBounds(old, &ol, &ob, &or, &ot)
                guard Self.close(got, PageRect(minX: Double(ol), minY: Double(ob), maxX: Double(or), maxY: Double(ot)), tolerance: 0.05) else {
                    return declinePath()
                }
            }
        }
        return ObjectSpliceOutcome(data: updated, newBounds: newBounds)
    }

    public enum PathEdit: Sendable, Equatable {
        case remove(point: Int)
        /// New vertex after `point`, at page-space (x, y).
        case insert(afterPoint: Int, x: Double, y: Double)
    }

    /// Adds or removes a vertex of a path object.
    public func splicingPathEdit(originalData: Data, pageIndex: Int, objectIndex: Int, edit: PathEdit) throws -> ObjectSpliceOutcome? {
        guard let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(ctx.walker.objects, page: page), objectIndex < ctx.walker.objects.count else { return declinePath() }
        let object = ctx.walker.objects[objectIndex]
        guard object.kind == .path, !object.clipped, let inverse = object.ctm.inverted,
              let geometry = PathGeometry.parse(ctx.operations[object.startOperationIndex..<object.operationIndex]) else { return declinePath() }
        let edited: PathGeometry?
        switch edit {
        case .remove(let point): edited = geometry.removing(point)
        case .insert(let after, let x, let y):
            let u = inverse.apply(x: x, y: y)
            edited = geometry.inserting(after: after, x: u.x, y: u.y)
        }
        guard let edited else { return declinePath() }
        let start = ctx.operations[object.startOperationIndex].range.lowerBound
        let end = ctx.operations[object.operationIndex].range.lowerBound
        guard let updated = try ctx.applying([(start..<end, edited.operatorText)]) else { return declinePath() }
        // Verify: same object count, other objects unchanged, this one still a path.
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declinePath() }
        defer { FPDF_ClosePage(newPage) }
        let count = Int(FPDFPage_CountObjects(page))
        guard Int(FPDFPage_CountObjects(newPage)) == count else { return declinePath() }
        var bounds: PageRect?
        for i in 0..<count {
            guard let old = FPDFPage_GetObject(page, Int32(i)), let new = FPDFPage_GetObject(newPage, Int32(i)) else { return declinePath() }
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(new, &l, &b, &r, &t)
            let got = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))
            if i == objectIndex {
                guard FPDFPageObj_GetType(new) == FPDF_PAGEOBJ_PATH else { return declinePath() }
                bounds = got
            } else {
                var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
                FPDFPageObj_GetBounds(old, &ol, &ob, &or, &ot)
                guard Self.close(got, PageRect(minX: Double(ol), minY: Double(ob), maxX: Double(or), maxY: Double(ot)), tolerance: 0.05) else { return declinePath() }
            }
        }
        return ObjectSpliceOutcome(data: updated, newBounds: bounds.map { [$0] } ?? [])
    }

    /// Moves every point of the given paths that lies on a vertical (`x`) or
    /// horizontal (`y`) line — a table rule — by `delta`. Returns nil when no
    /// point is on the line.
    public func splicingRule(originalData: Data, pageIndex: Int, objectIndices: [Int], vertical: Bool,
                             at position: Double, delta: Double, tolerance: Double = 0.75) throws -> ObjectSpliceOutcome? {
        var moves: [Int: [Int: (x: Double, y: Double)]] = [:]
        for index in objectIndices {
            guard let points = try pathPoints(originalData: originalData, pageIndex: pageIndex, objectIndex: index) else { continue }
            for p in points where abs((vertical ? p.x : p.y) - position) <= tolerance {
                moves[index, default: [:]][p.index] = vertical ? (p.x + delta, p.y) : (p.x, p.y + delta)
            }
        }
        guard !moves.isEmpty else { return nil }
        return try splicingPathPoints(originalData: originalData, pageIndex: pageIndex, moves: moves)
    }

    private func declinePath(_ line: Int = #line) -> ObjectSpliceOutcome? {
        Self.lastSpliceDecline = "PathSplice.swift:\(line)"
        return nil
    }
}

// MARK: - Shared parsing for the splicers

/// Everything the splicers need about a page's content: the file, the page, the
/// concatenated content bytes with their owning streams, the operations and
/// the walker's object list.
struct SpliceContext {
    let file: PDFFile
    let page: PDFFile.Page
    let bytes: [UInt8]
    let spans: [(ref: ObjectRef, range: Range<Int>, data: Data)]
    let operations: [ContentOperation]
    let walker: ContentWalker

    /// Applies byte-range edits (in concatenated coordinates) to their streams
    /// and returns the incremental update, or nil if an edit spans streams.
    func applying(_ edits: [(range: Range<Int>, text: String)]) throws -> Data? {
        var modified: [Int: [UInt8]] = [:]
        for edit in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            guard let spanIndex = spans.firstIndex(where: { $0.range.lowerBound <= edit.range.lowerBound && edit.range.upperBound <= $0.range.upperBound }) else { return nil }
            var data = modified[spanIndex] ?? [UInt8](spans[spanIndex].data)
            let lo = edit.range.lowerBound - spans[spanIndex].range.lowerBound
            let hi = edit.range.upperBound - spans[spanIndex].range.lowerBound
            data.replaceSubrange(lo..<hi, with: Array(edit.text.utf8))
            modified[spanIndex] = data
        }
        var update = try IncrementalUpdate(file: file)
        for (spanIndex, data) in modified {
            var dict = (try file.fetch(spans[spanIndex].ref)).dictValue ?? [:]
            dict["Filter"] = .name("FlateDecode")
            dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
            update.replace(spans[spanIndex].ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(data))))
        }
        return update.data()
    }
}

extension PDFiumDocument {
    /// Parses a page for splicing; nil for encrypted files or unmodelled content.
    func spliceContext(originalData: Data, pageIndex: Int) throws -> SpliceContext? {
        let file = try PDFFile(data: originalData, password: openPassword)
        let pages = try file.pages()
        guard pageIndex < pages.count else { return nil }
        let pdfPage = pages[pageIndex]
        let streams = try file.contentStreams(of: pdfPage)
        guard !streams.isEmpty else { return nil }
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
        guard walker.problems.isEmpty else { return nil }
        return SpliceContext(file: file, page: pdfPage, bytes: bytes, spans: spans, operations: operations, walker: walker)
    }
}
