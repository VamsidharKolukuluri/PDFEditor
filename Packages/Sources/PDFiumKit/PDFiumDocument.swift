import CPDFium
import CoreGraphics
import Foundation

/// An open PDF document. Fully isolated to `PDFiumActor`: the underlying
/// `FPDF_DOCUMENT` handle and its backing buffer never leave the actor.
/// Frees a render buffer owned by a `CGDataProvider`. Non-isolated on purpose:
/// CoreGraphics calls it on an arbitrary thread when the image is deallocated.
private func releaseRenderBuffer(_ info: UnsafeMutableRawPointer?, _ data: UnsafeRawPointer, _ size: Int) {
    info?.deallocate()
}

/// Owns the C buffer handed to PDFium, freeing it when no longer referenced.
/// Kept separate so it can be freed from a nonisolated `deinit`.
final class BufferBox: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
    let count: Int
    private var freed = false

    init(count: Int) {
        self.count = count
        self.pointer = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: 1)
    }

    func free() {
        if !freed { pointer.deallocate(); freed = true }
    }

    deinit { free() }
}

@PDFiumActor
public final class PDFiumDocument {
    private let handle: FPDF_DOCUMENT
    /// PDFium does not copy the input buffer for `FPDF_LoadMemDocument64`; the
    /// memory must stay valid for the document's whole lifetime, so we own it.
    private let backing: BufferBox
    private var closed = false

    /// Whether the document was opened with a non-empty password.
    public let isEncrypted: Bool

    /// The password the document was opened with, kept so edits can re-open the
    /// saved bytes (which keep the same protection).
    let openPassword: String?

    public let pageCount: Int

    /// Opens a document from in-memory PDF data.
    /// - Parameters:
    ///   - data: the raw PDF bytes.
    ///   - password: the user/owner password, if any.
    public init(data: Data, password: String? = nil) throws {
        ensureLibraryInitialized()

        let count = data.count
        let box = BufferBox(count: count)
        if count > 0 {
            data.copyBytes(to: UnsafeMutableRawBufferPointer(start: box.pointer, count: count))
        }

        let passwordProvided = !(password?.isEmpty ?? true)
        let doc: FPDF_DOCUMENT? = {
            if let password, !password.isEmpty {
                return password.withCString { FPDF_LoadMemDocument64(box.pointer, count, $0) }
            } else {
                return FPDF_LoadMemDocument64(box.pointer, count, nil)
            }
        }()

        guard let doc else {
            box.free()
            throw PDFiumError.fromLastError(FPDF_GetLastError(), passwordWasProvided: passwordProvided)
        }

        self.handle = doc
        self.backing = box
        self.isEncrypted = passwordProvided
        self.openPassword = passwordProvided ? password : nil
        self.pageCount = Int(FPDF_GetPageCount(doc))
    }

    /// The raw document handle, for use by other actor-isolated subsystems in
    /// this module. Never escapes the actor.
    var rawHandle: FPDF_DOCUMENT { handle }

    /// Size of a page in points, without fully loading the page object.
    public func pageSize(at index: Int) -> PointSize {
        var size = FS_SIZEF()
        guard FPDF_GetPageSizeByIndexF(handle, Int32(index), &size) != 0 else {
            return PointSize(width: 0, height: 0)
        }
        return PointSize(width: Double(size.width), height: Double(size.height))
    }

    /// Whether the document carries one or more digital signatures.
    public func hasDigitalSignatures() -> Bool {
        FPDF_GetSignatureCount(handle) > 0
    }

    /// Renders a page to a `CGImage` at an explicit pixel size.
    /// - Parameters:
    ///   - index: zero-based page index.
    ///   - pixelWidth: output width in device pixels.
    ///   - pixelHeight: output height in device pixels.
    ///   - scale: the backing-scale × zoom this image represents (carried for
    ///            the caller's layout maths).
    public func renderPage(
        at index: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        scale: CGFloat
    ) throws -> SendableImage {
        try renderPageRegion(at: index, fullPixelWidth: pixelWidth, fullPixelHeight: pixelHeight,
                             regionX: 0, regionY: 0, regionWidth: pixelWidth, regionHeight: pixelHeight,
                             scale: scale)
    }

