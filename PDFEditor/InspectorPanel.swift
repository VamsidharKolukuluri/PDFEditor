import SwiftUI

/// Floating inspector shown in Inspect mode with the details of the object under
/// the pointer (font, matched font, size, colour and position for text; pixel size
/// and bounds for images).
struct InspectorPanel: View {
    let details: InspectedObject

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(details.title)
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                ForEach(details.rows.indices, id: \.self) { i in
                    GridRow {
                        Text(details.rows[i].label)
                            .foregroundStyle(.secondary)
                        Text(details.rows[i].value)
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                    .font(.caption)
                }
            }
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .padding(12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Inspector: \(details.title)"))
    }
}

/// The focused document's Export as PDF… action, for the File menu.
struct ExportAction {
    let perform: () -> Void
}

struct ExportActionKey: FocusedValueKey {
    typealias Value = ExportAction
}

extension FocusedValues {
    var exportPDF: ExportAction? {
        get { self[ExportActionKey.self] }
        set { self[ExportActionKey.self] = newValue }
    }
}
