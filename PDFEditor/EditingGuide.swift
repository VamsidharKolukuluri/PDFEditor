import SwiftUI

/// Help › Editing Guide: the gestures and keys of the two editing modes.
struct EditingGuideView: View {
    private let rows: [(String, String)] = [
        ("Edit text", "Click any text. Type; Return applies, Esc cancels, ⇧Return inserts a line break in a paragraph. The toolbar changes family, size, colour and alignment."),
        ("Arrange mode", "Toolbar arrows. Click an image, shape, drawing or text block to select it; ⌥-click selects a whole group; ⇧-click adds or removes items; drag on empty space to rubber-band."),
        ("Move / resize", "Drag to move; it snaps to other objects and to the page, with pink guides — hold ⌘ to drag freely. Handles resize; ⇧ keeps the aspect ratio (text always scales uniformly). Arrow keys nudge 1 pt, ⇧-arrows 10 pt."),
        ("Tables", "Select the table, hover a column or row line and drag it. Cells beside or below the line move with it."),
        ("Shapes", "Double-click a shape to edit its points: drag a point, ⌥-click an edge to add one, select a point and press Delete to remove it. The panel sets fill, stroke and line width."),
        ("Insert", "Toolbar +: Text, Rectangle, Line or Image. Click to place at a default size or drag to size it. Esc drops the tool."),
        ("Images", "Select an image and choose Replace Image… in the panel to swap the picture while keeping its frame."),
        ("Order", "⇧⌘] brings the selection in front of everything else, ⇧⌘[ puts it behind."),
        ("Merge", "File › Insert Pages from PDF… adds another document's pages after the current one."),
        ("Pages", "Page menu, or right-click a thumbnail: rotate (⌘[ / ⌘]), move up or down (⌥⌘↑ / ⌥⌘↓), insert a blank page, delete."),
        ("Keyboard", "In Arrange mode, Tab selects the next object and ⇧Tab the previous one."),
        ("Arabic, Hebrew, Indic and Thai", "Edited through a shaper: the text is reshaped as a whole, so letters join correctly and right-to-left text grows from its right edge. Paragraphs rewrap at the breaks the language calls for."),
        ("Undo", "Every change is one step: ⌘Z / ⇧⌘Z."),
        ("Fidelity", "Edits are written as incremental updates: the original bytes of your file are never rewritten, and protected files stay protected."),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Editing Guide").font(.title2.bold())
                ForEach(rows, id: \.0) { row in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.0).font(.headline)
                        Text(row.1).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 520, height: 560)
    }
}

/// A single shared help window.
@MainActor
enum EditingGuideWindow {
    private static var window: NSWindow?

    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = String(localized: "Editing Guide")
        w.contentView = NSHostingView(rootView: EditingGuideView())
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        window = w
    }
}
