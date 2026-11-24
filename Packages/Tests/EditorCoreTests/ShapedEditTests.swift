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
                                        shaping: [run])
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
            guard let runs = Self.runs(for: unit, text: document.replacement) else {
                Issue.record(Comment(rawValue: "\(document.name): no face covers the script")); continue
            }
            let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                 maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
            let indices = unit.objectIndices
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                            unitBounds: bounds, newText: document.replacement,
                                            alignment: .left, wrapsLines: unit.lines.count > 1, shaping: runs)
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
    /// Shapes replacement text the way the app does: a unit that already ran to
    /// several lines is rebroken to its own column width.
    static func runs(for unit: TextUnit, text: String) -> [ShapedRun]? {
        // Mirrors the app: every style of the unit is carried onto the new
        // text, and each gets a face that can draw its own characters.
        let carried = ShapedStyleCarrier.carry(unit: unit, newText: text)
        let nominal = carried.styles[carried.dominant].size
        var faces: [EmbeddedFontBuilder.StyledFace] = []
        for (i, style) in carried.styles.enumerated() {
            let own = carried.text(ofStyle: i, in: text)
            guard let face = FallbackFontProvider.embeddable(covering: own.isEmpty ? " " : own, preferring: style.fontName) else { return nil }
            faces.append(.init(face: face, sizeScale: nominal > 0 ? style.size / nominal : 1))
        }
        let column = (unit.bounds.maxX - unit.bounds.minX) / max(nominal, 1) * 1000
        return EmbeddedFontBuilder.shapedLines(faces: faces, text: text, faceOfScalar: carried.faceOfScalar,
                                               width: unit.lines.count > 1 ? column : nil)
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
                guard let runs = Self.runs(for: unit, text: text) else { noFace += 1; continue }
                let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                     maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
                let indices = unit.objectIndices
                let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: data); defer { doc.close() }
                    return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                                unitBounds: bounds, newText: text,
                                                alignment: .left, wrapsLines: unit.lines.count > 1, shaping: runs)
                }
                if let outcome {
                    applied += 1
                    #expect(outcome.data.starts(with: data), "\(document.name): the original bytes were rewritten")
                } else {
                    declined += 1
                    let reason = await PDFiumDocument.lastSpliceDecline ?? "?"
                    reasons[String(reason.prefix(200)), default: 0] += 1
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
                guard let runs = Self.runs(for: unit, text: text) else { continue }
                let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                     maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
                let indices = unit.objectIndices
                let current = edited
                // Each edit chains onto the last, as it would in the app.
                let outcome = try? await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                    let doc = try PDFiumDocument(data: current); defer { doc.close() }
                    return try doc.splicingUnit(originalData: current, pageIndex: 0, objectIndices: indices,
                                                unitBounds: bounds, newText: text,
                                                alignment: .left, wrapsLines: unit.lines.count > 1, shaping: runs)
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

/// Paragraphs, not just lines. A shaped paragraph has to be broken into lines
/// again when it is rewritten, and only the language knows where it may break —
/// Thai is written without spaces at all.
@Suite(.serialized)
struct ShapedParagraphTests {

    static let paragraphs: [(name: String, family: String, text: String, longer: String)] = [
        ("arabic", "GeezaPro",
         "هذا نص عربي طويل يمتد على عدة أسطر في الصفحة",
         "هذا نص عربي طويل جدا يمتد على عدة أسطر في الصفحة ويحتوي على كلمات كثيرة تجعله أطول من قبل"),
        ("hindi", "DevanagariSangamMN",
         "यह एक लंबा हिन्दी वाक्य है जो कई पंक्तियों में फैला हुआ है",
         "यह एक बहुत लंबा हिन्दी वाक्य है जो कई पंक्तियों में फैला हुआ है और इसमें बहुत सारे शब्द हैं"),
        ("thai", "Thonburi",
         "นี่คือข้อความภาษาไทยที่ยาวและกระจายอยู่หลายบรรทัด",
         "นี่คือข้อความภาษาไทยที่ยาวมากและกระจายอยู่หลายบรรทัดและมีคำมากมายอยู่ในนั้น"),
    ]

    /// Draws the text as a wrapped paragraph, so the page really has several
    /// lines to replace rather than one.
    static func wrappedPage(_ text: String, family: String, width: Double) -> Data {
        var lines: [(String, String)] = []
        var remaining = Substring(text)
        // Rough break for the fixture only; the editor's own breaking is what
        // the test is about.
        while !remaining.isEmpty {
            let take = remaining.prefix(22)
            let cut = take.lastIndex(of: " ") ?? take.endIndex
            let piece = remaining[remaining.startIndex..<cut]
            lines.append((String(piece), family))
            remaining = remaining[cut...].drop { $0 == " " }
            if lines.count > 8 { break }
        }
        return ComplexScriptFixture.page(lines, size: CGSize(width: 320, height: 300), leading: 23)
    }

    @Test
    func aParagraphIsRebrokenIntoLines() async throws {
        for sample in Self.paragraphs {
            let data = Self.wrappedPage(sample.text, family: sample.family, width: 240)
            let model = try await modelPage(data).model
            guard let unit = model.units.max(by: { $0.lines.count < $1.lines.count }), unit.lines.count > 1 else {
                Issue.record(Comment(rawValue: "\(sample.name): the fixture didn't make a paragraph"))
                continue
            }
            guard let face = FallbackFontProvider.embeddable(covering: sample.longer,
                                                             preferring: unit.dominantFontName) else {
                Issue.record(Comment(rawValue: "\(sample.name): no face")); continue
            }
            let fontSize = unit.lines.first?.fontSize ?? 12
            let column = (unit.bounds.maxX - unit.bounds.minX) / max(fontSize, 1) * 1000
            guard let runs = EmbeddedFontBuilder.shapedParagraph(for: face, text: sample.longer, width: column) else {
                Issue.record(Comment(rawValue: "\(sample.name): shaping the paragraph failed")); continue
            }
            let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                 maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
            let indices = unit.objectIndices
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                            unitBounds: bounds, newText: sample.longer,
                                            alignment: .left, wrapsLines: true, shaping: runs)
            }
            let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
            print("PARA \(sample.name): was \(unit.lines.count) lines, now \(runs.count) "
                  + "(\(runs.map { $0.text.count }.map(String.init).joined(separator: "/")) chars) "
                  + (outcome == nil ? "declined [\(reason)]" : "applied, lineDelta \(outcome!.lineDelta)"))
            #expect(runs.count > 1, Comment(rawValue: "\(sample.name): the paragraph wasn't broken into lines"))
            #expect(outcome != nil, Comment(rawValue: "\(sample.name): \(reason)"))
            guard let outcome else { continue }
            #expect(outcome.data.starts(with: data), "the original bytes were rewritten")
            // Every line must read back as it was broken.
            let read = try await PDFiumActor.run { () -> [String] in
                let doc = try PDFiumDocument(data: outcome.data); defer { doc.close() }
                guard let p = FPDF_LoadPage(doc.rawHandle, 0) else { return [] }
                defer { FPDF_ClosePage(p) }
                var out: [String] = []
                for i in 0..<Int(FPDFPage_CountObjects(p)) {
                    guard let o = FPDFPage_GetObject(p, Int32(i)), FPDFPageObj_GetType(o) == FPDF_PAGEOBJ_TEXT else { continue }
                    let t = doc.roundTripText(page: p, object: o).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { out.append(t) }
                }
                return out
            }
            #expect(read.count == runs.count, Comment(rawValue: "\(sample.name): read \(read.count) lines, wrote \(runs.count)"))
        }
    }
}

