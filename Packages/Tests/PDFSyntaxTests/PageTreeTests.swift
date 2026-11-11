import Foundation
import Testing
@testable import PDFSyntax

/// Page operations as incremental updates.
@Suite struct PageTreeTests {
    /// Three pages, each with its own content, under a nested page tree whose
    /// middle node carries an inherited MediaBox and Rotate.
    static func threePages() -> Data {
        var out = Data()
        out.append(Data("%PDF-1.5\n".utf8))
        var offsets: [Int: Int] = [:]
        func object(_ n: Int, _ body: String) {
            offsets[n] = out.count
            out.append(Data("\(n) 0 obj\n\(body)\nendobj\n".utf8))
        }
        object(1, "<< /Type /Catalog /Pages 2 0 R >>")
        object(2, "<< /Type /Pages /Kids [3 0 R] /Count 3 /MediaBox [0 0 300 200] /Rotate 90 >>")
        object(3, "<< /Type /Pages /Parent 2 0 R /Kids [4 0 R 5 0 R 6 0 R] /Count 3 /Resources << /Font << /F1 10 0 R >> >> >>")
        for (i, n) in [4, 5, 6].enumerated() {
            object(n, "<< /Type /Page /Parent 3 0 R /Contents \(n + 3) 0 R >>")
            let content = "BT /F1 12 Tf 20 50 Td (Page \(i + 1)) Tj ET"
            offsets[n + 3] = out.count
            out.append(Data("\(n + 3) 0 obj\n<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream\nendobj\n".utf8))
        }
        object(10, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        let xref = out.count
        let maxObj = 10
        out.append(Data("xref\n0 \(maxObj + 1)\n0000000000 65535 f \n".utf8))
        for n in 1...maxObj {
            if let o = offsets[n] { out.append(Data(String(format: "%010d 00000 n \n", o).utf8)) }
            else { out.append(Data("0000000000 65535 f \n".utf8)) }
        }
        out.append(Data("trailer\n<< /Size \(maxObj + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
        return out
    }

    private func texts(_ data: Data) throws -> [String] {
        let file = try PDFFile(data: data)
        return try file.pages().map { page in
            let streams = (try? file.contentStreams(of: page)) ?? []
            return String(decoding: streams.first?.data ?? Data(), as: UTF8.self)
        }
    }

    @Test func inheritedAttributesSurviveFlattening() throws {
        let data = Self.threePages()
        let file = try PDFFile(data: data)
        #expect(try file.pages().count == 3)
        let result = try PageTreeEditor.apply(.reorder([0, 1, 2]), to: file)
        #expect(result.starts(with: data))
        let after = try PDFFile(data: result)
        let pages = try after.pages()
        #expect(pages.count == 3)
        for page in pages {
            // MediaBox and Rotate came from the grandparent; Resources from the parent.
            #expect(after.resolve(page.dict["MediaBox"] ?? .null).arrayValue?.compactMap { $0.intValue } == [0, 0, 300, 200])
            #expect(page.dict["Rotate"]?.intValue == 90)
            #expect(page.resources["Font"]?["F1"] != nil)
        }
    }

    @Test func deleteKeepsTheOthersIntact() throws {
        let data = Self.threePages()
        let result = try PageTreeEditor.apply(.delete(IndexSet(integer: 1)), to: try PDFFile(data: data))
        let after = try texts(result)
        #expect(after.count == 2)
        #expect(after[0].contains("Page 1") && after[1].contains("Page 3"))
    }

    @Test func reorderMovesContentWithThePage() throws {
        let data = Self.threePages()
        let result = try PageTreeEditor.apply(.reorder([2, 0, 1]), to: try PDFFile(data: data))
        let after = try texts(result)
        #expect(after.map { $0.contains("Page 3") ? 3 : ($0.contains("Page 1") ? 1 : 2) } == [3, 1, 2])
    }

    @Test func rotateAddsQuarterTurnsAndNormalises() throws {
        let data = Self.threePages()
        let once = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: 1), to: try PDFFile(data: data))
        let pages = try PDFFile(data: once).pages()
        #expect(pages[0].dict["Rotate"]?.intValue == 180)   // inherited 90 + 90
        #expect(pages[1].dict["Rotate"]?.intValue == 90)
        // Three more turns comes back to where it started.
        var data2 = once
        for _ in 0..<3 { data2 = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: 1), to: try PDFFile(data: data2)) }
        #expect(try PDFFile(data: data2).pages()[0].dict["Rotate"]?.intValue == 90)
    }

    @Test func insertBlankPage() throws {
        let data = Self.threePages()
        let result = try PageTreeEditor.apply(.insertBlank(at: 1, like: 0), to: try PDFFile(data: data))
        let after = try PDFFile(data: result)
        let pages = try after.pages()
        #expect(pages.count == 4)
        let blank = try after.contentStreams(of: pages[1])
        #expect(blank.first?.data.isEmpty ?? true)
        #expect(after.resolve(pages[1].dict["MediaBox"] ?? .null).arrayValue?.compactMap { $0.intValue } == [0, 0, 300, 200])
        #expect(try texts(result)[2].contains("Page 2"))
    }

    @Test func removingEveryPageIsRefused() throws {
        let file = try PDFFile(data: Self.threePages())
        #expect(throws: PageTreeEditor.Failure.wouldRemoveEveryPage) {
            try PageTreeEditor.apply(.delete(IndexSet(0..<3)), to: file)
        }
        #expect(throws: PageTreeEditor.Failure.badIndex) {
            try PageTreeEditor.apply(.reorder([0, 1]), to: file)
        }
    }
}
