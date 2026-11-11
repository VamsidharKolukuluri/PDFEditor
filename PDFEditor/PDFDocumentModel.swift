import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// The document model. `ReferenceFileDocument` gives us Autosave, Versions,
/// Revert, tabs, Recent Items and the edited indicator from the system.
///
/// The model holds the raw PDF `Data`. Edits (Milestone 3) replace this `Data`
/// with a new engine-produced copy and register an undo that swaps it back.
///
/// Not isolated to `@MainActor`: `ReferenceFileDocument`'s `snapshot` and
/// `fileWrapper` are nonisolated and may be called off the main thread by the
/// document system. `@Published` is observed on the main thread by SwiftUI.
final class PDFDocumentModel: ReferenceFileDocument, @unchecked Sendable {
    typealias Snapshot = Data

    static var readableContentTypes: [UTType] { [.pdf] }
    static var writableContentTypes: [UTType] { [.pdf] }

    /// The current PDF bytes. Published so the view re-opens the engine when it
    /// changes (after an edit, undo or revert).
    @Published private(set) var data: Data

    /// Password supplied by the user for an encrypted document, kept so saves can
    /// preserve protection and re-opens don't re-prompt.
    @Published var password: String?

    /// Creates an empty document (the system "New" command). Opening a file uses
    /// `init(configuration:)`.
    init() {
        self.data = Data()
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = contents
    }

    /// Replaces the document bytes (used by the edit engine and undo/revert).
    @MainActor
    func replaceData(_ newData: Data) {
        data = newData
    }

    /// Swaps in new bytes as one undoable step. Undo/redo work by snapshot: the
    /// previous bytes are captured and restored, and re-registering inside the undo
    /// handler gives redo. Each applied edit is one `UndoManager` step.
    @MainActor
    func setData(_ newData: Data, undoManager: UndoManager?, actionName: String) {
        let previous = data
        undoManager?.registerUndo(withTarget: self) { target in
            // Undo/redo is performed on the main thread.
            MainActor.assumeIsolated {
                target.setData(previous, undoManager: undoManager, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
        data = newData
    }

    func snapshot(contentType: UTType) throws -> Data {
        data
    }

    func fileWrapper(snapshot: Data, configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: snapshot)
    }
}