extension RealShapedDocumentTests {
    /// Rewrites a paragraph with the very text it already holds. Nothing should
    /// move: same words, same breaks, same number of lines. It is the sharpest
    /// check there is that the old text is fully removed and the new text lands
    /// where the old one was, because any slip shows up as doubled glyphs.
    @Test
    func rewritingAParagraphWithItsOwnTextChangesNothingVisible() async throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shaped-roundtrip")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for document in Self.documents {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: document.path)) else { continue }
            let model = try await modelPage(data).model
            let paragraphs = model.units.filter { $0.shapedScript != nil && $0.editable && $0.lines.count > 1 }
            guard let unit = paragraphs.max(by: { $0.lines.count < $1.lines.count }) else {
                print("ROUNDTRIP \(document.name): no shaped paragraph on page 1"); continue
            }
            let text = unit.flowingText
            guard let runs = Self.runs(for: unit, text: text) else {
                Issue.record(Comment(rawValue: "\(document.name): no face")); continue
            }
            let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                                 maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
            let indices = unit.objectIndices
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                            unitBounds: bounds, newText: text,
                                            alignment: .left, wrapsLines: true, shaping: runs)
            }
            let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
            print("ROUNDTRIP \(document.name): \(unit.lines.count) lines → \(runs.count) "
                  + (outcome == nil ? "declined [\(reason)]" : "applied"))
            guard let outcome else { continue }
            // Reflowing the same words at the same width should give the same
            // number of lines; more or fewer means the breaking disagrees with
            // the typesetter that made the document, which is worth knowing.
            #expect(abs(runs.count - unit.lines.count) <= 1,
                    Comment(rawValue: "\(document.name): \(unit.lines.count) lines became \(runs.count)"))
            // A paragraph that opened in bold and continued in regular must
            // come back with both faces, not flattened to one.
            let fontsBefore = Set(unit.lines.flatMap { $0.runs.map(\.fontName) }.filter { !$0.isEmpty })
            let after = try await modelPage(outcome.data).model
            let rewritten = after.units.filter { $0.bounds.midY < unit.bounds.maxY + 2 && $0.bounds.midY > unit.bounds.minY - 2 }
            let fontsAfter = Set(rewritten.flatMap { $0.lines.flatMap { $0.runs.map(\.fontName) } }.filter { !$0.isEmpty })
            print("ROUNDTRIP \(document.name): fonts before \(fontsBefore.sorted()) after \(fontsAfter.sorted())")
            if fontsBefore.count > 1 {
                #expect(fontsAfter.count >= 2, Comment(rawValue: "\(document.name): \(fontsBefore.count) faces became \(fontsAfter.count)"))
            }
            for (label, bytes) in [("before", data), ("after", outcome.data)] {
                guard let image = try await PDFiumActor.run({ () -> SendableImage? in
                    let doc = try PDFiumDocument(data: bytes); defer { doc.close() }
                    return try? doc.renderPage(at: 0, pixelWidth: 1000, pixelHeight: 1294, scale: 2)
                })?.cgImage else { continue }
                let url = dir.appendingPathComponent("\(document.name)-\(label).png")
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        print("ROUNDTRIP wrote to \(dir.path)")
    }
}

