import EditorCore
import PDFiumKit
import SwiftUI
import UniformTypeIdentifiers

/// The floating panel shown for an Arrange-mode selection: what it is, its
/// size, and for shapes the fill / stroke / line-width controls.
struct ShapeStylePanel: View {
    let selection: ArrangeSelection
    let onRestyle: (PDFiumDocument.ObjectRestyle) -> Void
    let onDelete: () -> Void
    var onReplaceImage: ((Data) -> Void)? = nil

    @State private var fill: Color = .clear
    @State private var stroke: Color = .black
    @State private var lineWidth: Double = 1
    @State private var hasFill = false
    @State private var hasStroke = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(selection.title).font(.headline)
                Spacer()
                Text(sizeText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if selection.kind == .shape && selection.members.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                    GridRow {
                        Toggle("Fill", isOn: $hasFill).toggleStyle(.checkbox)
                        ColorPicker("", selection: $fill, supportsOpacity: false).labelsHidden().disabled(!hasFill)
                    }
                    GridRow {
                        Toggle("Stroke", isOn: $hasStroke).toggleStyle(.checkbox)
                        ColorPicker("", selection: $stroke, supportsOpacity: false).labelsHidden().disabled(!hasStroke)
                    }
                    GridRow {
                        Text("Line width")
                        HStack(spacing: 4) {
                            TextField("", value: $lineWidth, format: .number.precision(.fractionLength(0...2)))
                                .frame(width: 48).textFieldStyle(.roundedBorder).disabled(!hasStroke)
                            Text("pt").foregroundStyle(.secondary)
                            Stepper("", value: $lineWidth, in: 0.1...50, step: 0.5).labelsHidden().disabled(!hasStroke)
                        }
                    }
                }
                HStack {
                    Button("Apply Style") { apply() }.keyboardShortcut(.defaultAction)
                    Spacer()
                    Button(role: .destructive) { onDelete() } label: { Label("Delete", systemImage: "trash") }
                }
            } else {
                Text(hint).font(.caption).foregroundStyle(.secondary)
                HStack {
                    if selection.kind == .image, let onReplaceImage {
                        Button { chooseImage(onReplaceImage) } label: { Label("Replace Image…", systemImage: "photo.on.rectangle") }
                    }
                    Spacer()
                    Button(role: .destructive) { onDelete() } label: { Label("Delete", systemImage: "trash") }
                }
            }
        }
        .padding(12)
        .frame(width: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding(12)
        .onAppear(perform: load)
        .onChange(of: selection) { _, _ in load() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(selection.title))
    }

    private var sizeText: String {
        let w = selection.bounds.maxX - selection.bounds.minX, h = selection.bounds.maxY - selection.bounds.minY
        return String(format: "%.1f × %.1f pt", w, h)
    }

    private var hint: String {
        switch selection.kind {
        case _ where !selection.members.isEmpty: return String(localized: "Drag to move everything together; handles scale the group. ⇧-click adds or removes items.")
        case .text: return String(localized: "Drag to move. Corner handles scale the text.")
        case .image, .form: return String(localized: "Drag to move. Handles resize; ⇧ keeps the aspect ratio.")
        case .shape: return ""
        }
    }

    private func chooseImage(_ handler: @escaping (Data) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .tiff, .heic, .gif, .bmp]
        panel.allowsMultipleSelection = false
        guard let window = NSApp.keyWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
            handler(data)
        }
    }

    private func load() {
        hasFill = selection.fillColor != nil
        hasStroke = selection.strokeColor != nil
        if let f = selection.fillColor { fill = Color(red: f.r, green: f.g, blue: f.b) }
        if let st = selection.strokeColor { stroke = Color(red: st.r, green: st.g, blue: st.b) }
        lineWidth = selection.lineWidth ?? 1
    }

    private func apply() {
        var restyle = PDFiumDocument.ObjectRestyle()
        if hasFill, let c = NSColor(fill).usingColorSpace(.sRGB) {
            restyle.fill = RawColor(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: 1)
        }
        if hasStroke, let c = NSColor(stroke).usingColorSpace(.sRGB) {
            restyle.stroke = RawColor(r: c.redComponent, g: c.greenComponent, b: c.blueComponent, a: 1)
            restyle.lineWidth = lineWidth
        }
        guard !restyle.isEmpty else { return }
        onRestyle(restyle)
    }
}
