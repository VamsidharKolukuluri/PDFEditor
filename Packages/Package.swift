// swift-tools-version: 6.0
import PackageDescription

// The three logical libraries from the architecture (PDFiumKit, EditorCore,
// FontMatch) live as separate targets in one package. One package keeps the
// binary PDFium dependency and `swift test` wiring simple; the targets stay
// cleanly layered. See DECISIONS.md.
let package = Package(
    name: "PDFEditorKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "PDFiumKit", targets: ["PDFiumKit"]),
        .library(name: "EditorCore", targets: ["EditorCore"]),
        .library(name: "FontMatch", targets: ["FontMatch"]),
        .library(name: "PDFSyntax", targets: ["PDFSyntax"]),
    ],
    targets: [
        .binaryTarget(
            name: "CPDFium",
            path: "../Vendor/PDFium.xcframework"
        ),
        // Pure-Swift PDF file syntax: objects, xref, filters, content streams and
        // incremental updates. No PDFium dependency, so it is testable alone and
        // keeps the "write only what changed" path independent of the renderer.
        .target(
            name: "PDFSyntax"
        ),
        .target(
            name: "PDFiumKit",
            dependencies: ["CPDFium", "PDFSyntax"]
        ),
        .target(
            name: "FontMatch",
            dependencies: ["PDFSyntax"]
        ),
        .target(
            name: "EditorCore",
            dependencies: ["PDFiumKit", "FontMatch"]
        ),
        .testTarget(
            name: "PDFSyntaxTests",
            dependencies: ["PDFSyntax"]
        ),
        .testTarget(
            name: "PDFiumKitTests",
            dependencies: ["PDFiumKit"]
        ),
        .testTarget(
            name: "FontMatchTests",
            dependencies: ["FontMatch"]
        ),
        .testTarget(
            name: "EditorCoreTests",
            dependencies: ["EditorCore", "PDFiumKit", "FontMatch", "PDFSyntax"]
        ),
    ]
)