extension RealShapedDocumentTests {
    /// A path that only sets a clip is never painted, so it is not a line on
    /// the page and must not keep two lines of text from being read as one
    /// paragraph. Converters emit one of these per line; taking them for rules
    /// left these documents with no paragraphs at all, only loose lines.
    @Test
    func clippingPathsAreNotRules() async throws {
        for document in Self.documents {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: document.path)) else { continue }
            let page = try await modelPage(data)
            let paragraphs = page.model.units.filter { $0.lines.count > 1 }
            let rules = page.raw.paths.flatMap(\.horizontalRules)
            print("PARAGRAPHS \(document.name): units=\(page.model.units.count) paragraphs=\(paragraphs.count) rules=\(rules.count)")
            #expect(!paragraphs.isEmpty,
                    Comment(rawValue: "\(document.name): \(page.model.units.count) units and not one paragraph among them"))
            // A page of running text has a handful of real rules at most.
            #expect(rules.count < page.model.units.count,
                    Comment(rawValue: "\(document.name): \(rules.count) rules for \(page.model.units.count) units"))
        }
    }
}

extension RealShapedDocumentTests {
    /// Which face replaces the document's own. An edit that silently changes
    /// the weight is obvious on the page even when every glyph is correct.
    @Test
    func theReplacementFaceMatchesTheOriginal() async throws {
        for document in Self.documents {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: document.path)) else { continue }
            let model = try await modelPage(data).model
            let paragraphs = model.units.filter { $0.shapedScript != nil && $0.lines.count > 1 }
            guard let unit = paragraphs.max(by: { $0.lines.count < $1.lines.count }),
                  let run = unit.lines.first?.runs.first else { continue }
            let chosen = FallbackFontProvider.embeddable(covering: unit.flowingText, preferring: unit.dominantFontName)
            print("FACE \(document.name): first “\(run.fontName)” dominant “\(unit.dominantFontName ?? "-")” mixed=\(unit.hasMixedFonts) "
                  + "→ “\(chosen?.postScriptName ?? "none")” (\(chosen?.family ?? "-"), \(chosen.map { String(describing: $0.source) } ?? "-"))")
            // These paragraphs open with a bold heading and continue in
            // regular. Taking the style from the first run would set the whole
            // of them bold, which is plain to see on the page.
            let dominantIsBold = (unit.dominantFontName ?? "").lowercased().contains("bold")
            let chosenIsBold = (chosen?.postScriptName ?? "").lowercased().contains("bold")
            #expect(chosenIsBold == dominantIsBold,
                    Comment(rawValue: "\(document.name): “\(unit.dominantFontName ?? "-")” was replaced by “\(chosen?.postScriptName ?? "-")”"))
            #expect(unit.dominantFontName != run.fontName,
                    Comment(rawValue: "\(document.name): first and dominant font agree, so this proves nothing"))
        }
    }
}

