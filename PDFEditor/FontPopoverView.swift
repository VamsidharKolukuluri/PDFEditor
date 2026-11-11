import FontMatch
import SwiftUI

/// Content of the font popover opened from the editing badge. Explains the PDF's
/// font, what it asks for, the reason for the current choice, and lists the
/// options with status dots — the original disabled (with the characters it
/// lacks) when it can't be used — offering a download when a better font exists.
struct FontPopoverView: View {
    let report: FontReport
    /// Downloads the family; returns an error message, or nil on success.
    let onDownload: (String) async -> String?
    @State private var downloading: String?
    @State private var downloadError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(report.originalName)
                .font(.headline)
            Text("Asks for \(report.asksFor)")
                .font(.callout).foregroundStyle(.secondary)
            Text(report.currentReason)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            ForEach(report.options) { option in
                HStack(spacing: 8) {
                    Circle().fill(color(for: option.source)).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(option.family)
                            .foregroundStyle(option.available ? .primary : .secondary)
                        Text(label(for: option))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let downloadFamily = option.downloadFamily {
                        if downloading == downloadFamily {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Download") { startDownload(downloadFamily) }
                                .controlSize(.small)
                        }
                    }
                }
            }

            if let downloadError {
                Text(downloadError).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private func startDownload(_ family: String) {
        downloading = family
        downloadError = nil
        Task {
            let error = await onDownload(family)
            downloading = nil
            downloadError = error
        }
    }

    private func label(for option: FontOption) -> String {
        if let note = option.missingNote { return note }
        switch option.source {
        case .original: return "the document’s own font"
        case .installed: return "installed"
        case .sameWidths: return option.available ? "same widths — keeps line length" : "same widths — not installed"
        case .lookAlike: return "closest installed look-alike"
        case .userPick: return "your pick"
        case .unavailable: return "unavailable"
        }
    }

    private func color(for source: FontSource) -> Color {
        switch source {
        case .original, .installed: return .green
        case .sameWidths: return .blue
        case .lookAlike: return .orange
        case .userPick: return .accentColor
        case .unavailable: return .red
        }
    }
}
