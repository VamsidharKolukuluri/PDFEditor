import CoreGraphics
import Foundation

/// A size in PDF user-space points.
public struct PointSize: Sendable, Equatable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// Immutable rendered page image. `CGImage` is immutable and thread-safe, but is
/// not formally `Sendable`, so this wrapper carries it across the actor boundary.
public struct SendableImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let scale: CGFloat
    public init(cgImage: CGImage, scale: CGFloat) {
        self.cgImage = cgImage
        self.scale = scale
    }
}

/// Errors surfaced by the PDFium layer. Messages are deliberately plain so the
/// UI can show them directly.
public enum PDFiumError: Error, Sendable, Equatable {
    case fileNotFound
    case badFormat
    case passwordRequired
    case wrongPassword
    case unsupportedSecurity
    case pageLoadFailed
    case renderFailed
    case unknown(code: UInt)

    /// Maps a `FPDF_GetLastError()` code to an error, using whether a password
    /// was supplied to distinguish "needs password" from "wrong password".
    static func fromLastError(_ code: UInt, passwordWasProvided: Bool) -> PDFiumError {
        switch code {
        case 2: return .fileNotFound
        case 3: return .badFormat
        case 4: return passwordWasProvided ? .wrongPassword : .passwordRequired
        case 5: return .unsupportedSecurity
        case 6: return .pageLoadFailed
        default: return .unknown(code: code)
        }
    }
}
