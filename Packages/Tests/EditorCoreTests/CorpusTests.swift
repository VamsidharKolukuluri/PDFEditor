import CoreGraphics
import Foundation
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// Runs the whole stack over a directory of real PDFs. Opt-in: set
/// `PDFEDITOR_CORPUS=/path/to/pdfs` (and optionally `PDFEDITOR_CORPUS_LIMIT`).
/// Nothing here is machine-specific when the variable is unset — the suite skips.
///
/// For every file it checks: our own parser agrees with PDFium about the page
/// count; a text edit and an object move either apply **with** their internal
/// verification or decline cleanly; a declined splice never returns bytes; and
/// an applied splice always re-opens and keeps the original bytes as a prefix.
@Suite(.serialized)
struct CorpusTests {
    struct Tally {
        var files = 0, parsed = 0, reconstructed = 0, encrypted = 0, unsupported = 0
        var textTried = 0, textApplied = 0, objectTried = 0, objectApplied = 0
        var quartzChecked = 0
        var pageOpsTried = 0, pageOpsApplied = 0
        var importTried = 0, importApplied = 0
        var declines: [String: Int] = [:]
    }

    /// Opens bytes with Quartz — an engine with no relation to PDFium or to our
    /// writer — and renders page 1. An update other viewers can't read is a bug
    /// even if PDFium accepts it.
    static func quartzAccepts(_ data: Data, pages: Int) -> Bool {
        guard let provider = CGDataProvider(data: data as CFData),
              let doc = CGPDFDocument(provider), doc.numberOfPages == pages,
              let page = doc.page(at: 1) else { return false }
        let box = page.getBoxRect(.mediaBox)
        let width = max(1, min(400, Int(box.width))), height = max(1, min(400, Int(box.height)))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.scaleBy(x: CGFloat(width) / max(box.width, 1), y: CGFloat(height) / max(box.height, 1))
        ctx.translateBy(x: -box.minX, y: -box.minY)
        ctx.drawPDFPage(page)
        return ctx.makeImage() != nil
    }

