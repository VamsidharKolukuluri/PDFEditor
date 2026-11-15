import EditorCore
import PDFSyntax
import PDFiumKit
import SwiftUI
import os
import UniformTypeIdentifiers

/// The per-document editor view: sidebar of thumbnails + the page canvas, with a
/// unified toolbar. Shown inside `DocumentGroup`.
struct DocumentView: View {
    @ObservedObject var document: PDFDocumentModel
    let fileURL: URL?

    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var session = PDFDocumentSession()
    @State private var viewer = ViewerState()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var pageFieldText: String = "1"
    @State private var editNotice: EditNotice?
    /// Set once the user has acknowledged that editing breaks the signatures.
    @State private var signatureWarningAcknowledged = false
    @State private var pendingSignedEdit: PDFDocumentSession.EditRequest?
    @State private var pendingSignedArrange: PDFDocumentSession.ArrangeRequest?
    @State private var editQueue = EditQueue()

    /// A non-modal notice shown after an edit, optionally offering Undo.
    struct EditNotice: Equatable {
        let message: String
        let offersUndo: Bool
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            if session.pageCount > 0 {
                ThumbnailSidebar(session: session, viewer: viewer)
                    .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 240)
            } else {
                Color.clear
            }
        } detail: {
            detailContent
        }
        .toolbar { toolbarContent }
        .focusedSceneValue(\.viewerState, viewer)
        .focusedSceneValue(\.exportPDF, ExportAction { exportPDF() })
        .dropDestination(for: URL.self) { urls, _ in
            // Dropping PDFs on the window opens them, like dropping on the Dock icon.
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            for url in pdfs {
                NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, _ in }
            }
            return !pdfs.isEmpty
        }
        .onChange(of: viewer.pendingPageCommand) { _, command in
            if let command { performPageCommand(command) }
        }
        .onChange(of: viewer.pendingPageOrder) { _, order in
            if let order { performPageReorder(order) }
        }
        .onChange(of: viewer.pendingPageImport) { _, wanted in
            if wanted { viewer.pendingPageImport = false; choosePagesToInsert() }
        }
        .task(id: document.data) {
            await session.open(data: document.data, password: document.password)
        }
        .onChange(of: viewer.currentPage) { _, page in
            pageFieldText = String(page + 1)
        }
        .sheet(isPresented: needsPasswordBinding) {
            PasswordSheet(
                wrongAttempt: isWrongAttempt,
                onSubmit: { pw in
                    document.password = pw
                    Task { await session.open(data: document.data, password: pw) }
                },
                onCancel: { NSApp.keyWindow?.performClose(nil) }
            )
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch session.state {
        case .ready:
            PDFCanvasView(session: session, viewer: viewer, onEdit: applyEdit, onArrange: applyArrange,
                          onInsert: applyInsert, onImportPages: insertPages)
                .background(Color(nsColor: .underPageBackgroundColor))
                .overlay(alignment: .topTrailing) {
                    if viewer.arrangeMode, let selection = viewer.selection {
                        ShapeStylePanel(selection: selection) { restyle in
                            applyArrange(PDFDocumentSession.ArrangeRequest(pageIndex: selection.pageIndex,
                                                                           target: .objects(selection.objectIndices), restyle: restyle))
                        } onDelete: {
                            let target: PDFDocumentSession.ArrangeRequest.Target = selection.kind == .text && selection.unit != nil
                                ? .unit(selection.unit!) : .objects(selection.objectIndices)
                            applyArrange(PDFDocumentSession.ArrangeRequest(pageIndex: selection.pageIndex, target: target, delete: true))
                        } onReplaceImage: { data in
                            guard let index = selection.objectIndices.first else { return }
                            applyArrange(PDFDocumentSession.ArrangeRequest(pageIndex: selection.pageIndex, target: .replaceImage(objectIndex: index, imageData: data)))
                        }
                    }
                    if viewer.showDetectedObjects, let details = viewer.inspectedDetails {
                        InspectorPanel(details: details)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let editNotice {
                        HStack(spacing: 12) {
                            Text(editNotice.message)
                            if editNotice.offersUndo {
                                Button("Undo") {
                                    undoManager?.undo()
                                    self.editNotice = nil
                                }
                                .accessibilityHint("Undoes the edit that caused this notice")
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator))
                        .padding(.bottom, 20)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        .accessibilityElement(children: .combine)
                        .task(id: editNotice) {
                            try? await Task.sleep(for: .seconds(editNotice.offersUndo ? 8 : 4))
                            withAnimation { self.editNotice = nil }
                        }
                    }
                }
                .alert("Editing will invalidate this document’s digital signatures",
                       isPresented: Binding(get: { pendingSignedEdit != nil },
                                            set: { if !$0 { pendingSignedEdit = nil } })) {
                    Button("Edit Anyway", role: .destructive) {
                        signatureWarningAcknowledged = true
                        if let request = pendingSignedEdit { perform(request) }
                        pendingSignedEdit = nil
                    }
                    Button("Cancel", role: .cancel) { pendingSignedEdit = nil }
                } message: {
                    Text("This PDF is digitally signed. Any change means the signatures no longer verify.")
                }
        case .failed(let message):
            ContentUnavailableView {
                Label("Can’t open this PDF", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            }
        case .empty:
            ContentUnavailableView {
                Label("No PDF open", systemImage: "doc")
            } description: {
                Text("Open a PDF to start editing.")
            }
        case .needsPassword:
            Color(nsColor: .underPageBackgroundColor)
        }
    }

    // MARK: - Editing

    /// Applies an in-place edit. A signed document asks once before its first edit.
    private func applyEdit(_ request: PDFDocumentSession.EditRequest) {
        if session.hasSignatures && !signatureWarningAcknowledged {
            pendingSignedEdit = request
            return
        }
        perform(request)
    }

    /// Applies document mutations one at a time. Each job reads the bytes when
    /// it runs, so a second edit started while the first is still working sees
    /// the first's result instead of overwriting it.
    @MainActor
    final class EditQueue {
        private var tail: Task<Void, Never>?
        private(set) var busy = false

        func enqueue(_ job: @escaping @MainActor () async -> Void) {
            let previous = tail
            busy = true
            tail = Task { @MainActor [weak self] in
                await previous?.value
                await job()
                if self?.tail?.isCancelled == false { self?.busy = false }
            }
        }
    }

    /// Page menu: rotate, delete, insert, reorder — one undoable step each.
    private func performPageCommand(_ command: ViewerState.PageCommand) {
        viewer.pendingPageCommand = nil
        let page = viewer.currentPage
        let count = session.pageCount
        let operation: PageTreeEditor.Operation
        switch command {
        case .rotateLeft: operation = .rotate(IndexSet(integer: page), quarterTurns: -1)
        case .rotateRight: operation = .rotate(IndexSet(integer: page), quarterTurns: 1)
        case .delete: operation = .delete(IndexSet(integer: page))
        case .insertBlankAfter: operation = .insertBlank(at: page + 1, like: page)
        case .moveUp, .moveDown:
            let target = command == .moveUp ? page - 1 : page + 1
            guard target >= 0, target < count else { return }
            var order = Array(0..<count)
            order.swapAt(page, target)
            operation = .reorder(order)
        }
        editQueue.enqueue {
            let current = document.data
            switch await session.applyPageOperation(data: current, operation: operation) {
            case .applied(let newData):
                guard newData != current else { return }
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("page command \(String(describing: command), privacy: .public) (+\(newData.count - current.count) bytes)")
                undoManager?.levelsOfUndo = UndoBudget.levels(forDocumentBytes: newData.count)
                document.setData(newData, undoManager: undoManager, actionName: Self.pageActionName(command))
                switch command {
                case .delete: viewer.jumpTarget = min(page, max(0, count - 2))
                case .insertBlankAfter: viewer.jumpTarget = page + 1
                case .moveUp: viewer.jumpTarget = max(0, page - 1)
                case .moveDown: viewer.jumpTarget = min(count - 1, page + 1)
                default: break
                }
            case .failed(let message):
                show(EditNotice(message: message, offersUndo: false))
            }
        }
    }

    /// Inserts every page of `sourceData` after page `index`.
    private func insertPages(_ sourceData: Data, at index: Int) {
        editQueue.enqueue {
            let current = document.data
            switch await session.applyPageImport(data: current, sourceData: sourceData, at: index) {
            case .applied(let newData):
                guard newData != current else { return }
                let added = await session.pageCountOf(sourceData)
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("inserted \(added, privacy: .public) pages (+\(newData.count - current.count) bytes)")
                undoManager?.levelsOfUndo = UndoBudget.levels(forDocumentBytes: newData.count)
                document.setData(newData, undoManager: undoManager,
                                 actionName: added == 1 ? String(localized: "Insert Page") : String(localized: "Insert \(added) Pages"))
                viewer.jumpTarget = index
            case .failed(let message):
                show(EditNotice(message: message, offersUndo: false))
            }
        }
    }

    /// File › Insert Pages from PDF…: pick a document and append its pages
    /// after the current one.
    private func choosePagesToInsert() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a PDF; its pages are inserted after the current page.")
        let insertAfter = viewer.currentPage + 1
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            guard let sourceData = try? Data(contentsOf: url) else {
                show(EditNotice(message: String(localized: "That file couldn’t be read."), offersUndo: false))
                return
            }
            insertPages(sourceData, at: insertAfter)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Dragging thumbnails: apply the new order as one undoable step.
    private func performPageReorder(_ order: [Int]) {
        viewer.pendingPageOrder = nil
        guard order != Array(0..<session.pageCount) else { return }
        let follow = order.firstIndex(of: viewer.currentPage)
        editQueue.enqueue {
            let current = document.data
            switch await session.applyPageOperation(data: current, operation: .reorder(order)) {
            case .applied(let newData):
                guard newData != current else { return }
                undoManager?.levelsOfUndo = UndoBudget.levels(forDocumentBytes: newData.count)
                document.setData(newData, undoManager: undoManager, actionName: String(localized: "Move Page"))
                if let follow { viewer.jumpTarget = follow }
            case .failed(let message):
                show(EditNotice(message: message, offersUndo: false))
            }
        }
    }

    private static func pageActionName(_ command: ViewerState.PageCommand) -> String {
        switch command {
        case .rotateLeft, .rotateRight: String(localized: "Rotate Page")
        case .delete: String(localized: "Delete Page")
        case .insertBlankAfter: String(localized: "Insert Page")
        case .moveUp, .moveDown: String(localized: "Move Page")
        }
    }

    /// Insert menu: new text / shape / image, as one undoable step.
    private func applyInsert(_ request: PDFDocumentSession.InsertRequest) {
        editQueue.enqueue {
            let current = document.data
            switch await session.applyInsert(data: current, request: request) {
            case .applied(let newData):
                guard newData != current else { return }
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("inserted \(request.actionName, privacy: .public) (+\(newData.count - current.count) bytes)")
                undoManager?.levelsOfUndo = UndoBudget.levels(forDocumentBytes: newData.count)
                document.setData(newData, undoManager: undoManager, actionName: request.actionName)
            case .failed(let message):
                show(EditNotice(message: message, offersUndo: false))
            }
        }
    }

    /// Chooses an image file for the Insert › Image tool.
    private func chooseImageToInsert() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .tiff, .heic, .gif, .bmp]
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose an image, then drag on the page where it should go.")
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
                viewer.insertTool = .image(data)
            }
        }
    }

    /// Arrange mode: move / resize / restyle / delete, as one undoable step.
    private func applyArrange(_ request: PDFDocumentSession.ArrangeRequest) {
        if session.hasSignatures && !signatureWarningAcknowledged {
            pendingSignedArrange = request
            return
        }
        editQueue.enqueue {
            let current = document.data
            switch await session.applyArrange(data: current, request: request) {
            case .applied(let newData):
                guard newData != current else { return }
                Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                    .debug("arranged \(request.actionName, privacy: .public) (+\(newData.count - current.count) bytes)")
                undoManager?.levelsOfUndo = UndoBudget.levels(forDocumentBytes: newData.count)
                document.setData(newData, undoManager: undoManager, actionName: request.actionName)
                if request.delete { viewer.selection = nil }
            case .failed(let message):
                show(EditNotice(message: message, offersUndo: false))
            }
        }
    }

    /// Runs the engine on a copy of the current bytes, then swaps the result in as
    /// one undoable step. A failed edit leaves the document exactly as it was.
    private func perform(_ request: PDFDocumentSession.EditRequest) {
        editQueue.enqueue {
            let current = document.data
            let started = ContinuousClock.now
            let result = await session.applyEdit(data: current, request: request)
            #if DEBUG
            // How long the engine took, so a report that an edit "felt slow"
            // arrives with a number attached.
            let elapsed = ContinuousClock.now - started
            let ms = Int(Double(elapsed.components.attoseconds) / 1e15) + Int(elapsed.components.seconds) * 1000
            Logger(subsystem: "com.example.pdfeditor", category: "Edit")
                .debug("apply \(request.newText.count, privacy: .public) characters, family=\(request.style.family ?? "-", privacy: .public) -> \(String(describing: result).prefix(40), privacy: .public) in \(ms, privacy: .public)ms")
            #endif
            switch result {
            case .applied(let newData, let notice):
                guard newData != current else { return } // no-op: no undo step, not edited
                undoManager?.levelsOfUndo = UndoBudget.levels(forDocumentBytes: newData.count)
                document.setData(newData, undoManager: undoManager, actionName: String(localized: "Edit Text"))
                if let notice { show(EditNotice(message: notice, offersUndo: true)) }
            case .familyUnavailable(let reason):
                show(EditNotice(message: reason + " " + String(localized: "Pick another family."), offersUndo: false))
            case .coverageUnavailable:
                show(EditNotice(message: String(localized: "No available font can draw those characters. Download one from the font badge, or use other characters."), offersUndo: false))
            case .refused(let reason):
                show(EditNotice(message: reason, offersUndo: false))
            case .failed:
                show(EditNotice(message: String(localized: "The edit couldn’t be applied. The document wasn’t changed."), offersUndo: false))
            }
        }
    }

    /// File › Export as PDF…: writes the current document (with any edits) to a
    /// new file the user chooses.
    private func exportPDF() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        let base = fileURL?.deletingPathExtension().lastPathComponent ?? String(localized: "Untitled")
        panel.nameFieldStringValue = base + ".pdf"
        let data = document.data
        let write: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                show(EditNotice(message: String(localized: "Couldn’t export the PDF. Choose a folder you can write to and try again."), offersUndo: false))
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: write)
        } else {
            write(panel.runModal())
        }
    }

    private func show(_ notice: EditNotice) {
        Logger(subsystem: "com.example.pdfeditor", category: "Edit").debug("notice shown: \(notice.message)")
        if reduceMotion { editNotice = notice } else { withAnimation { editNotice = notice } }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .principal) {
            if session.pageCount > 0 {
                pageField
                zoomControl
            }
        }
        ToolbarItemGroup(placement: .automatic) {
            Menu {
                Button { viewer.insertTool = .text } label: { Label("Text", systemImage: "textformat") }
                Button { viewer.insertTool = .rectangle } label: { Label("Rectangle", systemImage: "rectangle") }
                Button { viewer.insertTool = .line } label: { Label("Line", systemImage: "line.diagonal") }
                Divider()
                Button { chooseImageToInsert() } label: { Label("Image…", systemImage: "photo") }
            } label: {
                Label("Insert", systemImage: "plus")
            }
            .help("Add text, a shape or an image; then click or drag on the page")
            .disabled(session.pageCount == 0)

            Toggle(isOn: $viewer.arrangeMode) {
                Label("Arrange", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
            }
            .help("Select, move, resize and restyle objects")
            .onChange(of: viewer.arrangeMode) { _, on in if !on { viewer.selection = nil; viewer.insertTool = nil } }

            Toggle(isOn: $viewer.showDetectedObjects) {
                Label("Inspect", systemImage: "square.on.square.dashed")
            }
            .help("Show detected objects")

            if let fileURL {
                ShareLink(item: fileURL) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    private var pageField: some View {
        HStack(spacing: 4) {
            TextField("", text: $pageFieldText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 44)
                .multilineTextAlignment(.center)
                .onSubmit { commitPageField() }
                .accessibilityLabel("Page number")
            Text("of \(session.pageCount)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var zoomControl: some View {
        HStack(spacing: 2) {
            Button { viewer.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Zoom out").accessibilityLabel("Zoom out")
            Button { viewer.fitWidth() } label: { Image(systemName: "arrow.left.and.right") }
                .help("Fit width").accessibilityLabel("Fit width")
            Button { viewer.actualSize() } label: { Image(systemName: "1.magnifyingglass") }
                .help("Actual size").accessibilityLabel("Actual size")
            Button { viewer.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Zoom in").accessibilityLabel("Zoom in")
        }
    }

    private func commitPageField() {
        guard let n = Int(pageFieldText), n >= 1, n <= session.pageCount else {
            pageFieldText = String(viewer.currentPage + 1)
            return
        }
        viewer.jumpTarget = n - 1
    }

    // MARK: - Password state

    private var needsPasswordBinding: Binding<Bool> {
        Binding(
            get: { if case .needsPassword = session.state { return true } else { return false } },
            set: { _ in }
        )
    }

    private var isWrongAttempt: Bool {
        if case .needsPassword(let wrong) = session.state { return wrong }
        return false
    }
}

// MARK: - Focused value for menu commands

struct ViewerStateKey: FocusedValueKey {
    typealias Value = ViewerState
}

extension FocusedValues {
    var viewerState: ViewerState? {
        get { self[ViewerStateKey.self] }
        set { self[ViewerStateKey.self] = newValue }
    }
}
