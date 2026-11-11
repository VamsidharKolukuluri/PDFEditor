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

    /// An attribute as the page effectively sees it, wherever it is stored.
    private func effective(_ key: String, _ page: PDFFile.Page, _ file: PDFFile) -> PDFObject? {
        var node = page.dict
        for _ in 0..<32 {
            if let value = node[key] { return file.resolve(value) }
            guard let parent = node["Parent"]?.referenceValue, let d = file.resolve(.reference(parent)).dictValue else { return nil }
            node = d
        }
        return nil
    }

    private func texts(_ data: Data) throws -> [String] {
        let file = try PDFFile(data: data)
        return try file.pages().map { page in
            let streams = (try? file.contentStreams(of: page)) ?? []
            return String(decoding: streams.first?.data ?? Data(), as: UTF8.self)
        }
    }

    /// Reordering a nested tree flattens it; every page must keep the size,
    /// rotation and resources it used to inherit.
    @Test func inheritedAttributesSurviveFlattening() throws {
        let data = Self.threePages()
        let file = try PDFFile(data: data)
        #expect(try file.pages().count == 3)
        let result = try PageTreeEditor.apply(.reorder([2, 1, 0]), to: file)
        #expect(result.starts(with: data))
        let after = try PDFFile(data: result)
        let pages = try after.pages()
        #expect(pages.count == 3)
        for page in pages {
            #expect(effective("MediaBox", page, after)?.arrayValue?.compactMap { $0.intValue } == [0, 0, 300, 200])
            #expect(effective("Rotate", page, after)?.intValue == 90)
            #expect(page.resources["Font"]?["F1"] != nil)
        }
    }

    /// An operation that changes nothing writes nothing beyond the trailer, and
    /// a rotation touches the rotated page rather than every page.
    @Test func updatesStaySmall() throws {
        let data = Self.threePages()
        let noOp = try PageTreeEditor.apply(.reorder([0, 1, 2]), to: try PDFFile(data: data))
        #expect(noOp.count - data.count < 400, "a no-op reorder added \(noOp.count - data.count) bytes")
        let rotated = try PageTreeEditor.apply(.rotate(IndexSet(integer: 1), quarterTurns: 1), to: try PDFFile(data: data))
        #expect(rotated.count - data.count < 600, "rotating one page added \(rotated.count - data.count) bytes")
        let after = try PDFFile(data: rotated)
        let pages = try after.pages()
        #expect(effective("Rotate", pages[1], after)?.intValue == 180)
        #expect(effective("Rotate", pages[0], after)?.intValue == 90)
        #expect(effective("Rotate", pages[2], after)?.intValue == 90)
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
        let onceFile = try PDFFile(data: once)
        let pages = try onceFile.pages()
        #expect(effective("Rotate", pages[0], onceFile)?.intValue == 180)   // inherited 90 + 90
        #expect(effective("Rotate", pages[1], onceFile)?.intValue == 90)
        // Three more turns comes back to where it started.
        var data2 = once
        for _ in 0..<3 { data2 = try PageTreeEditor.apply(.rotate(IndexSet(integer: 0), quarterTurns: 1), to: try PDFFile(data: data2)) }
        let finalFile = try PDFFile(data: data2)
        #expect(effective("Rotate", try finalFile.pages()[0], finalFile)?.intValue == 90)
    }

    @Test func insertBlankPage() throws {
        let data = Self.threePages()
        let result = try PageTreeEditor.apply(.insertBlank(at: 1, like: 0), to: try PDFFile(data: data))
        let after = try PDFFile(data: result)
        let pages = try after.pages()
        #expect(pages.count == 4)
        let blank = try after.contentStreams(of: pages[1])
        #expect(blank.first?.data.isEmpty ?? true)
        #expect(effective("MediaBox", pages[1], after)?.arrayValue?.compactMap { $0.intValue } == [0, 0, 300, 200])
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

/// Copying pages between documents.
@Suite struct PageImportTests {
    /// A two-page document whose pages use different fonts and a shared one, so
    /// the copy has to follow a real object graph.
    static func source() -> Data {
        var out = Data()
        out.append(Data("%PDF-1.4\n".utf8))
        var offsets: [Int: Int] = [:]
        func object(_ n: Int, _ body: String) {
            offsets[n] = out.count
            out.append(Data("\(n) 0 obj\n\(body)\nendobj\n".utf8))
        }
        func stream(_ n: Int, _ content: String) {
            offsets[n] = out.count
            out.append(Data("\(n) 0 obj\n<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream\nendobj\n".utf8))
        }
        object(1, "<< /Type /Catalog /Pages 2 0 R >>")
        object(2, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 400 300] >>")
        object(3, "<< /Type /Page /Parent 2 0 R /Contents 5 0 R /Resources << /Font << /FA 7 0 R /FShared 9 0 R >> >> >>")
        object(4, "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Resources << /Font << /FB 8 0 R /FShared 9 0 R >> >> >>")
        stream(5, "BT /FA 12 Tf 20 100 Td (Source one) Tj ET")
        stream(6, "BT /FB 14 Tf 30 150 Td (Source two) Tj ET BT /FShared 9 Tf 30 60 Td (shared) Tj ET")
        object(7, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        object(8, "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>")
        object(9, "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>")
        let xref = out.count
        out.append(Data("xref\n0 10\n0000000000 65535 f \n".utf8))
        for n in 1...9 { out.append(Data(String(format: "%010d 00000 n \n", offsets[n] ?? 0).utf8)) }
        out.append(Data("trailer\n<< /Size 10 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
        return out
    }

    private func texts(_ file: PDFFile) throws -> [String] {
        try file.pages().map { page in
            String(decoding: ((try? file.contentStreams(of: page)) ?? []).first?.data ?? Data(), as: UTF8.self)
        }
    }

    @Test func importsAPageWithEverythingItNeeds() throws {
        let destinationData = PageTreeTests.threePages()
        let destination = try PDFFile(data: destinationData)
        let source = try PDFFile(data: Self.source())

        let result = try PageImporter.importing(pages: [1], from: source, into: destination, at: 1)
        #expect(result.starts(with: destinationData), "the destination's bytes were rewritten")

        let after = try PDFFile(data: result)
        let pages = try after.pages()
        #expect(pages.count == 4)
        let contents = try texts(after)
        #expect(contents[0].contains("Page 1"))
        #expect(contents[1].contains("Source two") && contents[1].contains("shared"), Comment(rawValue: contents[1]))
        #expect(contents[2].contains("Page 2") && contents[3].contains("Page 3"))

        // The imported page carries its own resources, resolved in the destination.
        let imported = pages[1]
        #expect(after.resolve(imported.resources["Font"]?["FB"] ?? .null)["BaseFont"]?.nameValue == "Times-Roman")
        #expect(after.resolve(imported.resources["Font"]?["FShared"] ?? .null)["BaseFont"]?.nameValue == "Courier")
        // And its size, which it inherited in the source.
        #expect(after.resolve(imported.dict["MediaBox"] ?? .null).arrayValue?.compactMap { $0.intValue } == [0, 0, 400, 300])
        // The destination's own pages keep theirs (300×200 from its own tree).
        let own = try PDFFile(data: result).pages()[0]
        var node = own.dict
        var box: [Int]? = nil
        for _ in 0..<8 {
            if let value = node["MediaBox"] { box = after.resolve(value).arrayValue?.compactMap { $0.intValue }; break }
            guard let parent = node["Parent"]?.referenceValue, let d = after.resolve(.reference(parent)).dictValue else { break }
            node = d
        }
        #expect(box == [0, 0, 300, 200])
    }

    @Test func importsSeveralPagesAndSharesCopiedObjects() throws {
        let destination = try PDFFile(data: PageTreeTests.threePages())
        let source = try PDFFile(data: Self.source())
        let result = try PageImporter.importing(pages: [0, 1], from: source, into: destination, at: 3)
        let after = try PDFFile(data: result)
        let pages = try after.pages()
        #expect(pages.count == 5)
        let contents = try texts(after)
        #expect(contents[3].contains("Source one") && contents[4].contains("Source two"))
        // The font both source pages shared is copied once, not twice.
        let a = pages[3].resources["Font"]?["FShared"]?.referenceValue
        let b = pages[4].resources["Font"]?["FShared"]?.referenceValue
        #expect(a != nil && a == b, "\(String(describing: a)) vs \(String(describing: b))")
    }

    @Test func refusesAPageThatIsNotThere() throws {
        let destination = try PDFFile(data: PageTreeTests.threePages())
        let source = try PDFFile(data: Self.source())
        #expect(throws: PageImporter.Failure.noSuchPage) {
            try PageImporter.importing(pages: [5], from: source, into: destination, at: 0)
        }
    }
}
