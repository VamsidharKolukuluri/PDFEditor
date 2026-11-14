import CPDFium
import Foundation
import Testing
@testable import EditorCore
@testable import PDFiumKit
@testable import PDFSyntax

/// Everything PDFium does goes through one global actor, because the library
/// isn't thread-safe. An edit therefore shares a queue with every page being
/// drawn. What has to hold is that mixing the two is safe and that an edit
/// still comes out right; how long it waits depends on the machine, and
/// asserting a number here would only produce a test that fails when the
/// machine is busy. Measured by hand instead: an edit behind eight full-page
/// renders of a dense licence took 91ms against 7ms on a quiet machine.
@Suite(.serialized)
struct ResponsivenessTests {

    static let dense: Data? = try? Data(contentsOf: URL(fileURLWithPath:
        "/Library/Documentation/License.lpdf/Contents/Resources/ar.lproj/License.pdf"))

    @Test
    func editsStayCorrectWhilePagesAreBeingDrawn() async throws {
        let data = FixturePDF.invoice()
        let model = try await modelPage(data).model
        let cell = try #require(model.units.first { $0.text == "R1C1" })
        let index = try #require(cell.primaryObjectIndex)
        let dense = Self.dense ?? data

        // Keep the actor busy drawing while edits are applied through it.
        async let renders: Void = {
            await withTaskGroup(of: Void.self) { group in
                for page in 0..<8 {
                    group.addTask {
                        _ = try? await PDFiumActor.run { () -> Int in
                            let doc = try PDFiumDocument(data: dense); defer { doc.close() }
                            _ = try? doc.renderPage(at: page, pixelWidth: 1600, pixelHeight: 2070, scale: 2)
                            return 0
                        }
                    }
                }
            }
        }()

        var applied = 0
        for round in 0..<6 {
            let text = "R\(round % 3 + 1)C\(round % 3 + 1)"
            let outcome = try await PDFiumActor.run { () -> PDFiumDocument.SpliceOutcome? in
                let doc = try PDFiumDocument(data: data); defer { doc.close() }
                return try doc.splicingTextObject(originalData: data, pageIndex: 0, objectIndex: index,
                                                  newText: text, alignment: .left)
            }
            let result = try #require(outcome, Comment(rawValue: "round \(round): the edit was declined while drawing"))
            #expect(result.coverageSatisfied)
            #expect(result.data.starts(with: data), "round \(round): the original bytes were rewritten")
            // The edit must read back as what was written, drawing or not.
            let read = try await PDFiumActor.run { () -> String in
                let doc = try PDFiumDocument(data: result.data); defer { doc.close() }
                guard let page = FPDF_LoadPage(doc.rawHandle, 0) else { return "" }
                defer { FPDF_ClosePage(page) }
                guard let object = FPDFPage_GetObject(page, Int32(index)) else { return "" }
                return doc.roundTripText(page: page, object: object)
            }
            #expect(read.trimmingCharacters(in: .whitespaces) == text,
                    Comment(rawValue: "round \(round): read back “\(read)”"))
            applied += 1
        }
        await renders
        #expect(applied == 6)
    }
}
