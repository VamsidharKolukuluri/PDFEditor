import CPDFium
import Foundation
import ImageIO
import Testing
@testable import EditorCore
@testable import FontMatch
@testable import PDFiumKit
@testable import PDFSyntax

/// Editing text in scripts where a character is not a glyph. The page is drawn
/// by macOS itself, so the operators are the ones a real exported document has.
@Suite(.serialized)
struct ShapedEditTests {

    struct Sample {
        var name: String
        var original: String
        var replacement: String
        var family: String
    }

    static let samples = [
        Sample(name: "arabic", original: ComplexScriptFixture.arabic, replacement: "مرحبا بالعالم الجميل", family: "GeezaPro"),
        Sample(name: "hebrew", original: ComplexScriptFixture.hebrew, replacement: "שלום לכולם", family: "ArialHebrew"),
        Sample(name: "hindi", original: ComplexScriptFixture.hindi, replacement: "नमस्ते मित्रों", family: "DevanagariSangamMN"),
        Sample(name: "thai", original: "สวัสดีชาวโลก", replacement: "สวัสดีเพื่อน", family: "Thonburi"),
    ]

    /// Replaces the whole line — every text object on the page — with shaped text.
    static func editUnit(_ sample: Sample) async throws -> (data: Data, read: String, reason: String, before: Data)? {
        let data = ComplexScriptFixture.page([(sample.original, sample.family)])
        guard let face = FallbackFontProvider.embeddable(forFontName: sample.family),
              let run = EmbeddedFontBuilder.shapedRun(for: face, text: sample.replacement) else { return nil }
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            guard let page = FPDF_LoadPage(doc.rawHandle, 0) else { return nil }
            var indices: [Int] = []
            var box = PDFiumDocument.PageRect(minX: .infinity, minY: .infinity, maxX: -.infinity, maxY: -.infinity)
            for i in 0..<Int(FPDFPage_CountObjects(page)) {
                guard let o = FPDFPage_GetObject(page, Int32(i)), FPDFPageObj_GetType(o) == FPDF_PAGEOBJ_TEXT else { continue }
                indices.append(i)
                var l: Float = 0, b: Float = 0, r: Float = 0, t: Float = 0
                FPDFPageObj_GetBounds(o, &l, &b, &r, &t)
                box = PDFiumDocument.PageRect(minX: min(box.minX, Double(l)), minY: min(box.minY, Double(b)),
                                              maxX: max(box.maxX, Double(r)), maxY: max(box.maxY, Double(t)))
            }
            FPDF_ClosePage(page)
            guard !indices.isEmpty else { return nil }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices, unitBounds: box,
                                        newText: sample.replacement, alignment: .left, wrapsLines: false,
                                        shaping: run)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        guard let outcome, outcome.coverageSatisfied else { return (data, "", reason, data) }
        let read = try await PDFiumActor.run { () -> String in
            let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
            guard let p = FPDF_LoadPage(doc.rawHandle, 0) else { return "" }
            defer { FPDF_ClosePage(p) }
            var all = ""
            for i in 0..<Int(FPDFPage_CountObjects(p)) {
                guard let o = FPDFPage_GetObject(p, Int32(i)), FPDFPageObj_GetType(o) == FPDF_PAGEOBJ_TEXT else { continue }
                all += doc.roundTripText(page: p, object: o)
            }
            return all
        }
        return (outcome.data, read, reason, data)
    }

    @Test
    func wholeLinesInShapedScriptsCanBeRewritten() async throws {
        for sample in Self.samples {
            guard let (data, read, reason, _) = try await Self.editUnit(sample) else {
                Issue.record(Comment(rawValue: "\(sample.name): no face")); continue
            }
            let trimmed = read.trimmingCharacters(in: .whitespacesAndNewlines)
            print("SHAPEUNIT \(sample.name): read “\(trimmed)” want “\(sample.replacement)” \(data.count) bytes \(trimmed == sample.replacement ? "" : "[\(reason)]")")
            #expect(trimmed == sample.replacement, Comment(rawValue: "\(sample.name): \(reason)"))
        }
    }

    /// Renders the before and after so the result can be looked at, not just
    /// measured: shaping that extracts correctly could still draw wrongly.
    @Test
    func renderShapedEditsForInspection() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shaped-render")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for sample in Self.samples {
            guard let (data, _, _, _) = try await Self.editUnit(sample) else { continue }
            let before = ComplexScriptFixture.page([(sample.original, sample.family)])
            for (label, bytes) in [("before", before), ("after", data)] {
                guard let image = try await PDFiumActor.run({ () -> SendableImage? in
                    let doc = try PDFiumDocument(data: bytes); defer { doc.close() }
                    return try? doc.renderPage(at: 0, pixelWidth: 800, pixelHeight: 600, scale: 2)
                })?.cgImage else { continue }
                let url = dir.appendingPathComponent("\(sample.name)-\(label).png")
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        print("RENDER wrote to \(dir.path)")
    }

    @Test
    func inspectLineStructure() async throws {
        for sample in Self.samples {
            let data = ComplexScriptFixture.page([(sample.original, sample.family)])
            let file = try PDFFile(data: data)
            let page = try file.pages()[0]
            var bytes: [UInt8] = []
            for st in try file.contentStreams(of: page) {
                if !bytes.isEmpty { bytes.append(0x0A) }
                bytes.append(contentsOf: st.data)
            }
            let ops = ContentTokenizer.operations(in: bytes)
            let walker = ContentWalker(operations: ops, xobjectKind: { _ in nil }, hasShading: { _ in false })
            let texts = walker.objects.enumerated().compactMap { (i, o) -> String? in
                guard let t = o.text else { return nil }
                return "#\(i) \(ops[o.operationIndex].name) cont=\(t.continuesIntoNext) tx=\(String(format: "%.1f", t.matrix.e))"
            }
            print("STRUCT \(sample.name): \(texts.joined(separator: " | "))")
        }
    }

    /// The file must stay an incremental update: the original bytes untouched.
    @Test
    func shapedEditsAreLossless() async throws {
        let sample = Self.samples[0]
        guard let (data, _, _, original) = try await Self.editUnit(sample) else { return }
        #expect(data.starts(with: original), "the original bytes were rewritten")
        #expect(data.count > original.count, "nothing was appended")
    }
}

