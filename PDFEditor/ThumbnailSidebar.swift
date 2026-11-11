import PDFiumKit
import SwiftUI

/// Sidebar of page thumbnails. The current page is highlighted; clicking a
/// thumbnail jumps the canvas to that page.
struct ThumbnailSidebar: View {
    let session: PDFDocumentSession
    @Bindable var viewer: ViewerState

    var body: some View {
        ScrollViewReader { proxy in
            List(0..<session.pageCount, id: \.self, selection: Binding(
                get: { viewer.currentPage },
                set: { if let v = $0 { viewer.jumpTarget = v } }
            )) { index in
                ThumbnailRow(
                    session: session,
                    index: index,
                    isCurrent: index == viewer.currentPage
                )
                .id(index)
                .listRowSeparator(.hidden)
                .onTapGesture { viewer.jumpTarget = index }
                .accessibilityLabel(Text("Page \(index + 1)"))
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
        .task(id: index) {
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
        guard image == nil else { return }
        let scale: CGFloat = 2
        let pw = Int(thumbWidth * scale)
        let ph = Int(thumbHeight * scale)
        image = await session.renderPage(index: index, pixelWidth: pw, pixelHeight: ph, scale: scale)
    }
}