/// What happens when one unit is set in more than one style. A shaped run is
/// written in a single face at a single size, so which one is chosen matters:
/// taking it from whichever run comes first sets a whole paragraph in the
/// style of its opening word.
@Suite(.serialized)
struct ShapedMixedStyleTests {

    /// A line that opens with a large word and continues much smaller.
    static func mixedSizeLine() -> Data {
        ComplexScriptFixture.mixedPage([
            [("مهم ", "GeezaPro", 22), ("هذا نص عربي عادي يتبع العنوان", "GeezaPro", 11)],
            [("هذا سطر ثان من النص العادي بنفس الحجم", "GeezaPro", 11)],
            [("وهذا سطر ثالث من النص العادي أيضا هنا", "GeezaPro", 11)],
        ])
    }

    @Test
    func theSizeComesFromMostOfTheTextNotTheFirstWord() async throws {
        let data = Self.mixedSizeLine()
        let model = try await modelPage(data).model
        guard let unit = model.units.max(by: { $0.lines.count < $1.lines.count }) else {
            Issue.record("no unit"); return
        }
        let sizes = unit.lines.flatMap { $0.runs.map { r in (r.fontSize, r.text.count) } }
        print("MIXEDSIZE: lines=\(unit.lines.count) runs=\(sizes.map { "\(Int($0.0))×\($0.1)" }.joined(separator: " "))")
        guard let runs = RealShapedDocumentTests.runs(for: unit, text: unit.flowingText) else {
            Issue.record("shaping declined"); return
        }
        let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                             maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        let indices = unit.objectIndices
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                        unitBounds: bounds, newText: unit.flowingText,
                                        alignment: .left, wrapsLines: true, shaping: runs)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        guard let outcome else {
            Issue.record(Comment(rawValue: "declined: \(reason)")); return
        }
        // What size did the rewritten text actually come out at?
        let written = try await modelPage(outcome.data).model
        let fresh = written.units.flatMap { $0.lines.flatMap { $0.runs.map(\.fontSize) } }
        let common = Dictionary(grouping: fresh, by: { Int($0.rounded()) }).max { $0.value.count < $1.value.count }?.key ?? 0
        print("MIXEDSIZE: rewritten sizes \(Set(fresh.map { Int($0.rounded()) }).sorted()) most common \(common)")
        #expect(common == 11, Comment(rawValue: "the text came back at \(common)pt, not the 11pt most of it was set in"))
    }
}

/// Text on a rotated page. The editor refuses it outright, which is awkward
/// given the app's own Page menu is what rotates pages. The question this
/// answers is whether the refusal is really about the splicer — which works in
/// page space, where rotation changes nothing — or only about the editor's
/// geometry on screen.
@Suite(.serialized)
struct RotatedPageTextTests {

