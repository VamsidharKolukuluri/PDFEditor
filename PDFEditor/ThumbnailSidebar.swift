import PDFiumKit
import SwiftUI

/// Sidebar of page thumbnails. The current page is highlighted; clicking a
/// thumbnail jumps the canvas to that page.
struct ThumbnailSidebar: View {
    let session: PDFDocumentSession
    @Bindable var viewer: ViewerState

    /// Page commands act on the current page, so point it at the row first.
    private func run(_ command: ViewerState.PageCommand, on index: Int) {
        viewer.currentPage = index
        viewer.pendingPageCommand = command
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: Binding(
                get: { viewer.currentPage },
                set: { if let v = $0 { viewer.jumpTarget = v } }
            )) {
                ForEach(0..<session.pageCount, id: \.self) { index in
                    ThumbnailRow(session: session, index: index, isCurrent: index == viewer.currentPage)
                        .id(index)
                        .listRowSeparator(.hidden)
                        .onTapGesture { viewer.jumpTarget = index }
                        .accessibilityLabel(Text("Page \(index + 1)"))
                        .contextMenu {
                            Button("Rotate Left") { run(.rotateLeft, on: index) }
                            Button("Rotate Right") { run(.rotateRight, on: index) }
                            Divider()
                            Button("Insert Blank Page After") { run(.insertBlankAfter, on: index) }
                            Button("Move Up") { run(.moveUp, on: index) }.disabled(index == 0)
                            Button("Move Down") { run(.moveDown, on: index) }.disabled(index == session.pageCount - 1)
                            Divider()
                            Button("Delete Page", role: .destructive) { run(.delete, on: index) }
                                .disabled(session.pageCount <= 1)
                        }
                }
                .onMove { source, destination in
                    var order = Array(0..<session.pageCount)
                    order.move(fromOffsets: source, toOffset: destination)
                    viewer.pendingPageOrder = order
                }
            }
            .listStyle(.sidebar)
            .onChange(of: viewer.currentPage) { _, page in
                withAnimation { proxy.scrollTo(page, anchor: .center) }
            }
        }
    }
}

private struct ThumbnailRow: View {
    let session: PDFDocumentSession
    let index: Int
    let isCurrent: Bool

    @State private var image: CGImage?

    private let thumbWidth: CGFloat = 120

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(radius: 1)
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: thumbWidth, height: thumbHeight)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(isCurrent ? Color.accentColor : .clear, lineWidth: 2)
            )
            Text("\(index + 1)")
                .font(.caption2)
                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
        }
        .frame(maxWidth: .infinity)
        // Redraw when the page changes or the document is edited.
        .task(id: "\(index)-\(session.revision)") {
            await loadThumbnail()
        }
    }

    private var thumbHeight: CGFloat {
        guard index < session.pageSizes.count else { return thumbWidth * 1.4 }
        let size = session.pageSizes[index]
        guard size.width > 0 else { return thumbWidth * 1.4 }
        return thumbWidth * CGFloat(size.height / size.width)
    }

    private func loadThumbnail() async {
        let scale: CGFloat = 2
        let pw = Int(thumbWidth * scale)
        let ph = Int(thumbHeight * scale)
        guard pw > 0, ph > 0 else { return }
        // Keep the old image on screen while the new one renders: replacing it
        // with a spinner on every edit would make the sidebar flicker.
        if let fresh = await session.renderPage(index: index, pixelWidth: pw, pixelHeight: ph, scale: scale) {
            image = fresh
        }
    }
}
