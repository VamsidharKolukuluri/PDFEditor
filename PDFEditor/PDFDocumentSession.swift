import CoreGraphics
import EditorCore
import FontMatch
import Foundation
import os
import Observation
import PDFSyntax
import PDFiumKit
import SwiftUI

/// Bridges the SwiftUI UI to the `@PDFiumActor` engine for one open document.
///
/// Holds the engine `PDFiumDocument` (which is `Sendable` because it is isolated
/// to `PDFiumActor`) and exposes main-actor state the views observe. All PDFium
/// work hops onto the actor via `PDFiumActor.run`.
@MainActor
@Observable
final class PDFDocumentSession {
    enum State: Equatable {
        case empty
        case needsPassword(wrongAttempt: Bool)
        case ready
        case failed(String)
    }

    private(set) var state: State = .empty
    private(set) var pageCount: Int = 0
    /// Increments each time the document is (re)opened, so the canvas can drop its
    /// render caches after an edit, undo or revert.
    private(set) var revision: Int = 0
    /// Page sizes in PDF points, index-aligned to pages.
    private(set) var pageSizes: [PointSize] = []
    private(set) var hasSignatures: Bool = false
    private(set) var isEncrypted: Bool = false

    private var engineDoc: PDFiumDocument?
    private var modelCache: [Int: PageModel] = [:]
    /// The bytes the engine document was opened from (for the splicers).
    private(set) var currentData: Data?
    /// Fonts this editor has written into each page (page index → records), so
    /// repeated edits reuse a subset instead of embedding another copy. Reset
    /// when a different document is opened.
    private var embeddedFonts: [Int: [EmbeddedFontRecord]] = [:]

    private func remember(_ fonts: [EmbeddedFontRecord], page: Int) {
        guard !fonts.isEmpty else { return }
        var list = embeddedFonts[page] ?? []
        for f in fonts where !list.contains(f) { list.append(f) }
        embeddedFonts[page] = list
    }

    /// Opens (or re-opens) the document from raw bytes, optionally with a password.
    func open(data: Data, password: String?) async {
        guard !data.isEmpty else {
            state = .empty
            return
        }
        // A different file (not an update of this one) starts a fresh font registry.
        if let old = currentData, !data.starts(with: old.prefix(min(4096, old.count))) { embeddedFonts = [:] }
        closeEngineDoc()
        do {
            let result = try await PDFiumActor.run { () -> (PDFiumDocument, Int, [PointSize], Bool, Bool) in
                let doc = try PDFiumDocument(data: data, password: password)
                let count = doc.pageCount
                var sizes: [PointSize] = []
                sizes.reserveCapacity(count)
                for i in 0..<count {
                    sizes.append(doc.pageSize(at: i))
                }
                return (doc, count, sizes, doc.hasDigitalSignatures(), doc.isEncrypted)
            }
            engineDoc = result.0
            currentData = data
            pageCount = result.1
            pageSizes = result.2
            hasSignatures = result.3
            isEncrypted = result.4
            openPassword = password
            revision += 1
            state = .ready
        } catch PDFiumError.passwordRequired {
            state = .needsPassword(wrongAttempt: false)
        } catch PDFiumError.wrongPassword {
            state = .needsPassword(wrongAttempt: true)
        } catch {
            state = .failed(Self.message(for: error))
        }
    }

    /// Renders a page region with the given text objects hidden — the editing
    /// backdrop, so the original text never shows under the editor.
    func renderBackdrop(index: Int, hiding objectIndices: [Int], fullPixelWidth: Int, fullPixelHeight: Int,
                        region: (x: Int, y: Int, width: Int, height: Int), scale: CGFloat) async -> CGImage? {
        guard let doc = engineDoc, index >= 0, index < pageCount else { return nil }
        let image = try? await PDFiumActor.run {
            try doc.renderPageRegion(at: index, fullPixelWidth: fullPixelWidth, fullPixelHeight: fullPixelHeight,
                                     regionX: region.x, regionY: region.y,
                                     regionWidth: region.width, regionHeight: region.height,
                                     scale: scale, hidingObjects: objectIndices)
        }
        return image?.cgImage
    }

    /// Renders one region (tile) of a page drawn at a full device-pixel size.
    func renderTile(index: Int, fullPixelWidth: Int, fullPixelHeight: Int,
                    region: (x: Int, y: Int, width: Int, height: Int), scale: CGFloat) async -> CGImage? {
        guard let doc = engineDoc, index >= 0, index < pageCount else { return nil }
        let image = try? await PDFiumActor.run {
            try doc.renderPageRegion(at: index, fullPixelWidth: fullPixelWidth, fullPixelHeight: fullPixelHeight,
                                     regionX: region.x, regionY: region.y,
                                     regionWidth: region.width, regionHeight: region.height, scale: scale)
        }
        return image?.cgImage
    }

    /// Renders one page to a `CGImage` at an explicit device-pixel size.
    func renderPage(index: Int, pixelWidth: Int, pixelHeight: Int, scale: CGFloat) async -> CGImage? {
        guard let doc = engineDoc, index >= 0, index < pageCount else { return nil }
        let image = try? await PDFiumActor.run {
            try doc.renderPage(at: index, pixelWidth: pixelWidth, pixelHeight: pixelHeight, scale: scale)
        }
        return image?.cgImage
    }

