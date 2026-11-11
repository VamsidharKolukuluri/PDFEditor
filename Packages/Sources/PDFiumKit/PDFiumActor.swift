import CPDFium
import os

/// A single global actor that serializes every call into PDFium.
///
/// PDFium is not thread-safe: all of its functions — rendering included — must
/// run on one thread. Routing them through this global actor guarantees that.
/// Only `Sendable` value types and images (see `SendableImage`) are allowed to
/// cross this boundary; raw PDFium handles never leave the actor.
@globalActor
public actor PDFiumActor {
    public static let shared = PDFiumActor()

    static let log = Logger(subsystem: "com.example.pdfeditor", category: "PDFium")

    private init() {}

    /// Runs a block of work in the actor's isolation and returns a `Sendable`
    /// result. This is the single supported entry point for callers that need to
    /// open documents, render, or run the edit engine.
    @PDFiumActor
    public static func run<T: Sendable>(_ body: @PDFiumActor () throws -> T) rethrows -> T {
        try body()
    }
}

/// Whether `FPDF_InitLibraryWithConfig` has run. Global-actor-isolated.
@PDFiumActor private var libraryInitialized = false

/// Initializes the PDFium library exactly once. Safe to call repeatedly.
@PDFiumActor
func ensureLibraryInitialized() {
    guard !libraryInitialized else { return }
    var config = FPDF_LIBRARY_CONFIG()
    // Interface version must be 2; the remaining fields stay zeroed so PDFium
    // uses its defaults (no custom font paths, no V8).
    config.version = 2
    FPDF_InitLibraryWithConfig(&config)
    libraryInitialized = true
    PDFiumActor.log.debug("PDFium library initialized")
}
