import Foundation

/// A reference to an indirect object: `num gen R`.
public struct ObjectRef: Hashable, Sendable {
    public var number: Int
    public var generation: Int
    public init(_ number: Int, _ generation: Int = 0) {
        self.number = number
        self.generation = generation
    }
}

/// A PDF object as written in the file. Streams keep their *encoded* bytes;
/// use `PDFFile.decoded(_:)` to apply filters.
public indirect enum PDFObject: Equatable, Sendable {
    case null
    case boolean(Bool)
    case integer(Int)
    case real(Double)
    case string(Data)
    case name(String)
    case array([PDFObject])
    case dictionary([String: PDFObject])
    case stream(dict: [String: PDFObject], data: Data)
    case reference(ObjectRef)

    public var isNull: Bool { if case .null = self { return true } else { return false } }

    public var intValue: Int? {
        switch self {
        case .integer(let i): return i
        case .real(let d): return Int(exactly: d.rounded()) ?? Int(d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .integer(let i): return Double(i)
        case .real(let d): return d
        default: return nil
        }
    }

    public var nameValue: String? { if case .name(let n) = self { return n } else { return nil } }
    public var arrayValue: [PDFObject]? { if case .array(let a) = self { return a } else { return nil } }
    public var stringValue: Data? { if case .string(let s) = self { return s } else { return nil } }
    public var referenceValue: ObjectRef? { if case .reference(let r) = self { return r } else { return nil } }

    /// The dictionary of a dictionary or stream object.
    public var dictValue: [String: PDFObject]? {
        switch self {
        case .dictionary(let d): return d
        case .stream(let d, _): return d
        default: return nil
        }
    }

    public subscript(key: String) -> PDFObject? { dictValue?[key] }
}

public enum PDFSyntaxError: Error, Equatable {
    case notAPDF
    case malformed(String)
    case unsupportedFilter(String)
    case encrypted
    case missingObject(ObjectRef)
}
