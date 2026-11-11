import Foundation
import Testing
@testable import PDFiumKit

@Suite(.serialized)
struct SaveTests {
    @Test
    func saveRoundTrips() async throws {
        let pdf = makeSimplePDF(text: "Round Trip")
        let (reopenedCount, reopenedSize) = try await PDFiumActor.run { () -> (Int, PointSize) in
            let doc = try PDFiumDocument(data: pdf)
            defer { doc.close() }
            let saved = try doc.saveToData()
            #expect(saved.count > 0)
            // Reopen the saved bytes.
            let doc2 = try PDFiumDocument(data: saved)
            defer { doc2.close() }
            return (doc2.pageCount, doc2.pageSize(at: 0))
        }
        #expect(reopenedCount == 1)
        #expect(abs(reopenedSize.width - 595) < 1)
    }
}
