import CPDFium
import Foundation

/// Bridges `FPDF_SaveAsCopy`'s C callback to a Swift data sink. The
/// `FPDF_FILEWRITE` must be the first member so the callback's `self` pointer can
/// be rebound to this context.
private struct FileWriteContext {
    var fileWrite: FPDF_FILEWRITE
    var sink: UnsafeMutableRawPointer   // Unmanaged<NSMutableData>
}

extension PDFiumDocument {
    /// Serializes the current document to PDF `Data` via a full (non-incremental)
    /// rewrite. Used for saving and for snapshot undo.
    ///
    /// `FPDF_SaveAsCopy` without `FPDF_REMOVE_SECURITY` preserves the document's
    /// existing encryption, so a password-protected document stays protected.
    public func saveToData() throws -> Data {
        let sink = NSMutableData()

        var context = FileWriteContext(
            fileWrite: FPDF_FILEWRITE(
                version: 1,
                WriteBlock: { selfPtr, data, size in
                    guard let selfPtr, let data else { return 0 }
                    let ctx = UnsafeRawPointer(selfPtr)
                        .assumingMemoryBound(to: FileWriteContext.self).pointee
                    let sink = Unmanaged<NSMutableData>.fromOpaque(ctx.sink).takeUnretainedValue()
                    sink.append(data, length: Int(size))
                    return 1
                }
            ),
            sink: Unmanaged.passUnretained(sink).toOpaque()
        )

        let ok = withUnsafeMutablePointer(to: &context) { ptr -> Bool in
            // The callback's `self` is &context.fileWrite, which is at offset 0.
            FPDF_SaveAsCopy(rawHandle, &ptr.pointee.fileWrite, FPDF_DWORD(FPDF_NO_INCREMENTAL)) != 0
        }

        guard ok, sink.length > 0 else { throw PDFiumError.renderFailed }
        return sink as Data
    }
}
