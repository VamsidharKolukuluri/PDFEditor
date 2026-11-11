import FontMatch
import SwiftUI

@main
struct PDFEditorApp: App {
    init() {
        // Re-register any previously downloaded fonts for this process.
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.pdfeditor"
        GoogleFontsDownloader.registerDownloadedFonts(bundleID: bundleID)
    }

    var body: some Scene {
        DocumentGroup(newDocument: { PDFDocumentModel() }) { configuration in
            DocumentView(document: configuration.document, fileURL: configuration.fileURL)
        }
        .commands {
            ViewerCommands()
        }
    }
}

/// Menu commands for zoom and inspect, driven by the focused document's viewer.
struct ViewerCommands: Commands {
    @FocusedValue(\.viewerState) private var viewer
    @FocusedValue(\.exportPDF) private var export

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Button("Export as PDF…") { export?.perform() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(export == nil)
        }
        CommandGroup(after: .undoRedo) {
            Divider()
            Button("Apply Edit") { viewer?.pendingEditCommand = .apply }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!(viewer?.isEditing ?? false))
            Button("Cancel Edit") { viewer?.pendingEditCommand = .cancel }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(!(viewer?.isEditing ?? false))
            Divider()
            Button("Duplicate") { viewer?.pendingArrangeCommand = .duplicate }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(viewer?.selection == nil)
            Button("Delete Selection") { viewer?.pendingArrangeCommand = .delete }
                .disabled(viewer?.selection == nil)
            Button("Bring to Front") { viewer?.pendingArrangeCommand = .bringToFront }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(viewer?.selection == nil)
            Button("Send to Back") { viewer?.pendingArrangeCommand = .sendToBack }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(viewer?.selection == nil)
        }
        CommandGroup(after: .newItem) {
            Button("Insert Pages from PDF…") { viewer?.pendingPageImport = true }
                .disabled(viewer == nil)
        }
        CommandMenu("Page") {
            Button("Rotate Left") { viewer?.pendingPageCommand = .rotateLeft }
                .keyboardShortcut("[", modifiers: .command)
            Button("Rotate Right") { viewer?.pendingPageCommand = .rotateRight }
                .keyboardShortcut("]", modifiers: .command)
            Divider()
            Button("Insert Blank Page") { viewer?.pendingPageCommand = .insertBlankAfter }
            Button("Delete Page") { viewer?.pendingPageCommand = .delete }
            Divider()
            Button("Move Page Up") { viewer?.pendingPageCommand = .moveUp }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Move Page Down") { viewer?.pendingPageCommand = .moveDown }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
        }
        CommandGroup(replacing: .help) {
            Button("Editing Guide") { EditingGuideWindow.show() }
                .keyboardShortcut("?", modifiers: .command)
        }
        CommandGroup(after: .toolbar) {
            Button("Zoom In") { viewer?.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(viewer == nil)
            Button("Zoom Out") { viewer?.zoomOut() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(viewer == nil)
            Button("Actual Size") { viewer?.actualSize() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(viewer == nil)
            Button("Fit Width") { viewer?.fitWidth() }
                .keyboardShortcut("9", modifiers: .command)
                .disabled(viewer == nil)

            Divider()

            Button(showingDetected ? "Hide Detected Objects" : "Show Detected Objects") {
                viewer?.showDetectedObjects.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(viewer == nil)
        }
    }

    private var showingDetected: Bool {
        viewer?.showDetectedObjects ?? false
    }
}