    /// A small three-page document every imported page is merged into.
    static let importTarget: Data = {
        var out = Data()
        out.append(Data("%PDF-1.4\n".utf8))
        var offsets: [Int: Int] = [:]
        func object(_ n: Int, _ body: String) { offsets[n] = out.count; out.append(Data("\(n) 0 obj\n\(body)\nendobj\n".utf8)) }
        object(1, "<< /Type /Catalog /Pages 2 0 R >>")
        object(2, "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 /MediaBox [0 0 300 200] >>")
        for n in 3...5 { object(n, "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Resources << >> >>") }
        let content = "0 0 1 rg 10 10 100 50 re f"
        offsets[6] = out.count
        out.append(Data("6 0 obj\n<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream\nendobj\n".utf8))
        let xref = out.count
        out.append(Data("xref\n0 7\n0000000000 65535 f \n".utf8))
        for n in 1...6 { out.append(Data(String(format: "%010d 00000 n \n", offsets[n] ?? 0).utf8)) }
        out.append(Data("trailer\n<< /Size 7 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
        return out
    }()

    @Test
    func realWorldCorpus() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PDFEDITOR_CORPUS"] else { return }
        let limit = ProcessInfo.processInfo.environment["PDFEDITOR_CORPUS_LIMIT"].flatMap(Int.init) ?? 500
        let urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "pdf" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.prefix(limit)
        var tally = Tally()

        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            tally.files += 1
            let name = url.lastPathComponent

            // 1. PDFium opens it (our reference) — skip anything it can't.
            guard let pdfiumPages = try? await PDFiumActor.run({ () -> Int in
                let doc = try PDFiumDocument(data: data)
                defer { doc.close() }
                return doc.pageCount
            }), pdfiumPages > 0 else { tally.unsupported += 1; continue }

            // 2. Our parser: same page count, or a clean error.
            do {
                let file = try PDFFile(data: data)
                let pages = try file.pages()
                if file.wasReconstructed { tally.reconstructed += 1 }
                #expect(pages.count == pdfiumPages, "\(name): \(pages.count) pages vs PDFium's \(pdfiumPages)")
                tally.parsed += 1
                // Content streams of the first pages must decode.
                for page in pages.prefix(3) { _ = try? file.contentStreams(of: page) }
            } catch PDFSyntaxError.encrypted {
                tally.encrypted += 1
                continue
            } catch {
                Issue.record("\(name): parser threw \(error)")
                continue
            }

            // 3. A text edit on the first editable single-object unit of page 0.
            let model = try await PDFiumActor.run { () -> PageModel in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return PageModelBuilder.build(from: doc.extractPage(at: 0))
            }
            if let unit = model.units.first(where: { $0.supportsSimpleEdit && $0.text.count > 2 }),
               let index = unit.primaryObjectIndex {
                tally.textTried += 1
                let newText = String(unit.text.reversed())
                let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index, newText: newText, alignment: .left)
                }
                if let outcome, outcome.coverageSatisfied {
                    tally.textApplied += 1
                    #expect(outcome.data.starts(with: data), "\(name): text splice rewrote the original bytes")
                    let reopened = try? await PDFiumActor.run { () -> Int in
                        let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
                        return doc.pageCount
                    }
                    #expect(reopened == pdfiumPages, "\(name): edited file lost pages")
                    // Quartz must read the update too (it reads the original).
                    if Self.quartzAccepts(data, pages: pdfiumPages) {
                        tally.quartzChecked += 1
                        #expect(Self.quartzAccepts(outcome.data, pages: pdfiumPages), "\(name): Quartz can't read the edited file")
                    }
                } else {
                    let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
                    tally.declines[String(reason.prefix(40)), default: 0] += 1
                    if let outcome { #expect(outcome.data == data, "\(name): declined splice returned changed bytes") }
                }
            }

            // 3b. Page operations: rotate page 1, then delete it (multi-page only).
            if pdfiumPages > 1, let file = try? PDFFile(data: data) {
                tally.pageOpsTried += 1
                do {
                    let rotated = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: 1), to: file)
                    #expect(rotated.starts(with: data), "\(name): page rotate rewrote the original bytes")
                    let deleted = try PageTreeEditor.apply(.delete(IndexSet(integer: 0)), to: try PDFFile(data: rotated))
                    let counts = try await PDFiumActor.run { () -> (Int, Int) in
                        let a = try PDFiumDocument(data: rotated); defer { a.close() }
                        let b = try PDFiumDocument(data: deleted); defer { b.close() }
                        return (a.pageCount, b.pageCount)
                    }
                    #expect(counts.0 == pdfiumPages, "\(name): rotate changed the page count")
                    #expect(counts.1 == pdfiumPages - 1, "\(name): delete removed \(pdfiumPages - counts.1) pages")
                    if Self.quartzAccepts(data, pages: pdfiumPages) {
                        #expect(Self.quartzAccepts(rotated, pages: pdfiumPages), "\(name): Quartz can't read the rotated file")
                        #expect(Self.quartzAccepts(deleted, pages: pdfiumPages - 1), "\(name): Quartz can't read the file with a page removed")
                    }
                    // The pages that remain must still carry their own size.
                    let after = try PDFFile(data: deleted)
                    for page in try after.pages().prefix(5) {
                        let box = after.resolve(page.dict["MediaBox"] ?? .null).arrayValue?.compactMap { $0.doubleValue }
                        #expect((box?.count ?? 0) == 4, "\(name): a page lost its MediaBox")
                    }
                    tally.pageOpsApplied += 1
                } catch {
                    tally.declines["pageOps: \(error)", default: 0] += 1
                }
            }

            // 3c. Import this file's first page into a different document.
            if let source = try? PDFFile(data: data), let destination = try? PDFFile(data: Self.importTarget) {
                tally.importTried += 1
                do {
                    let merged = try PageImporter.importing(pages: [0], from: source, into: destination, at: 1)
                    #expect(merged.starts(with: Self.importTarget), "\(name): import rewrote the destination")
                    let (pages, chars) = try await PDFiumActor.run { () -> (Int, Int) in
                        let doc = try PDFiumDocument(data: merged); defer { doc.close() }
                        return (doc.pageCount, doc.extractPage(at: 1).chars.count)
                    }
                    #expect(pages == 4, "\(name): merged document has \(pages) pages")
                    #expect(Self.quartzAccepts(merged, pages: 4), "\(name): Quartz can't read the merged file")
                    // The imported page should carry its content: if the source
                    // page had text, the copy has text too.
                    let sourceChars = try await PDFiumActor.run { () -> Int in
                        let doc = try PDFiumDocument(data: data); defer { doc.close() }
                        return doc.extractPage(at: 0).chars.count
                    }
                    if sourceChars > 0 { #expect(chars > 0, "\(name): the imported page lost its text") }
                    tally.importApplied += 1
                } catch {
                    tally.declines["import: \(error)", default: 0] += 1
                }
            }

            // 4. Moving a real non-text object (image, shape part or form) of page 0.
            let objectCount = try await PDFiumActor.run { () -> Int in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return doc.pageObjectCount(at: 0)
            }
            let drawable = (model.images.map(\.objectIndex) + model.forms.map(\.objectIndex)
                            + model.shapes.flatMap { $0.parts.map(\.objectIndex) }).filter { $0 >= 0 }.sorted()
            if let index = drawable.first {
                tally.objectTried += 1
                let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.ObjectSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingObjects(originalData: data, pageIndex: 0, objectIndices: [index],
                                                   transform: PDFiumDocument.transform(moving: 5, -5))
                }
                if let outcome {
                    tally.objectApplied += 1
                    #expect(outcome.data.starts(with: data), "\(name): object splice rewrote the original bytes")
                    let reopened = try? await PDFiumActor.run { () -> Int in
                        let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
                        return doc.pageObjectCount(at: 0)
                    }
                    #expect(reopened == objectCount, "\(name): object count changed after a move")
                    if Self.quartzAccepts(data, pages: pdfiumPages) {
                        #expect(Self.quartzAccepts(outcome.data, pages: pdfiumPages), "\(name): Quartz can't read the moved object")
                    }
                } else {
                    let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
                    tally.declines[String(reason.prefix(40)), default: 0] += 1
                }
            }
        }

        print("""
        CORPUS files=\(tally.files) parsed=\(tally.parsed) reconstructed=\(tally.reconstructed) \
        encrypted=\(tally.encrypted) pdfiumRejected=\(tally.unsupported)
        CORPUS text \(tally.textApplied)/\(tally.textTried)  objects \(tally.objectApplied)/\(tally.objectTried)  pages \(tally.pageOpsApplied)/\(tally.pageOpsTried)  import \(tally.importApplied)/\(tally.importTried)  quartzVerified=\(tally.quartzChecked)
        CORPUS declines \(tally.declines.sorted { $0.value > $1.value }.prefix(12).map { "\($0.key)×\($0.value)" }.joined(separator: " | "))
        """)
        #expect(tally.files > 0)
        // Our parser must handle essentially everything PDFium can open.
        #expect(tally.parsed + tally.encrypted >= tally.files - tally.unsupported)
    }
}
