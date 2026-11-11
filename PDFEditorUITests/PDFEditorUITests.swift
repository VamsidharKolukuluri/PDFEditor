import AppKit
import CoreText
import XCTest

/// End-to-end UI test from the brief: open the fixture, click a table cell, type,
/// press Return, and check the page now reads the new text.
final class PDFEditorUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEditTableCellInPlace() throws {
        let fixture = try Self.writeFixture()
        let app = XCUIApplication(bundleIdentifier: "com.example.pdfeditor")
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()

        // DocumentGroup may greet with an Open panel; dismiss it.
        if app.sheets.firstMatch.waitForExistence(timeout: 2) || app.dialogs.firstMatch.exists {
            app.typeKey(.escape, modifierFlags: [])
        }

        // Open the fixture through Launch Services, as Finder would. This grants
        // the sandboxed app access to the file.
        let appURL = try XCTUnwrap(NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.example.pdfeditor").first?.bundleURL)
        let opened = expectation(description: "document opened")
        NSWorkspace.shared.open([fixture], withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, _ in opened.fulfill() }
        wait(for: [opened], timeout: 10)

        // The canvas exposes each text unit to accessibility.
        let cell = app.staticTexts["R2C2"]
        XCTAssertTrue(cell.waitForExistence(timeout: 15), "table cell R2C2 not found")
        cell.click()

        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "in-place editor didn't open")
        field.typeKey("a", modifierFlags: .command)
        field.typeText("C2R2")
        field.typeKey(.return, modifierFlags: [])

        // The edit is applied in the document's own font and the page re-reads.
        XCTAssertTrue(app.staticTexts["C2R2"].waitForExistence(timeout: 15), "edited text not on the page")
        XCTAssertFalse(app.staticTexts["R2C2"].exists, "old text still on the page")
        // Neighbouring cells are untouched.
        XCTAssertTrue(app.staticTexts["R2C1"].exists)
        XCTAssertTrue(app.staticTexts["R2C3"].exists)
    }

    // MARK: - Fixture

    /// A small A4 page: a heading and a ruled 3×3 table whose cells share baselines.
    private static func writeFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("UITestFixture-\(UUID().uuidString).pdf")
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let ctx = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)

        func draw(_ text: String, size: CGFloat, x: CGFloat, y: CGFloat, bold: Bool = false) {
            let font = CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font,
                                          kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1)]
            let line = CTLineCreateWithAttributedString(
                CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary))
            ctx.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, ctx)
        }

        draw("Quarterly Report", size: 24, x: 72, y: 760, bold: true)
        let cols: [CGFloat] = [72, 230, 390]
        for (r, y) in [650, 625, 600].enumerated() {
            for (c, x) in cols.enumerated() {
                draw("R\(r + 1)C\(c + 1)", size: 11, x: x, y: CGFloat(y))
            }
        }
        ctx.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
        ctx.setLineWidth(0.5)
        for y in [665, 640, 615, 590] as [CGFloat] {
            ctx.move(to: CGPoint(x: 60, y: y)); ctx.addLine(to: CGPoint(x: 520, y: y))
        }
        for x in [60, 220, 380, 520] as [CGFloat] {
            ctx.move(to: CGPoint(x: x, y: 590)); ctx.addLine(to: CGPoint(x: x, y: 665))
        }
        ctx.strokePath()
        ctx.endPDFPage()
        ctx.closePDF()
        try (data as Data).write(to: url)
        return url
    }
}
