import Foundation

/// Caps snapshot undo by count and total bytes.
///
/// Undo and redo work by whole-document snapshots (PDF bytes saved before each
/// edit), which avoids journal-style undo leaving PDFium's font cache pointing at
/// deleted objects. Each undo level holds one snapshot, so the number of levels is
/// bounded both by a step count and by a byte budget.
public enum UndoBudget {
    public static let maxSteps = 50
    public static let maxBytes = 500 * 1024 * 1024

    /// Undo levels to allow for a document of `bytes` size.
    public static func levels(forDocumentBytes bytes: Int) -> Int {
        guard bytes > 0 else { return maxSteps }
        return max(1, min(maxSteps, maxBytes / bytes))
    }
}