    /// Renders one rectangular region (a tile) of a page drawn at a full size of
    /// `fullPixelWidth` × `fullPixelHeight`. The region is in device pixels with
    /// the origin at the page's top-left. Used to tile pages larger than ~4096 px
    /// so deep zoom never allocates a whole-page bitmap.
    public func renderPageRegion(
        at index: Int,
        fullPixelWidth: Int,
        fullPixelHeight: Int,
        regionX: Int,
        regionY: Int,
        regionWidth pixelWidth: Int,
        regionHeight pixelHeight: Int,
        scale: CGFloat,
        hidingObjects hidden: [Int] = []
    ) throws -> SendableImage {
        guard pixelWidth > 0, pixelHeight > 0, fullPixelWidth > 0, fullPixelHeight > 0 else {
            throw PDFiumError.renderFailed
        }
        guard let page = FPDF_LoadPage(handle, Int32(index)) else {
            throw PDFiumError.pageLoadFailed
        }
        defer { FPDF_ClosePage(page) }

        // Editing backdrop: drop the given objects from this transient page load
        // only. Without GenerateContent the document's content stream is
        // untouched, so this is a scratch render, not an edit.
        for objectIndex in Set(hidden).sorted(by: >) {
            guard let obj = FPDFPage_GetObject(page, Int32(objectIndex)) else { continue }
            if FPDFPage_RemoveObject(page, obj) != 0 { FPDFPageObj_Destroy(obj) }
        }

        let stride = pixelWidth * 4
        let byteCount = stride * pixelHeight
        let pixels = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 4)

        guard let bitmap = FPDFBitmap_CreateEx(
            Int32(pixelWidth), Int32(pixelHeight),
            FPDFBitmap_BGRA, pixels, Int32(stride)
        ) else {
            pixels.deallocate()
            throw PDFiumError.renderFailed
        }

        // Opaque white page background.
        FPDFBitmap_FillRect(bitmap, 0, 0, Int32(pixelWidth), Int32(pixelHeight), 0xFFFF_FFFF)

        let flags = FPDF_ANNOT | FPDF_LCD_TEXT
        // Draw the full-size page offset so the region lands at the bitmap origin.
        FPDF_RenderPageBitmap(bitmap, page, Int32(-regionX), Int32(-regionY),
                              Int32(fullPixelWidth), Int32(fullPixelHeight), 0, flags)
        FPDFBitmap_Destroy(bitmap)

        // The CGDataProvider takes ownership of `pixels` and frees it. The
        // release callback must be a plain, non-isolated function: CoreGraphics
        // invokes it on an arbitrary thread when the image is torn down.
        guard let provider = CGDataProvider(
            dataInfo: pixels,
            data: pixels,
            size: byteCount,
            releaseData: releaseRenderBuffer
        ) else {
            pixels.deallocate()
            throw PDFiumError.renderFailed
        }

        // Memory order is B,G,R,A. Interpreting 32-bit little-endian words as
        // premultiplied ARGB reproduces that byte order correctly.
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let image = CGImage(
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) else {
            throw PDFiumError.renderFailed
        }

        return SendableImage(cgImage: image, scale: scale)
    }

    /// Releases the document handle and backing memory. Must be called before
    /// the object is discarded; PDFium handles must be closed on the actor.
    public func close() {
        guard !closed else { return }
        FPDF_CloseDocument(handle)
        backing.free()
        closed = true
    }

    deinit {
        // `close()` is the supported path and runs on the actor. The `BufferBox`
        // frees its C buffer in its own deinit regardless; if `close()` was
        // skipped, the document handle is reclaimed at library teardown.
        if !closed {
            PDFiumActor.log.error("PDFiumDocument deallocated without close()")
        }
    }
}