/// Apple's own licence, in four scripts that shape and reorder. These are real
/// documents, laid out by a typesetter years ago, with lines split over many
/// text objects and fonts subset down to the glyphs they used — the awkward
/// case, not the convenient one.
@Suite(.serialized)
struct RealShapedDocumentTests {

    static let documents: [(name: String, path: String, replacement: String)] = [
        ("arabic", "ar", "مرحبا بالعالم"),
        ("hebrew", "he", "שלום עולם"),
        ("hindi", "hi", "नमस्ते दुनिया"),
        ("thai", "th", "สวัสดีชาวโลก"),
    ].map { ($0.0, "/Library/Documentation/License.lpdf/Contents/Resources/\($0.1).lproj/License.pdf", $0.2) }

    @Test
    func shapedLinesInRealDocumentsCanBeRewritten() async throws {
        for document in Self.documents {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: document.path)) else {
                print("REAL \(document.name): not installed"); continue
            }
            let model = try await modelPage(data).model
            let shaped = model.units.filter { $0.shapedScript != nil && $0.editable }
            let refused = model.units.filter { !$0.editable }
            guard let unit = shaped.first(where: { $0.objectIndices.count > 1 }) ?? shaped.first else {
                print("REAL \(document.name): units=\(model.units.count) shaped=0 refused=\(refused.count)")
                Issue.record(Comment(rawValue: "\(document.name): no line was offered for editing"))
                continue
            }
            guard let face = FallbackFontProvider.embeddable(covering: document.replacement,
                                                             preferring: unit.lines.first?.runs.first?.fontName),
                  let run = EmbeddedFontBuilder.shapedRun(for: face, text: document.replacement) else {
                Issue.record(Comment(rawValue: "\(document.name): no face covers the script")); continue
            }
            let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                 maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
            let indices = unit.objectIndices
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                            unitBounds: bounds, newText: document.replacement,
                                            alignment: .left, wrapsLines: false, shaping: run)
            }
            let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
            print("REAL \(document.name): units=\(model.units.count) shaped=\(shaped.count) refused=\(refused.count) "
                  + "edited “\(unit.text.prefix(24))” (\(indices.count) objects) → \(outcome == nil ? "declined [\(reason)]" : "applied")")
            #expect(outcome != nil, Comment(rawValue: "\(document.name): \(reason)"))
            guard let outcome else { continue }
            #expect(outcome.data.starts(with: data), "the original bytes were rewritten")
            // The rest of the page must still read exactly as it did.
            let (before, after) = try await PDFiumActor.run { () -> (String, String) in
                @PDFiumActor func text(_ bytes: Data) throws -> String {
                    let doc = try PDFiumDocument(data: bytes); defer { doc.close() }
                    guard let p = FPDF_LoadPage(doc.rawHandle, 0) else { return "" }
                    defer { FPDF_ClosePage(p) }
                    var all = ""
                    for i in 0..<Int(FPDFPage_CountObjects(p)) {
                        guard let o = FPDFPage_GetObject(p, Int32(i)), FPDFPageObj_GetType(o) == FPDF_PAGEOBJ_TEXT else { continue }
                        all += doc.roundTripText(page: p, object: o)
                    }
                    return all
                }
                return (try text(data), try text(outcome.data))
            }
            #expect(before != after, "\(document.name): the page text didn't change")
            #expect(after.contains(document.replacement), "\(document.name): the new text isn't on the page")
        }
    }
}

