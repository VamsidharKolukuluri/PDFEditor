import CoreGraphics
import CPDFium
import Foundation
import ImageIO
import PDFSyntax
import UniformTypeIdentifiers

/// Adding new content — text, rectangles, lines, images — as an incremental
/// update: a self-contained `q … Q` block appended to the page's last content
/// stream (so it paints on top), plus the font or image resources it needs.
extension PDFiumDocument {

    public enum NewObject: Sendable {
        /// Text drawn with an embedded font package (built for the text).
        case text(String, x: Double, baseline: Double, size: Double, color: RawColor, font: EmbeddedFontPackage)
        case rectangle(PageRect, fill: RawColor?, stroke: RawColor?, lineWidth: Double)
        case line(x0: Double, y0: Double, x1: Double, y1: Double, stroke: RawColor, lineWidth: Double)
        /// An image file (JPEG passes through; anything else is re-encoded as RGB + alpha mask).
        case image(Data, rect: PageRect)
    }

    public func splicingInsert(originalData: Data, pageIndex: Int, object: NewObject, existingFonts: [EmbeddedFontRecord] = []) throws -> ObjectSpliceOutcome? {
        guard let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(ctx.walker.objects, page: page) else { return declineInsert() }

        var update = try IncrementalUpdate(file: ctx.file)
        var block = "\nq "
        // Content streams can end with a non-identity CTM; draw in page space regardless.
        let ctm = ctx.walker.finalCTM
        if !ctm.isIdentity {
            guard let inverse = ctm.inverted else { return declineInsert() }
            block += "\(inverse.pdfOperands) cm "
        }
        var fontRefs: [ObjectRef] = [], xobjectRefs: [ObjectRef] = []
        var reusedFontName: String?
        var fontRecords: [EmbeddedFontRecord] = []
        let expected: PageRect
        func rgb(_ c: RawColor, stroke: Bool) -> String {
            "\(Serializer.formatReal(c.r)) \(Serializer.formatReal(c.g)) \(Serializer.formatReal(c.b)) \(stroke ? "RG" : "rg") "
        }
        switch object {
        case .text(let text, let x, let baseline, let size, let color, let font):
            var gidFor: [UInt32: UInt16] = [:]
            for (gid, scalars) in font.unicode { for u in scalars where gidFor[u] == nil { gidFor[u] = gid } }
            var gids: [UInt16] = []
            var advance = 0.0
            for u in text.unicodeScalars {
                guard let g = Self.packageGlyphs(for: u.value, gidFor: gidFor) else { return declineInsert() }
                gids += g
                advance += g.reduce(0.0) { $0 + Double(font.widths[$1] ?? 1000) / 1000 * size }
            }
            let needed = Set(font.widths.keys)
            let fonts = ctx.file.resolve(ctx.page.resources["Font"] ?? .null).dictValue ?? [:]
            if let existing = existingFonts.first(where: { $0.postScriptName == font.postScriptName && needed.isSubset(of: $0.glyphs) && fonts[$0.resourceName] != nil }) {
                reusedFontName = existing.resourceName
                fontRecords.append(existing)
            } else {
                fontRefs.append(PDFFontWriter.addFont(font, to: &update, tag: PDFFontWriter.subsetTag(for: font.program)))
            }
            block += rgb(color, stroke: false) + "BT /%FONT0% \(Serializer.formatReal(size)) Tf 1 0 0 1 \(Serializer.formatReal(x)) \(Serializer.formatReal(baseline)) Tm <"
                + EmbeddedFontPackage.codes(for: gids).map { String(format: "%02X", $0) }.joined() + "> Tj ET "
            expected = PageRect(minX: x, minY: baseline + Double(font.descent) / 1000 * size, maxX: x + advance, maxY: baseline + Double(font.ascent) / 1000 * size)
        case .rectangle(let r, let fill, let stroke, let lineWidth):
            if let fill { block += rgb(fill, stroke: false) }
            if let stroke { block += rgb(stroke, stroke: true) + "\(Serializer.formatReal(lineWidth)) w " }
            block += "\(Serializer.formatReal(r.minX)) \(Serializer.formatReal(r.minY)) \(Serializer.formatReal(r.width)) \(Serializer.formatReal(r.height)) re "
            block += (fill != nil && stroke != nil) ? "B " : (fill != nil ? "f " : "S ")
            expected = r
        case .line(let x0, let y0, let x1, let y1, let stroke, let lineWidth):
            block += rgb(stroke, stroke: true) + "\(Serializer.formatReal(lineWidth)) w \(Serializer.formatReal(x0)) \(Serializer.formatReal(y0)) m \(Serializer.formatReal(x1)) \(Serializer.formatReal(y1)) l S "
            expected = PageRect(minX: min(x0, x1), minY: min(y0, y1), maxX: max(x0, x1), maxY: max(y0, y1))
        case .image(let data, let r):
            guard let ref = Self.addImageXObject(data, to: &update) else { return declineInsert() }
            xobjectRefs.append(ref)
            block += "\(Serializer.formatReal(r.width)) 0 0 \(Serializer.formatReal(r.height)) \(Serializer.formatReal(r.minX)) \(Serializer.formatReal(r.minY)) cm /%XOBJ0% Do "
            expected = r
        }
        block += "Q\n"

        // Resources, then substitute the names we were given.
        let names = addResources(fonts: fontRefs, xobjects: xobjectRefs, page: ctx.page, file: ctx.file, update: &update)
        if let reusedFontName { block = block.replacingOccurrences(of: "%FONT0%", with: reusedFontName) }
        for (i, name) in names.fonts.enumerated() { block = block.replacingOccurrences(of: "%FONT\(i)%", with: name) }
        if case .text(_, _, _, _, _, let font) = object, reusedFontName == nil, let name = names.fonts.first {
            fontRecords.append(EmbeddedFontRecord(postScriptName: font.postScriptName, resourceName: name, glyphs: Set(font.widths.keys)))
        }
        for (i, name) in names.xobjects.enumerated() { block = block.replacingOccurrences(of: "%XOBJ\(i)%", with: name) }

        // Append to the last stream.
        guard let last = ctx.spans.last else { return declineInsert() }
        var streamBytes = [UInt8](last.data)
        streamBytes.append(contentsOf: Array(block.utf8))
        var dict = (try ctx.file.fetch(last.ref)).dictValue ?? [:]
        dict["Filter"] = .name("FlateDecode")
        dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
        update.replace(last.ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(streamBytes))))
        let updated = update.data()

        // Verify: one more object, at the expected place; nothing else moved.
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declineInsert() }
        defer { FPDF_ClosePage(newPage) }
        let count = Int(FPDFPage_CountObjects(page))
        guard Int(FPDFPage_CountObjects(newPage)) == count + 1, let added = FPDFPage_GetObject(newPage, Int32(count)) else { return declineInsert() }
        for i in 0..<count {
            guard let old = FPDFPage_GetObject(page, Int32(i)), let new = FPDFPage_GetObject(newPage, Int32(i)) else { return declineInsert() }
            var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
            FPDFPageObj_GetBounds(old, &ol, &ob, &or, &ot)
            var nl: Float = 0, nb: Float = 0, nr: Float = 0, nt: Float = 0
            FPDFPageObj_GetBounds(new, &nl, &nb, &nr, &nt)
            guard Self.close(PageRect(minX: Double(ol), minY: Double(ob), maxX: Double(or), maxY: Double(ot)),
                             PageRect(minX: Double(nl), minY: Double(nb), maxX: Double(nr), maxY: Double(nt)), tolerance: 0.05) else { return declineInsert() }
        }
        var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
        FPDFPageObj_GetBounds(added, &l, &b, &r, &t)
        let got = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))
        let slack: Double = switch object {
        case .text(_, _, _, let size, _, _): size * 0.5
        case .rectangle(_, _, _, let w): w + 1
        case .line(_, _, _, _, _, let w): w + 1
        case .image: 1
        }
        guard Self.close(got, expected, tolerance: slack) else {
            Self.lastSpliceDecline = "ObjectInsert verify: bounds \(got) vs expected \(expected)"
            return nil
        }
        return ObjectSpliceOutcome(data: updated, newBounds: [got], fonts: fontRecords)
    }

    /// Copies non-text objects, offset by `dx, dy` (page space), as new content on
    /// top: each object's own operators run again under `q M cm … Q`.
    public func splicingDuplicate(originalData: Data, pageIndex: Int, objectIndices: [Int], dx: Double, dy: Double) throws -> ObjectSpliceOutcome? {
        guard !objectIndices.isEmpty, let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(ctx.walker.objects, page: page) else { return declineInsert() }
        guard let finalInverse = ctx.walker.finalCTM.inverted else { return declineInsert() }
        let shift = Matrix(a: 1, b: 0, c: 0, d: 1, e: dx, f: dy)
        var block = "\n"
        var expected: [PageRect] = []
        for index in objectIndices.sorted() {
            guard index < ctx.walker.objects.count, let obj = FPDFPage_GetObject(page, Int32(index)) else { return declineInsert() }
            let object = ctx.walker.objects[index]
            guard object.kind != .text, object.kind != .shading, !object.clipped else { return declineInsert() }
            let startOp = ctx.operations[object.startOperationIndex], endOp = ctx.operations[object.operationIndex]
            // Run the copy under the object's own CTM, shifted, from the stream's final state.
            let m = object.ctm.concatenated(shift).concatenated(finalInverse)
            let body = String(decoding: ctx.bytes[startOp.range.lowerBound..<endOp.range.upperBound], as: UTF8.self)
            // Colour / state operators the original relied on: copy the ones in force for it.
            var state = ""
            if let text = object.text { for i in text.fillColorOperations { state += String(decoding: ctx.bytes[ctx.operations[i].range], as: UTF8.self) + " " } }
            block += "q \(m.pdfOperands) cm \(state)\(body) Q\n"
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(obj, &l, &b, &r, &t)
            expected.append(Self.transformed(PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t)), by: shift))
        }
        guard let last = ctx.spans.last else { return declineInsert() }
        var streamBytes = [UInt8](last.data)
        streamBytes.append(contentsOf: Array(block.utf8))
        var update = try IncrementalUpdate(file: ctx.file)
        var dict = (try ctx.file.fetch(last.ref)).dictValue ?? [:]
        dict["Filter"] = .name("FlateDecode")
        dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
        update.replace(last.ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(streamBytes))))
        let updated = update.data()
        // Verify: count grew by the number of copies, originals unchanged, copies where expected.
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declineInsert() }
        defer { FPDF_ClosePage(newPage) }
        let count = Int(FPDFPage_CountObjects(page))
        guard Int(FPDFPage_CountObjects(newPage)) == count + expected.count else { return declineInsert() }
        for i in 0..<count {
            guard let old = FPDFPage_GetObject(page, Int32(i)), let new = FPDFPage_GetObject(newPage, Int32(i)) else { return declineInsert() }
            var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
            FPDFPageObj_GetBounds(old, &ol, &ob, &or, &ot)
            var nl: Float = 0, nb: Float = 0, nr: Float = 0, nt: Float = 0
            FPDFPageObj_GetBounds(new, &nl, &nb, &nr, &nt)
            guard Self.close(PageRect(minX: Double(ol), minY: Double(ob), maxX: Double(or), maxY: Double(ot)),
                             PageRect(minX: Double(nl), minY: Double(nb), maxX: Double(nr), maxY: Double(nt)), tolerance: 0.05) else { return declineInsert() }
        }
        var newBounds: [PageRect] = []
        for (k, want) in expected.enumerated() {
            guard let copy = FPDFPage_GetObject(newPage, Int32(count + k)) else { return declineInsert() }
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(copy, &l, &b, &r, &t)
            let got = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))
            guard Self.close(got, want, tolerance: 1.0) else {
                Self.lastSpliceDecline = "duplicate verify: copy \(k) bounds \(got) vs \(want)"
                return nil
            }
            newBounds.append(got)
        }
        return ObjectSpliceOutcome(data: updated, newBounds: newBounds)
    }

    /// Moves objects to the front (painted last) or the back (painted first).
    /// The object's own operators are re-run at the new position under the CTM
    /// and colour state they had, and removed from where they were.
    public func splicingZOrder(originalData: Data, pageIndex: Int, objectIndices: [Int], toFront: Bool) throws -> ObjectSpliceOutcome? {
        guard !objectIndices.isEmpty, let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(ctx.walker.objects, page: page) else { return declineInsert() }
        let targets = Set(objectIndices).sorted()

        // Where the re-run copy goes: the end of the last stream, or the start of
        // the first. Both inherit the identity CTM at that point only if we undo
        // the stream's accumulated transform, so wrap each in its own q … Q.
        var block = "\n"
        var moved: [(index: Int, bounds: PageRect)] = []
        for index in targets {
            guard index < ctx.walker.objects.count, let obj = FPDFPage_GetObject(page, Int32(index)) else { return declineInsert() }
            let object = ctx.walker.objects[index]
            guard object.kind != .text, object.kind != .shading, !object.clipped else { return declineInsert() }
            let startOp = ctx.operations[object.startOperationIndex], endOp = ctx.operations[object.operationIndex]
            // At the start of a stream the CTM is identity; at the end it is the
            // walker's final CTM. Either way, re-establish the object's own CTM.
            let base = toFront ? ctx.walker.finalCTM : Matrix.identity
            guard let inverse = base.inverted else { return declineInsert() }
            let m = object.ctm.concatenated(inverse)
            let body = String(decoding: ctx.bytes[startOp.range.lowerBound..<endOp.range.upperBound], as: UTF8.self)
            var state = ""
            if let text = object.text { for i in text.fillColorOperations { state += String(decoding: ctx.bytes[ctx.operations[i].range], as: UTF8.self) + " " } }
            block += "q \(m.pdfOperands) cm \(state)\(body) Q\n"
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(obj, &l, &b, &r, &t)
            moved.append((index, PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))))
        }

        // Remove the originals, then add the copy at the new end of the z-order.
        var edits: [(range: Range<Int>, text: String)] = []
        for index in targets {
            let object = ctx.walker.objects[index]
            let range = ctx.operations[object.startOperationIndex].range.lowerBound..<ctx.operations[object.operationIndex].range.upperBound
            edits.append((range, ""))
        }
        guard let span = toFront ? ctx.spans.last : ctx.spans.first else { return declineInsert() }
        let anchor = toFront ? span.range.upperBound : span.range.lowerBound
        edits.append((anchor..<anchor, block))
        guard let updated = try ctx.applying(edits) else { return declineInsert() }

        // Verify: same number of objects, the moved ones at the new end with the
        // same bounds, and everything else where it was.
        let reloaded = try PDFiumDocument(data: updated, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declineInsert() }
        defer { FPDF_ClosePage(newPage) }
        let count = Int(FPDFPage_CountObjects(page))
        guard Int(FPDFPage_CountObjects(newPage)) == count else { return declineInsert() }
        var newBounds: [PageRect] = []
        for (offset, item) in moved.enumerated() {
            let newIndex = toFront ? count - moved.count + offset : offset
            guard let object = FPDFPage_GetObject(newPage, Int32(newIndex)) else { return declineInsert() }
            var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
            FPDFPageObj_GetBounds(object, &l, &b, &r, &t)
            let got = PageRect(minX: Double(l), minY: Double(b), maxX: Double(r), maxY: Double(t))
            guard Self.close(got, item.bounds, tolerance: 1.0) else {
                Self.lastSpliceDecline = "z-order verify: object at \(newIndex) is \(got), expected \(item.bounds)"
                return nil
            }
            newBounds.append(got)
        }
        return ObjectSpliceOutcome(data: updated, newBounds: newBounds)
    }

    /// Swaps the image behind an Image XObject `Do` for a new file. The object
    /// keeps its placement; a new XObject is written and the operator renamed.
    public func splicingReplaceImage(originalData: Data, pageIndex: Int, objectIndex: Int, imageData: Data) throws -> ObjectSpliceOutcome? {
        guard let ctx = try spliceContext(originalData: originalData, pageIndex: pageIndex) else { return nil }
        guard let page = FPDF_LoadPage(rawHandle, Int32(pageIndex)) else { throw PDFiumError.pageLoadFailed }
        defer { FPDF_ClosePage(page) }
        guard objectsMatchPDFium(ctx.walker.objects, page: page), objectIndex < ctx.walker.objects.count else { return declineInsert() }
        let object = ctx.walker.objects[objectIndex]
        let op = ctx.operations[object.operationIndex]
        guard object.kind == .image, op.name == "Do" else { return declineInsert() } // inline images aren't replaced
        var update = try IncrementalUpdate(file: ctx.file)
        guard let ref = Self.addImageXObject(imageData, to: &update) else { return declineInsert() }
        let names = addResources(fonts: [], xobjects: [ref], page: ctx.page, file: ctx.file, update: &update)
        guard let name = names.xobjects.first,
              let span = ctx.spans.first(where: { $0.range.lowerBound <= op.range.lowerBound && op.range.upperBound <= $0.range.upperBound }) else { return declineInsert() }
        var streamBytes = [UInt8](span.data)
        let lo = op.range.lowerBound - span.range.lowerBound, hi = op.range.upperBound - span.range.lowerBound
        streamBytes.replaceSubrange(lo..<hi, with: Array("/\(name) Do".utf8))
        var dict = (try ctx.file.fetch(span.ref)).dictValue ?? [:]
        dict["Filter"] = .name("FlateDecode")
        dict["DecodeParms"] = nil; dict["DP"] = nil; dict["F"] = nil; dict["Length"] = nil
        update.replace(span.ref, with: .stream(dict: dict, data: Filters.flateEncode(Data(streamBytes))))
        let result = update.data()
        // Verify: same object list, same bounds for everything (the image keeps its frame).
        let reloaded = try PDFiumDocument(data: result, password: openPassword)
        defer { reloaded.close() }
        guard let newPage = FPDF_LoadPage(reloaded.rawHandle, Int32(pageIndex)) else { return declineInsert() }
        defer { FPDF_ClosePage(newPage) }
        let count = Int(FPDFPage_CountObjects(page))
        guard Int(FPDFPage_CountObjects(newPage)) == count else { return declineInsert() }
        var bounds: PageRect?
        for i in 0..<count {
            guard let old = FPDFPage_GetObject(page, Int32(i)), let new = FPDFPage_GetObject(newPage, Int32(i)) else { return declineInsert() }
            var ol: Float = 0, ob: Float = 0, or: Float = 0, ot: Float = 0
            FPDFPageObj_GetBounds(old, &ol, &ob, &or, &ot)
            var nl: Float = 0, nb: Float = 0, nr: Float = 0, nt: Float = 0
            FPDFPageObj_GetBounds(new, &nl, &nb, &nr, &nt)
            let got = PageRect(minX: Double(nl), minY: Double(nb), maxX: Double(nr), maxY: Double(nt))
            guard Self.close(PageRect(minX: Double(ol), minY: Double(ob), maxX: Double(or), maxY: Double(ot)), got, tolerance: 0.05) else { return declineInsert() }
            if i == objectIndex { bounds = got }
        }
        return ObjectSpliceOutcome(data: result, newBounds: bounds.map { [$0] } ?? [])
    }

    // MARK: - Resources

    /// Registers fonts, XObjects and ExtGStates on the page in one go; returns their names.
    func addResources(fonts: [ObjectRef], xobjects: [ObjectRef], extGStates: [ObjectRef] = [], page: PDFFile.Page, file: PDFFile,
                      update: inout IncrementalUpdate) -> (fonts: [String], xobjects: [String], extGStates: [String]) {
        guard !fonts.isEmpty || !xobjects.isEmpty || !extGStates.isEmpty else { return ([], [], []) }
        var resources = page.resources
        var fontNames: [String] = [], xobjectNames: [String] = [], gsNames: [String] = []
        if !extGStates.isEmpty {
            var dict = file.resolve(resources["ExtGState"] ?? .null).dictValue ?? [:]
            var n = 1
            for ref in extGStates {
                while dict["PDFEdGS\(n)"] != nil { n += 1 }
                dict["PDFEdGS\(n)"] = .reference(ref); gsNames.append("PDFEdGS\(n)"); n += 1
            }
            resources["ExtGState"] = .dictionary(dict)
        }
        if !fonts.isEmpty {
            var dict = file.resolve(resources["Font"] ?? .null).dictValue ?? [:]
            var n = 1
            for ref in fonts {
                while dict["PDFEdF\(n)"] != nil { n += 1 }
                dict["PDFEdF\(n)"] = .reference(ref); fontNames.append("PDFEdF\(n)"); n += 1
            }
            resources["Font"] = .dictionary(dict)
        }
        if !xobjects.isEmpty {
            var dict = file.resolve(resources["XObject"] ?? .null).dictValue ?? [:]
            var n = 1
            for ref in xobjects {
                while dict["PDFEdIm\(n)"] != nil { n += 1 }
                dict["PDFEdIm\(n)"] = .reference(ref); xobjectNames.append("PDFEdIm\(n)"); n += 1
            }
            resources["XObject"] = .dictionary(dict)
        }
        if case .reference(let resRef)? = page.dict["Resources"], case .dictionary = file.resolve(.reference(resRef)) {
            update.replace(resRef, with: .dictionary(resources))
        } else {
            var pageDict = page.dict
            pageDict["Resources"] = .dictionary(resources)
            update.replace(page.ref, with: .dictionary(pageDict))
        }
        return (fontNames, xobjectNames, gsNames)
    }

    /// An ExtGState setting fill and stroke alpha.
    nonisolated static func alphaState(_ alpha: Double) -> PDFObject {
        .dictionary(["Type": .name("ExtGState"), "ca": .real(alpha), "CA": .real(alpha)])
    }

    /// Writes an image file as an Image XObject. JPEG (RGB/Gray) is embedded as
    /// is with DCTDecode; everything else is decoded and stored as Flate RGB,
    /// with an SMask when it has transparency.
    nonisolated static func addImageXObject(_ data: Data, to update: inout IncrementalUpdate) -> ObjectRef? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let width = image.width, height = image.height
        let type = CGImageSourceGetType(source) as String?
        let isJPEG = type == UTType.jpeg.identifier
        let components = image.colorSpace?.numberOfComponents ?? 3
        if isJPEG, components == 3 || components == 1, image.alphaInfo == .none || image.alphaInfo == .noneSkipLast || image.alphaInfo == .noneSkipFirst {
            return update.add(.stream(dict: [
                "Type": .name("XObject"), "Subtype": .name("Image"),
                "Width": .integer(width), "Height": .integer(height),
                "ColorSpace": .name(components == 1 ? "DeviceGray" : "DeviceRGB"),
                "BitsPerComponent": .integer(8), "Filter": .name("DCTDecode"),
            ], data: data))
        }
        // Decode to RGBA.
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var rgb = [UInt8](); rgb.reserveCapacity(width * height * 3)
        var alpha = [UInt8](); alpha.reserveCapacity(width * height)
        var hasAlpha = false
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = rgba[i + 3]
            // Un-premultiply so colours under the mask stay true.
            if a > 0, a < 255 {
                rgb += [UInt8(min(255, Int(rgba[i]) * 255 / Int(a))), UInt8(min(255, Int(rgba[i + 1]) * 255 / Int(a))), UInt8(min(255, Int(rgba[i + 2]) * 255 / Int(a)))]
            } else {
                rgb += [rgba[i], rgba[i + 1], rgba[i + 2]]
            }
            alpha.append(a)
            if a < 255 { hasAlpha = true }
        }
        var dict: [String: PDFObject] = [
            "Type": .name("XObject"), "Subtype": .name("Image"),
            "Width": .integer(width), "Height": .integer(height),
            "ColorSpace": .name("DeviceRGB"), "BitsPerComponent": .integer(8), "Filter": .name("FlateDecode"),
        ]
        if hasAlpha {
            let mask = update.add(.stream(dict: [
                "Type": .name("XObject"), "Subtype": .name("Image"),
                "Width": .integer(width), "Height": .integer(height),
                "ColorSpace": .name("DeviceGray"), "BitsPerComponent": .integer(8), "Filter": .name("FlateDecode"),
            ], data: Filters.flateEncode(Data(alpha))))
            dict["SMask"] = .reference(mask)
        }
        return update.add(.stream(dict: dict, data: Filters.flateEncode(Data(rgb))))
    }

    private func declineInsert(_ line: Int = #line) -> ObjectSpliceOutcome? {
        Self.lastSpliceDecline = "ObjectInsert.swift:\(line)"
        return nil
    }
}