    /// What the user asked to change: a unit on a page and its new text.
    /// Style changes chosen in the editor's toolbar (nil = keep the document's).
    struct EditStyle: Sendable, Equatable {
        var family: String?
        var sizeScale: Double?
        var color: RawColor?
        var alignment: UnitTextAlignment?
        var isEmpty: Bool { family == nil && sizeScale == nil && color == nil && alignment == nil }
    }

    struct EditRequest: Sendable {
        let pageIndex: Int
        let unit: TextUnit
        /// The new text. Paragraph lines are soft-wrapped, so this is flowing text
        /// (lines joined by spaces); "\n" marks a hard line break.
        let newText: String
        var style = EditStyle()
    }

    enum EditResult: Sendable {
        /// The edited bytes, plus a non-modal notice to show (growth/overlap).
        case applied(Data, notice: String?)
        /// No installed or embeddable font can draw the new characters.
        case coverageUnavailable
        /// The family the user picked can't be embedded (not installed as a static
        /// TrueType face, or its licence forbids embedding).
        case familyUnavailable(String)
        /// The edit was understood but refused, with a reason worth showing —
        /// a shaped line the splicer wouldn't write, say.
        case refused(String)
        case failed
    }

    /// An Arrange-mode change: move/resize (page-space transform), restyle or
    /// delete of page objects or of a whole text block.
    struct ArrangeRequest: Sendable {
        enum Target: Sendable {
            case objects([Int])
            case unit(TextUnit)
            /// A table rule (all path points on one vertical/horizontal line) moved by `delta`.
            case rule(objectIndices: [Int], vertical: Bool, at: Double, delta: Double)
            /// Individual path points moved to new page-space positions.
            case points(objectIndex: Int, moves: [Int: (x: Double, y: Double)])
            /// A new picture behind an existing image, keeping its frame.
            case replaceImage(objectIndex: Int, imageData: Data)
            /// Add or remove a vertex of a path.
            case pathEdit(objectIndex: Int, edit: PDFiumDocument.PathEdit)
            /// Several items moved/resized/deleted together, chained into one update.
            indirect case group([Target])
            /// Copies of the items, offset (displayed space).
            indirect case duplicate([Target], dx: Double, dy: Double)
            /// Painted last (front) or first (back).
            case zOrder([Int], toFront: Bool)
        }
        let pageIndex: Int
        let target: Target
        var transform: Matrix?
        var restyle: PDFiumDocument.ObjectRestyle?
        var delete = false

        var actionName: String {
            if case .rule(_, let vertical, _, _) = target { return vertical ? String(localized: "Resize Column") : String(localized: "Resize Row") }
            if case .points = target { return String(localized: "Reshape") }
            if case .replaceImage = target { return String(localized: "Replace Image") }
            if case .pathEdit(_, let edit) = target { if case .remove = edit { return String(localized: "Remove Point") } else { return String(localized: "Add Point") } }
            if case .duplicate = target { return String(localized: "Duplicate") }
            if case .zOrder(_, let toFront) = target { return toFront ? String(localized: "Bring to Front") : String(localized: "Send to Back") }
            if delete { return String(localized: "Delete") }
            if restyle != nil { return String(localized: "Restyle Shape") }
            if let t = transform, abs(t.a - 1) < 1e-6, abs(t.d - 1) < 1e-6 { return String(localized: "Move") }
            return String(localized: "Resize")
        }
    }

    enum ArrangeResult: Sendable {
        case applied(Data)
        case failed(String)
    }

    /// New content placed in Arrange mode.
    struct InsertRequest: Sendable {
        enum Kind: Sendable {
            case text(String, x: Double, baseline: Double, size: Double, family: String)
            case rectangle(PDFiumDocument.PageRect)
            case line(x0: Double, y0: Double, x1: Double, y1: Double)
            case image(Data, rect: PDFiumDocument.PageRect)
        }
        let pageIndex: Int
        let kind: Kind
        var actionName: String {
            switch kind {
            case .text: return String(localized: "Insert Text")
            case .rectangle: return String(localized: "Insert Rectangle")
            case .line: return String(localized: "Insert Line")
            case .image: return String(localized: "Insert Image")
            }
        }
    }