    /// A page drawn sideways and set upright by its own /Rotate — a scan of a
    /// landscape sheet. Its text reads normally on screen, so the question is
    /// what the model has to add up to know that.
    @Test
    func measureScreenAngleOfTextOnTurnedPages() async throws {
        for (drawn, rotate) in [(1, 1), (1, 3), (3, 1), (3, 3), (0, 0)] {
            let flat = ComplexScriptFixture.turnedPage("Hello world|Second line", quarterTurns: drawn)
            let data = rotate == 0 ? flat
                : try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: rotate), to: try PDFFile(data: flat))
            let raw = try await modelPage(data).raw
            let angles = Set(raw.chars.filter { !$0.isGenerated }.map { Int((($0.angle * 180 / .pi).rounded() + 360)) % 360 })
            print("TURNED drawn=\(drawn * 90)° rotate=\(rotate * 90)°: pageRotation=\(raw.rotation) glyphAngles=\(angles.sorted()) "
                  + "sum=\(angles.map { ($0 + raw.rotation * 90) % 360 }.sorted()) "
                  + "diff=\(angles.map { (($0 - raw.rotation * 90) % 360 + 360) % 360 }.sorted())")
        }
    }

    @Test
    func theSplicerDoesNotCareThatThePageIsRotated() async throws {
        for quarterTurns in [1, 2, 3] {
            let flat = FixturePDF.invoice()
            let rotated = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: quarterTurns),
                                                   to: try PDFFile(data: flat))
            let model = try await modelPage(rotated).model
            let refused = model.units.filter { !$0.editable }
            let reasons = Set(refused.compactMap(\.notEditableReason))
            // Find the same cell the flat fixture's tests edit.
            guard let cell = model.units.first(where: { $0.text == "R1C1" }),
                  let index = cell.primaryObjectIndex else {
                print("ROTATED \(quarterTurns * 90)°: no R1C1 unit among \(model.units.count)")
                Issue.record(Comment(rawValue: "\(quarterTurns * 90)°: the page didn't model"))
                continue
            }
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                let doc = try PDFiumDocument(data: rotated); defer { doc.close() }
                return try doc.splicingTextObject(originalData: rotated, pageIndex: 0, objectIndex: index,
                                                  newText: "R2C2", alignment: .left)
            }
            print("ROTATED \(quarterTurns * 90)°: units=\(model.units.count) refused=\(refused.count) "
                  + "reasons=\(reasons.map { String($0.prefix(40)) }.joined(separator: " | ")) "
                  + "splice=\(outcome.map { $0.coverageSatisfied ? "applied" : "uncovered" } ?? "declined")")
            #expect(outcome?.coverageSatisfied == true,
                    Comment(rawValue: "\(quarterTurns * 90)°: the splicer refused a rotated page"))
        }
    }
}

extension RotatedPageTextTests {
    /// A sheet scanned sideways and set upright by its own /Rotate reads
    /// normally on screen, and it is tempting to offer its text for editing on
    /// that basis. It doesn't work: the splicers lay a line out along the
    /// page's x axis, and this text runs at an angle to it, so every path
    /// refuses at the last step. The refusal belongs up front, where it can be
    /// explained, rather than after the reader has typed.
    @Test
    func textDrawnAtAnAngleIsRefusedByEverySplicer() async throws {
        for (drawn, rotate) in [(1, 3), (3, 1)] {
            let sideways = ComplexScriptFixture.turnedPage("Hello world|Second line", quarterTurns: drawn)
            let data = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: rotate),
                                                to: try PDFFile(data: sideways))
            let model = try await modelPage(data).model
            #expect(model.units.allSatisfy { !$0.editable },
                    Comment(rawValue: "drawn \(drawn * 90)°: text at an angle was offered for editing"))

            // And prove the refusal is warranted, not merely cautious.
            let box = PDFiumDocument.PageRect(minX: 0, minY: 0, maxX: 400, maxY: 300)
            let indices = model.units.flatMap(\.objectIndices)
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                            unitBounds: box, newText: "Hello world",
                                            alignment: .left, wrapsLines: false)
            }
            #expect(outcome == nil, Comment(rawValue: "drawn \(drawn * 90)°: the unit splice claimed it could do this"))
        }
    }

    /// Upright content on a page the reader has turned still reads sideways on
    /// screen, and is still refused.
    @Test
    func textTurnedSidewaysOnScreenIsStillRefused() async throws {
        let flat = FixturePDF.invoice()
        let turned = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: 1), to: try PDFFile(data: flat))
        let model = try await modelPage(turned).model
        #expect(model.units.allSatisfy { !$0.editable }, "sideways text was offered for editing")
        #expect(model.units.compactMap(\.notEditableReason).allSatisfy { $0.contains("rotated page") })
    }
}