extension RealShapedDocumentTests {
    /// Every shaped line in the document, rewritten in turn. The number that
    /// matters isn't whether one line works — it's how many do, and whether the
    /// ones that don't are refused cleanly rather than written wrongly.
    @Test
    func everyShapedLineEitherEditsOrIsRefused() async throws {
        for document in Self.documents {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: document.path)) else { continue }
            let model = try await modelPage(data).model
            let shaped = model.units.filter { $0.shapedScript != nil && $0.editable }
            var applied = 0, declined = 0, noFace = 0
            var reasons: [String: Int] = [:]
            for unit in shaped.prefix(30) {
                // Rewrite each line as itself plus a word: a real edit, and one
                // whose glyphs must come out right in the document's own script.
                let text = unit.text + " " + document.replacement
                guard let face = FallbackFontProvider.embeddable(covering: text,
                                                                 preferring: unit.lines.first?.runs.first?.fontName),
                      let run = EmbeddedFontBuilder.shapedRun(for: face, text: text) else { noFace += 1; continue }
                let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                     maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
                let indices = unit.objectIndices
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                                unitBounds: bounds, newText: text,
                                                alignment: .left, wrapsLines: false, shaping: run)
                }
                if let outcome {
                    applied += 1
                    #expect(outcome.data.starts(with: data), "\(document.name): the original bytes were rewritten")
                } else {
                    declined += 1
                    let reason = await PDFiumDocument.lastSpliceDecline ?? "?"
                    reasons[String(reason.prefix(48)), default: 0] += 1
                }
            }
            print("SWEEP \(document.name): shaped=\(shaped.count) tried=\(applied + declined + noFace) "
                  + "applied=\(applied) declined=\(declined) noFace=\(noFace)")
            for (reason, count) in reasons.sorted(by: { $0.value > $1.value }).prefix(3) {
                print("   ×\(count) \(reason)")
            }
        }
    }
}

extension RealShapedDocumentTests {
    /// Renders a real page after a shaped edit. Extraction can agree while the
    /// page draws badly — joined letters broken apart, marks adrift — so the
    /// result has to be looked at.
    @Test
    func realShapedEditsRenderCorrectly() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shaped-real")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for document in Self.documents {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: document.path)) else { continue }
            let model = try await modelPage(data).model
            let shaped = model.units.filter { $0.shapedScript != nil && $0.editable }
            var edited = data
            var count = 0
            for unit in shaped.prefix(12) {
                let text = unit.text + " " + document.replacement
                guard let face = FallbackFontProvider.embeddable(covering: text,
                                                                 preferring: unit.lines.first?.runs.first?.fontName),
                      let run = EmbeddedFontBuilder.shapedRun(for: face, text: text) else { continue }
                let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                     maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
                let indices = unit.objectIndices
                let current = edited
                // Each edit chains onto the last, as it would in the app.
                let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: current); defer { doc.close() }
                    return try doc.splicingUnit(originalData: current, pageIndex: 0, objectIndices: indices,
                                                unitBounds: bounds, newText: text,
                                                alignment: .left, wrapsLines: false, shaping: run)
                }
                if let outcome { edited = outcome.data; count += 1 }
            }
            #expect(edited.starts(with: data), "\(document.name): the original bytes were rewritten")
            for (label, bytes) in [("before", data), ("after", edited)] {
                guard let image = try await PDFiumActor.run({ () -> SendableImage? in
                    let doc = try PDFiumDocument(data: bytes); defer { doc.close() }
                    return try? doc.renderPage(at: 0, pixelWidth: 1000, pixelHeight: 1294, scale: 2)
                })?.cgImage else { continue }
                let url = dir.appendingPathComponent("\(document.name)-\(label).png")
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
            print("REALRENDER \(document.name): \(count) lines rewritten, +\(edited.count - data.count) bytes")
        }
        print("REALRENDER wrote to \(dir.path)")
    }
}