    func applyInsert(data: Data, request: InsertRequest) async -> ArrangeResult {
        let password = openPassword
        let space = await pageSpace(request.pageIndex)
        let object: PDFiumDocument.NewObject
        switch request.kind {
        case .text(let text, let x, let baseline, let size, let family):
            guard let face = FallbackFontProvider.embeddable(family: family, matching: family)
                    ?? FallbackFontProvider.embeddable(forFontName: "Helvetica"),
                  let package = EmbeddedFontBuilder.package(for: face, text: text) else {
                return .failed(String(localized: "No embeddable font is available for the new text."))
            }
            let p = space.toUser(x: x, y: baseline)
            object = .text(text, x: p.x, baseline: p.y, size: size, color: .black, font: package)
        case .rectangle(let rect):
            object = .rectangle(userRect(rect, space), fill: nil, stroke: .black, lineWidth: 1)
        case .line(let x0, let y0, let x1, let y1):
            let a = space.toUser(x: x0, y: y0), b = space.toUser(x: x1, y: y1)
            object = .line(x0: a.x, y0: a.y, x1: b.x, y1: b.y, stroke: .black, lineWidth: 1)
        case .image(let bytes, let rect):
            object = .image(bytes, rect: userRect(rect, space))
        }
        let knownFonts = embeddedFonts[request.pageIndex] ?? []
        let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
            let doc = try PDFiumDocument(data: data, password: password)
            defer { doc.close() }
            return try doc.splicingInsert(originalData: data, pageIndex: request.pageIndex, object: object, existingFonts: knownFonts)
        }
        guard let outcome else { return .failed(String(localized: "The content couldn’t be added to this page.")) }
        remember(outcome.fonts, page: request.pageIndex)
        return .applied(outcome.data)
    }

    /// Page-level operations (delete, reorder, rotate, insert) as incremental
    /// updates. Encrypted files go through the same writer, so they stay protected.
    func applyPageOperation(data: Data, operation: PageTreeEditor.Operation) async -> ArrangeResult {
        let password = openPassword
        do {
            let bytes = try await PDFiumActor.run { () -> Data in
                let file = try PDFFile(data: data, password: password)
                return try PageTreeEditor.apply(operation, to: file)
            }
            // The result must still open and have the page count we expect.
            let ok = await PDFiumActor.run { () -> Bool in
                guard let doc = try? PDFiumDocument(data: bytes, password: password) else { return false }
                defer { doc.close() }
                return doc.pageCount > 0
            }
            guard ok else { return .failed(String(localized: "The page change couldn’t be applied to this document.")) }
            return .applied(bytes)
        } catch PageTreeEditor.Failure.wouldRemoveEveryPage {
            return .failed(String(localized: "A document must keep at least one page."))
        } catch {
            return .failed(String(localized: "The page change couldn’t be applied to this document."))
        }
    }

    /// How many pages a PDF in memory has (for messages and undo names).
    func pageCountOf(_ data: Data) async -> Int {
        await PDFiumActor.run {
            guard let doc = try? PDFiumDocument(data: data) else { return 0 }
            defer { doc.close() }
            return doc.pageCount
        }
    }

    /// Inserts every page of another PDF after `index`. The source file is only
    /// read; the destination keeps its own bytes and gains an update.
    func applyPageImport(data: Data, sourceData: Data, sourcePassword: String? = nil, at index: Int) async -> ArrangeResult {
        let password = openPassword
        do {
            let result = try await PDFiumActor.run { () -> (Data, Int) in
                let source = try PDFFile(data: sourceData, password: sourcePassword)
                let destination = try PDFFile(data: data, password: password)
                let count = try source.pages().count
                let bytes = try PageImporter.importing(pages: Array(0..<count), from: source, into: destination, at: index)
                return (bytes, count)
            }
            let ok = await PDFiumActor.run { () -> Bool in
                guard let doc = try? PDFiumDocument(data: result.0, password: password) else { return false }
                defer { doc.close() }
                return doc.pageCount > 0
            }
            guard ok else { return .failed(String(localized: "Those pages couldn’t be added to this document.")) }
            return .applied(result.0)
        } catch PDFSyntaxError.encrypted {
            return .failed(String(localized: "That PDF is password-protected. Open it first, or remove its password."))
        } catch {
            return .failed(String(localized: "That file couldn’t be read as a PDF."))
        }
    }

    /// Re-resolves a text unit against the page as it is now. A selection can
    /// carry a unit captured before an earlier edit; its object indices would
    /// then point at the wrong objects. Matching by centre keeps edits working
    /// after moves, duplicates and undo.
    private func currentUnit(_ unit: TextUnit, pageIndex: Int) async -> TextUnit {
        guard let model = await pageModel(index: pageIndex) else { return unit }
        if let same = model.units.first(where: { $0.objectIndices == unit.objectIndices && $0.text == unit.text }) { return same }
        let cx = (unit.bounds.minX + unit.bounds.maxX) / 2, cy = (unit.bounds.minY + unit.bounds.maxY) / 2
        let candidates = model.units.filter {
            $0.bounds.minX - 2 <= cx && cx <= $0.bounds.maxX + 2 && $0.bounds.minY - 2 <= cy && cy <= $0.bounds.maxY + 2
        }
        return candidates.first { $0.text == unit.text } ?? candidates.first ?? unit
    }

    /// The displayed↔user mapping of a page (identity unless the page is rotated).
    private func pageSpace(_ index: Int) async -> PageSpace {
        let rotation = await pageModel(index: index)?.rotation ?? 0
        let size = index < pageSizes.count ? pageSizes[index] : PointSize(width: 612, height: 792)
        return PageSpace(rotation: rotation, displayWidth: Double(size.width), displayHeight: Double(size.height))
    }

    private func userRect(_ r: EdgeRect, _ space: PageSpace) -> PDFiumDocument.PageRect {
        let u = space.toUser(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
        return PDFiumDocument.PageRect(minX: u.minX, minY: u.minY, maxX: u.maxX, maxY: u.maxY)
    }

    private func userRect(_ r: PDFiumDocument.PageRect, _ space: PageSpace) -> PDFiumDocument.PageRect {
        let u = space.toUser(minX: r.minX, minY: r.minY, maxX: r.maxX, maxY: r.maxY)
        return PDFiumDocument.PageRect(minX: u.minX, minY: u.minY, maxX: u.maxX, maxY: u.maxY)
    }

    private func userTransform(_ t: Matrix?, _ space: PageSpace) -> Matrix? {
        guard let t, !space.isIdentity else { return t }
        let u = space.toUser(a: t.a, b: t.b, c: t.c, d: t.d, e: t.e, f: t.f)
        return Matrix(a: u.a, b: u.b, c: u.c, d: u.d, e: u.e, f: u.f)
    }

    /// Applies an Arrange-mode change to a copy of `data` as an incremental
    /// update. Nothing else in the file changes. Requests arrive in displayed
    /// coordinates; the splicers work in the page's user space.
    func applyArrange(data: Data, request: ArrangeRequest) async -> ArrangeResult {
        let password = openPassword
        let space = await pageSpace(request.pageIndex)
        let transform = userTransform(request.transform, space)
        switch request.target {
        case .duplicate(let targets, let dx, let dy):
            // Displayed offset → user-space offset; objects in one splice, text blocks one by one.
            let o0 = space.toUser(x: 0, y: 0), o1 = space.toUser(x: dx, y: dy)
            let (udx, udy) = (o1.x - o0.x, o1.y - o0.y)
            var bytes = data
            let objectIndices = targets.flatMap { if case .objects(let i) = $0 { return i } else { return [] } }
            if !objectIndices.isEmpty {
                let current = bytes
                let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                    let doc = try PDFiumDocument(data: current, password: password)
                    defer { doc.close() }
                    return try doc.splicingDuplicate(originalData: current, pageIndex: request.pageIndex, objectIndices: objectIndices, dx: udx, dy: udy)
                }
                guard let outcome else { return .failed(String(localized: "These objects can’t be duplicated losslessly.")) }
                bytes = outcome.data
            }
            for target in targets {
                guard case .unit(let stale) = target else { continue }
                let unit = await currentUnit(stale, pageIndex: request.pageIndex)
                let bounds = userRect(unit.bounds, space)
                let alignment: PDFiumDocument.UnitAlignment = switch unit.alignment {
                case .left: .left
                case .center: .center
                case .right: .right
                case .justify: .justify
                }
                let current = bytes
                let knownFonts = embeddedFonts[request.pageIndex] ?? []
                let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: current, password: password)
                    defer { doc.close() }
                    return try doc.splicingUnit(originalData: current, pageIndex: request.pageIndex, objectIndices: unit.objectIndices,
                                                unitBounds: bounds, newText: unit.flowingText, alignment: alignment, wrapsLines: unit.lines.count > 1,
                                                rewriteAll: true, transform: Matrix(a: 1, b: 0, c: 0, d: 1, e: udx, f: udy),
                                                existingFonts: knownFonts, duplicate: true)
                }
                guard let outcome, outcome.coverageSatisfied else {
                    let reason = await PDFiumActor.run { PDFiumDocument.lastSpliceDecline ?? "" }
                    Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                        .debug("text duplicate declined at \(reason, privacy: .public) indices=\(String(describing: unit.objectIndices), privacy: .public)")
                    return .failed(String(localized: "This text block can’t be duplicated losslessly."))
                }
                remember(outcome.fonts, page: request.pageIndex)
                bytes = outcome.data
            }
            return .applied(bytes)
        case .group(let targets):
            // Objects first in one splice, then each text block; every step is verified.
            var bytes = data
            let objectIndices = targets.flatMap { if case .objects(let i) = $0 { return i } else { return [] } }
            if !objectIndices.isEmpty {
                let part = ArrangeRequest(pageIndex: request.pageIndex, target: .objects(objectIndices), transform: request.transform,
                                          restyle: request.restyle, delete: request.delete)
                switch await applyArrange(data: bytes, request: part) {
                case .applied(let d): bytes = d
                case .failed(let m): return .failed(m)
                }
            }
            for target in targets {
                guard case .unit = target else { continue }
                let part = ArrangeRequest(pageIndex: request.pageIndex, target: target, transform: request.transform,
                                          restyle: request.restyle, delete: request.delete)
                switch await applyArrange(data: bytes, request: part) {
                case .applied(let d): bytes = d
                case .failed(let m): return .failed(m)
                }
            }
            return .applied(bytes)
        case .objects(let indices):
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingObjects(originalData: data, pageIndex: request.pageIndex, objectIndices: indices,
                                               transform: transform, restyle: request.restyle ?? .init(), delete: request.delete)
            }
            guard let outcome else {
                let reason = await PDFiumActor.run { PDFiumDocument.lastSpliceDecline ?? "" }
                Logger(subsystem: "com.example.pdfeditor", category: "Edit").debug("arrange declined at \(reason, privacy: .public)")
                return .failed(String(localized: "This object can’t be changed losslessly (it shares a clip or an unusual structure with other content)."))
            }
            return .applied(outcome.data)
        case .rule(let indices, let vertical, let at, let delta):
            // A displayed rule maps to a user-space rule: map one point on it and its direction.
            let (uVertical, uAt, uDelta): (Bool, Double, Double) = {
                guard !space.isIdentity else { return (vertical, at, delta) }
                let p0 = vertical ? space.toUser(x: at, y: 0) : space.toUser(x: 0, y: at)
                let p1 = vertical ? space.toUser(x: at + delta, y: 0) : space.toUser(x: 0, y: at + delta)
                let userVertical = space.rotation % 2 == 0 ? vertical : !vertical
                return userVertical ? (true, p0.x, p1.x - p0.x) : (false, p0.y, p1.y - p0.y)
            }()
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingRule(originalData: data, pageIndex: request.pageIndex, objectIndices: indices, vertical: uVertical, at: uAt, delta: uDelta)
            }
            guard let outcome else { return .failed(String(localized: "This line can’t be moved losslessly.")) }
            // Column resize: the cells immediately right of the rule move with it;
            // row resize: the cells immediately below. Each is its own lossless
            // update chained onto the last.
            var bytes = outcome.data
            let cells = await adjacentCells(ofRule: at, vertical: vertical, objectIndices: indices, pageIndex: request.pageIndex)
            for unit in cells {
                let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY, maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
                let alignment: PDFiumDocument.UnitAlignment = switch unit.alignment {
                case .left: .left
                case .center: .center
                case .right: .right
                case .justify: .justify
                }
                let current = bytes
                let moved = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: current, password: password)
                    defer { doc.close() }
                    return try doc.splicingUnit(originalData: current, pageIndex: request.pageIndex, objectIndices: unit.objectIndices,
                                                unitBounds: bounds, newText: unit.flowingText, alignment: alignment,
                                                wrapsLines: unit.lines.count > 1, rewriteAll: true,
                                                transform: Matrix(a: 1, b: 0, c: 0, d: 1, e: vertical ? delta : 0, f: vertical ? 0 : delta))
                }
                if let moved, moved.coverageSatisfied { bytes = moved.data }
            }
            return .applied(bytes)
        case .zOrder(let indices, let toFront):
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingZOrder(originalData: data, pageIndex: request.pageIndex, objectIndices: indices, toFront: toFront)
            }
            guard let outcome else { return .failed(String(localized: "This object’s order can’t be changed losslessly.")) }
            return .applied(outcome.data)
        case .pathEdit(let objectIndex, let edit):
            let userEdit: PDFiumDocument.PathEdit = {
                if case .insert(let after, let x, let y) = edit { let u = space.toUser(x: x, y: y); return .insert(afterPoint: after, x: u.x, y: u.y) }
                return edit
            }()
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingPathEdit(originalData: data, pageIndex: request.pageIndex, objectIndex: objectIndex, edit: userEdit)
            }
            guard let outcome else { return .failed(String(localized: "This shape can’t be reshaped losslessly.")) }
            return .applied(outcome.data)
        case .replaceImage(let objectIndex, let imageData):
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingReplaceImage(originalData: data, pageIndex: request.pageIndex, objectIndex: objectIndex, imageData: imageData)
            }
            guard let outcome else { return .failed(String(localized: "This image can’t be replaced (it is drawn inline or shares a structure with other content).")) }
            return .applied(outcome.data)
        case .points(let objectIndex, let moves):
            var userMoves: [Int: (x: Double, y: Double)] = [:]
            for (i, p) in moves { let u = space.toUser(x: p.x, y: p.y); userMoves[i] = (u.x, u.y) }
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingPathPoints(originalData: data, pageIndex: request.pageIndex, moves: [objectIndex: userMoves])
            }
            guard let outcome else { return .failed(String(localized: "This shape can’t be reshaped losslessly.")) }
            return .applied(outcome.data)
        case .unit(let stale):
            let unit = await currentUnit(stale, pageIndex: request.pageIndex)
            let bounds = userRect(unit.bounds, space)
            let alignment: PDFiumDocument.UnitAlignment = switch unit.alignment {
            case .left: .left
            case .center: .center
            case .right: .right
            case .justify: .justify
            }
            let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: request.pageIndex, objectIndices: unit.objectIndices,
                                            unitBounds: bounds, newText: request.delete ? "" : unit.flowingText,
                                            alignment: alignment, wrapsLines: unit.lines.count > 1,
                                            color: request.restyle?.fill, rewriteAll: true, transform: transform)
            }
            guard let outcome, outcome.coverageSatisfied else {
                let reason = await PDFiumActor.run { PDFiumDocument.lastSpliceDecline ?? "" }
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("text arrange declined at \(reason, privacy: .public) indices=\(String(describing: unit.objectIndices), privacy: .public)")
                return .failed(String(localized: "This text block can’t be moved losslessly."))
            }
            return .applied(outcome.data)
        }
    }

    /// Text units in the cells adjacent to a table rule on the side that moves
    /// with it: right of a vertical rule, below a horizontal one — inside the
    /// table's extent and before the next parallel rule.
    private func adjacentCells(ofRule position: Double, vertical: Bool, objectIndices: [Int], pageIndex: Int) async -> [TextUnit] {
        guard let model = await pageModel(index: pageIndex) else { return [] }
        var points: [PDFiumDocument.PathPoint] = []
        for index in objectIndices { points += await pathPoints(pageIndex: pageIndex, objectIndex: index) ?? [] }
        let anchors = points.filter { !$0.isControl }
        guard let top = anchors.map(\.y).max(), let bottom = anchors.map(\.y).min(),
              let left = anchors.map(\.x).min(), let right = anchors.map(\.x).max() else { return [] }
        // Parallel rules: coordinates shared by at least two points.
        let coordinate: (PDFiumDocument.PathPoint) -> Double = { vertical ? $0.x : $0.y }
        let grouped: [Int: [PDFiumDocument.PathPoint]] = Dictionary(grouping: anchors) { point -> Int in Int((coordinate(point) * 2).rounded()) }
        let parallel: [Double] = grouped.filter { $0.value.count >= 2 }.map { Double($0.key) / 2 }.sorted()
        if vertical {
            let next = parallel.first { $0 > position + 1 } ?? Double.infinity
            return model.units.filter { $0.bounds.minX > position && $0.bounds.minX < next && $0.bounds.minY >= bottom - 1 && $0.bounds.maxY <= top + 1 }
        } else {
            // Below: smaller y, down to the next rule under this one.
            let next = parallel.last { $0 < position - 1 } ?? -Double.infinity
            return model.units.filter { $0.bounds.maxY < position && $0.bounds.maxY > next && $0.bounds.minX >= left - 1 && $0.bounds.maxX <= right + 1 }
        }
    }

    /// The editable points of a path object (page space), for Arrange mode.
    func pathPoints(pageIndex: Int, objectIndex: Int) async -> [PDFiumDocument.PathPoint]? {
        let password = openPassword
        guard let data = currentData else { return nil }
        let space = await pageSpace(pageIndex)
        let points = try? await PDFiumActor.run {
            let doc = try PDFiumDocument(data: data, password: password)
            defer { doc.close() }
            return try doc.pathPoints(originalData: data, pageIndex: pageIndex, objectIndex: objectIndex)
        }
        guard let points else { return nil }
        guard !space.isIdentity else { return points }
        return points.map { p in
            let d = space.toDisplay(x: p.x, y: p.y)
            return PDFiumDocument.PathPoint(index: p.index, x: d.x, y: d.y, isControl: p.isControl)
        }
    }

    /// The password the current document was opened with (edits re-open copies).
    private var openPassword: String?

    /// Applies an edit to a *copy* of `data` and returns the new bytes. The live
    /// document is untouched until the caller swaps the data in, which keeps undo
    /// clean and makes a failed edit side-effect free.
    ///
    /// Single-object single-line units use the fast path; everything else
    /// (paragraphs, multi-run lines) goes through the unit planner. Both try the
    /// document's own fonts first and fall back to matched, embedded fonts only
    /// for the fonts that can't draw the new characters.
    func applyEdit(data: Data, request: EditRequest) async -> EditResult {
        let unit = request.unit
        let password = openPassword
        let style = request.style
        let onlyFamilyChanged = style.sizeScale == nil && style.color == nil && style.alignment == nil
        // What is being typed decides how it has to be written, not only what the
        // line held before: Devanagari typed into an English line still needs
        // shaping, and the per-character path would draw it unjoined.
        let scriptOfNewText = PageModelBuilder.complexScript(inText: request.newText)
        if onlyFamilyChanged, unit.supportsSimpleEdit, scriptOfNewText == nil,
           let objectIndex = unit.primaryObjectIndex {
            let fontName = unit.dominantFontName ?? unit.lines.first?.runs.first?.fontName ?? ""
            let hint: PDFiumDocument.TextAlignmentHint = unit.alignment == .center ? .center
                : (unit.alignment == .right ? .right : .left)
            // The face to embed if the original font can't draw the text (or the
            // user picked a family), packaged with just the glyphs this text needs.
            let face: EmbeddableFont?
            if let family = style.family {
                guard let picked = FallbackFontProvider.embeddable(family: family, matching: fontName) else {
                    let reason = FallbackFontProvider.embeddingProblem(family: family, matching: fontName)
                    return .familyUnavailable(reason ?? "“\(family)” can’t be embedded in a PDF.")
                }
                face = picked
            } else {
                face = FallbackFontProvider.embeddable(forFontName: fontName)
            }
            let package = face.flatMap { EmbeddedFontBuilder.package(for: $0, text: request.newText) }
            let preferEmbedding = style.family != nil
            let knownFonts = embeddedFonts[request.pageIndex] ?? []
            func attempt(_ fallback: Data?) async -> PDFiumDocument.ReplaceOutcome? {
                try? await PDFiumActor.run {
                    let doc = try PDFiumDocument(data: data, password: password)
                    defer { doc.close() }
                    return try doc.replacingTextObject(pageIndex: request.pageIndex, objectIndex: objectIndex,
                                                       newText: request.newText, alignment: hint,
                                                       fallbackFontData: fallback)
                }
            }
            // Lossless path first: rewrite only this object's showing operator as
            // an incremental update. Nil means the page isn't one the splicer
            // models (encrypted, rotated text, exotic encoding…) — fall through.
            let spliced = try? await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingTextObject(originalData: data, pageIndex: request.pageIndex, objectIndex: objectIndex,
                                                  newText: request.newText, alignment: hint,
                                                  embedding: package, preferEmbedding: preferEmbedding,
                                                  existingFonts: knownFonts)
            }
            if let spliced, spliced.coverageSatisfied {
                remember(spliced.fonts, page: request.pageIndex)
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("spliced incremental update (+\(spliced.data.count - data.count) bytes, embedded font: \(spliced.usedEmbedding))")
                return .applied(spliced.data, notice: nil)
            }
            if style.family != nil {
                // Splicer declined; the regenerating planner below handles the pick.
            } else if let first = await attempt(nil), first.coverageSatisfied {
                return .applied(first.data, notice: nil)
            }
            guard let fallback = FallbackFontProvider.embeddable(forFontName: fontName) else { return .coverageUnavailable }
            if let second = await attempt(fallback.data), second.coverageSatisfied {
                return .applied(second.data, notice: nil)
            }
            return .coverageUnavailable
        }

        // Shaped scripts: Arabic, Hebrew, the Indic family, Thai. The characters
        // a person types are not the glyphs the page draws, so the line is
        // reshaped as a whole and redrawn as positioned glyphs. The regenerating
        // engine can't do this, so a refusal here is reported rather than
        // retried — writing unshaped letters would be worse than not editing.
        if let script = unit.shapedScript ?? scriptOfNewText {
            // Which face each character of the new text belongs in. The old
            // text's runs give every old character a style; characters the
            // edit kept (a common prefix and suffix) keep theirs, and typed
            // characters take the style of the character just before the
            // change — the same rule the Latin planner uses. A paragraph that
            // opens with a bold word therefore comes back with it bold.
            let carried = ShapedStyleCarrier.carry(unit: unit, newText: request.newText)
            let nominalSize = carried.styles[carried.dominant].size
            var faces: [EmbeddedFontBuilder.StyledFace] = []
            for (index, carriedStyle) in carried.styles.enumerated() {
                let own = carried.text(ofStyle: index, in: request.newText)
                let face: EmbeddableFont?
                if let family = style.family {
                    // The user picked a family: every style takes that family at
                    // its own weight and slope.
                    face = FallbackFontProvider.embeddable(family: family, matching: carriedStyle.fontName)
                        .flatMap { EmbeddedFontBuilder.shapedRun(for: $0, text: own.isEmpty ? " " : own) != nil ? $0 : nil }
                    guard face != nil else {
                        return .familyUnavailable(String(localized: "“\(family)” can’t draw \(script) text. Pick another family."))
                    }
                } else {
                    face = FallbackFontProvider.embeddable(covering: own.isEmpty ? " " : own, preferring: carriedStyle.fontName)
                }
                guard let face else { return .coverageUnavailable }
                faces.append(.init(face: face, sizeScale: nominalSize > 0 ? carriedStyle.size / nominalSize : 1))
            }
            // A unit that already ran to several lines is rebroken to its own
            // column width; a single line is left to grow, as a Latin one is.
            let column = (unit.bounds.maxX - unit.bounds.minX) / max(nominalSize, 1) * 1000
            guard let runs = EmbeddedFontBuilder.shapedLines(faces: faces, text: request.newText,
                                                             faceOfScalar: carried.faceOfScalar,
                                                             width: unit.lines.count > 1 ? column : nil),
                  !runs.isEmpty else {
                return .coverageUnavailable
            }
            let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                 maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
            let alignment: PDFiumDocument.UnitAlignment = switch style.alignment ?? unit.alignment {
            case .left: .left
            case .center: .center
            case .right: .right
            case .justify: .justify
            }
            let indices = unit.objectIndices
            let knownFonts = embeddedFonts[request.pageIndex] ?? []
            let spliced = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: request.pageIndex, objectIndices: indices,
                                            unitBounds: bounds, newText: request.newText, alignment: alignment,
                                            wrapsLines: false, existingFonts: knownFonts, shaping: runs)
            }
            guard let spliced, spliced.coverageSatisfied else {
                let reason = await PDFiumActor.run { PDFiumDocument.lastSpliceDecline ?? "?" }
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("shaped unit declined: \(reason, privacy: .public)")
                return .refused(String(localized: "This \(script) line can’t be edited losslessly. The document wasn’t changed."))
            }
            remember(spliced.fonts, page: request.pageIndex)
            Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                .debug("spliced shaped unit (+\(spliced.data.count - data.count) bytes)")
            // A reshaped line can come out wider than the slot it sits in, so it
            // gets the same warning a Latin one would.
            // Each of the unit's faces is carried onto the new text, so a bold
            // lead-in stays bold; the only thing left to warn about is growth.
            return .applied(spliced.data,
                            notice: await notice(lineDelta: spliced.lineDelta, writtenBounds: spliced.writtenBounds, request: request))
        }

        // Unit planner.
        let indices = unit.objectIndices
        let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                             maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        let alignment: PDFiumDocument.UnitAlignment = switch style.alignment ?? unit.alignment {
        case .left: .left
        case .center: .center
        case .right: .right
        case .justify: .justify
        }
        let wraps = unit.lines.count > 1
        var overrides = PDFiumDocument.StyleOverrides(sizeScale: style.sizeScale, color: style.color,
                                                      rewriteAll: style.alignment != nil)
        if let family = style.family {
            for name in Set(unit.lines.flatMap { $0.runs.map(\.fontName) }) {
                guard let face = FallbackFontProvider.embeddable(family: family, matching: name) else {
                    let reason = FallbackFontProvider.embeddingProblem(family: family, matching: name)
                    return .familyUnavailable(reason ?? "“\(family)” can’t be embedded in a PDF.")
                }
                overrides.fontsByBaseName[name] = face.data
            }
        }
        let styleOverrides = overrides

        // Lossless path for whole units (paragraphs, mixed lines), including
        // restyles. Packages are built per original font for the full new text;
        // the splicer uses them only where needed.
        do {
            var packages: [String: EmbeddedFontPackage] = [:]
            for name in Set(unit.lines.flatMap { $0.runs.map(\.fontName) }) {
                let face = style.family.map { FallbackFontProvider.embeddable(family: $0, matching: name) } ?? FallbackFontProvider.embeddable(forFontName: name)
                if let face, let package = EmbeddedFontBuilder.package(for: face, text: request.newText) { packages[name] = package }
            }
            let prefer = style.family != nil
            let knownFonts = embeddedFonts[request.pageIndex] ?? []
            let spliced = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: request.pageIndex, objectIndices: indices, unitBounds: bounds,
                                            newText: request.newText, alignment: alignment, wrapsLines: wraps,
                                            embeddings: packages, preferEmbedding: prefer,
                                            sizeScale: style.sizeScale ?? 1, color: style.color, rewriteAll: style.alignment != nil,
                                            existingFonts: knownFonts)
            }
            if let spliced {
                if spliced.isNoOp { return .applied(data, notice: nil) }
                if spliced.coverageSatisfied {
                    remember(spliced.fonts, page: request.pageIndex)
                    Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                        .debug("spliced unit (+\(spliced.data.count - data.count) bytes, lines \(spliced.lineDelta >= 0 ? "+" : "")\(spliced.lineDelta))")
                    return .applied(spliced.data, notice: await notice(lineDelta: spliced.lineDelta, writtenBounds: spliced.writtenBounds, request: request))
                }
                // Not coverable even with packages: no font can draw it.
                return .coverageUnavailable
            }
            let reason = await PDFiumActor.run { PDFiumDocument.lastSpliceDecline ?? "?" }
            Logger(subsystem: "com.example.pdfeditor", category: "Edit").debug("unit splice declined at \(reason, privacy: .public); regenerating")
        }

        func attempt(_ fallbacks: [String: Data]) async -> PDFiumDocument.UnitEditOutcome? {
            try? await PDFiumActor.run {
                let doc = try PDFiumDocument(data: data, password: password)
                defer { doc.close() }
                return try doc.replacingUnit(pageIndex: request.pageIndex, objectIndices: indices,
                                             unitBounds: bounds, newText: request.newText,
                                             alignment: alignment, wrapsLines: wraps, fallbackFonts: fallbacks,
                                             overrides: styleOverrides)
            }
        }
        guard var outcome = await attempt([:]) else { return .failed }
        if !outcome.coverageSatisfied {
            var fallbacks: [String: Data] = [:]
            for name in outcome.uncoveredFontNames {
                if let font = FallbackFontProvider.embeddable(forFontName: name) { fallbacks[name] = font.data }
            }
            guard !fallbacks.isEmpty, let retry = await attempt(fallbacks), retry.coverageSatisfied else {
                return .coverageUnavailable
            }
            outcome = retry
        }
        guard let edited = outcome.data else { return .applied(data, notice: nil) } // no-op
        return .applied(edited, notice: await notice(lineDelta: outcome.lineDelta, writtenBounds: outcome.writtenBounds, request: request))
    }

    /// The non-modal growth / overlap notice for an applied unit edit, if any.
    private func notice(lineDelta: Int, writtenBounds: PDFiumDocument.PageRect?, request: EditRequest) async -> String? {
        if lineDelta > 0 {
            let n = lineDelta
            return n == 1
                ? String(localized: "The paragraph is now 1 line longer and may overlap what’s below it.")
                : String(localized: "The paragraph is now \(n) lines longer and may overlap what’s below it.")
        }
        guard let written = writtenBounds, let model = await pageModel(index: request.pageIndex) else {
            return nil
        }
        let others = model.units.filter { $0.id != request.unit.id }
        let overlaps = others.contains {
            $0.bounds.maxX > written.minX + 0.5 && $0.bounds.minX < written.maxX - 0.5
                && $0.bounds.maxY > written.minY + 0.5 && $0.bounds.minY < written.maxY - 0.5
        }
        return overlaps ? String(localized: "The edited text now overlaps nearby content.") : nil
    }

    /// Builds (and caches) the detected-object model for a page, for Inspect mode
    /// and hit-testing. Extraction runs on the actor; segmentation is pure.
    func pageModel(index: Int) async -> PageModel? {
        if let cached = modelCache[index] { return cached }
        guard let doc = engineDoc, index >= 0, index < pageCount else { return nil }
        let raw = await PDFiumActor.run { doc.extractPage(at: index) }
        let model = PageModelBuilder.build(from: raw)
        modelCache[index] = model
        return model
    }

    private func closeEngineDoc() {
        modelCache.removeAll()
        if let doc = engineDoc {
            Task { await PDFiumActor.run { doc.close() } }
            engineDoc = nil
        }
    }

    private static func message(for error: Error) -> String {
        if let e = error as? PDFiumError {
            switch e {
            case .badFormat: return String(localized: "This file isn’t a readable PDF.")
            case .unsupportedSecurity: return String(localized: "This PDF uses an unsupported security scheme.")
            case .fileNotFound: return String(localized: "The file couldn’t be opened.")
            default: return String(localized: "The PDF couldn’t be opened.")
            }
        }
        return String(localized: "The PDF couldn’t be opened.")
    }
}