/// A shaped line set in more than one face. The lead word is bold and the
/// rest regular; after a rewrite the lead word must still be bold, and the
/// regular text still regular, with both faces embedded.
@Suite(.serialized)
struct ShapedMultiFaceTests {

    static let lead = "مهم"
    static let rest = " هذا نص عربي عادي يتبع العنوان"

    @Test
    func aBoldLeadInSurvivesARewrite() async throws {
        let data = ComplexScriptFixture.mixedPage([
            [(Self.lead, "GeezaPro-Bold", 12), (Self.rest, "GeezaPro", 12)],
        ])
        let model = try await modelPage(data).model
        guard let unit = model.units.first(where: { $0.text.contains("مهم") }) else { Issue.record("no unit"); return }
        let fontsBefore = Set(unit.lines.flatMap { $0.runs.map(\.fontName) })
        print("MULTIFACE before: fonts=\(fontsBefore.sorted())")

        // New text: the same lead word, different body. Each scalar names its face.
        let newRest = " نص جديد بعد العنوان الغامق"
        let text = Self.lead + newRest
        let faceOfScalar = Array(repeating: 1, count: Self.lead.unicodeScalars.count)
            + Array(repeating: 0, count: newRest.unicodeScalars.count)
        guard let regular = FallbackFontProvider.embeddable(forFontName: "GeezaPro"),
              let bold = FallbackFontProvider.embeddable(forFontName: "GeezaPro-Bold") else { Issue.record("faces"); return }
        guard let runs = EmbeddedFontBuilder.shapedLines(
            faces: [.init(face: regular), .init(face: bold)], text: text, faceOfScalar: faceOfScalar, width: nil) else {
            Issue.record("shaping declined"); return
        }
        #expect(runs.count == 1)
        #expect(Set(runs[0].glyphs.map(\.face)) == [0, 1], "both faces should be used")

        let bounds = PDFiumDocument.PageRect(minX: unit.bounds.minX, minY: unit.bounds.minY,
                                             maxX: unit.bounds.maxX, maxY: unit.bounds.maxY)
        let indices = unit.objectIndices
        let outcome = try await PDFiumActor.run { () -> PDFiumDocument.UnitSpliceOutcome? in
            let doc = try PDFiumDocument(data: data); defer { doc.close() }
            return try doc.splicingUnit(originalData: data, pageIndex: 0, objectIndices: indices,
                                        unitBounds: bounds, newText: text, alignment: .right, wrapsLines: false, shaping: runs)
        }
        let reason = await PDFiumDocument.lastSpliceDecline ?? "-"
        guard let outcome else { Issue.record(Comment(rawValue: "declined: \(reason)")); return }
        #expect(outcome.data.starts(with: data))

        // What came out: the rewritten line should carry two fonts, bold on
        // the lead word, and read back as what was written.
        let after = try await modelPage(outcome.data).model
        guard let rewritten = after.units.first(where: { $0.text.contains("مهم") }) else { Issue.record("rewritten unit missing"); return }
        let fontsAfter = rewritten.lines.flatMap { $0.runs.map { ($0.fontName, $0.text) } }
        print("MULTIFACE after: " + fontsAfter.map { "\($0.0):“\($0.1.prefix(10))”" }.joined(separator: " | "))
        let names = Set(fontsAfter.map(\.0))
        #expect(names.count == 2, Comment(rawValue: "expected two faces, got \(names.sorted())"))
        #expect(names.contains { $0.contains("Bold") }, "the bold face is gone")
        let boldText = fontsAfter.filter { $0.0.contains("Bold") }.map(\.1).joined()
        #expect(boldText.contains("مهم"), Comment(rawValue: "bold covers “\(boldText)”, not the lead word"))
        #expect(rewritten.text.replacingOccurrences(of: " ", with: "") == text.replacingOccurrences(of: " ", with: ""),
                Comment(rawValue: "read back “\(rewritten.text)”"))
    }
}
