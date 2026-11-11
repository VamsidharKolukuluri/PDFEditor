import Foundation

/// How far each character code advances the pen, read from the font dictionary
/// itself rather than measured from the rendered page.
///
/// A rendering engine can only report the advance of text it managed to map to
/// characters, and some runs have none to report — a space in a font with no
/// `/ToUnicode`, a glyph the engine treats as generated. The widths are in the
/// file either way, so reading them there always gives an answer, and the same
/// answer a conforming viewer uses.
public struct FontWidths: Sendable, Equatable {
    /// Code (or CID, for a Type0 font) → width in 1/1000 em.
    public var byCode: [UInt32: Double]
    public var defaultWidth: Double
    /// Bytes per character code: 1 for a simple font, 2 for Identity-H.
    public var codeWidth: Int

    public func width(of code: UInt32) -> Double { byCode[code] ?? defaultWidth }

    /// Splits a string operand into character codes.
    public func codes(in data: Data) -> [UInt32] {
        let bytes = [UInt8](data)
        guard codeWidth == 2 else { return bytes.map { UInt32($0) } }
        return stride(from: 0, to: bytes.count - 1, by: 2).map { UInt32(bytes[$0]) << 8 | UInt32(bytes[$0 + 1]) }
    }
}

extension PDFFile {

    /// The widths of a font resource. Nil when the dictionary doesn't carry
    /// them, which for an embedded font would mean a malformed file.
    public func widths(ofFont object: PDFObject) -> FontWidths? {
        guard let dict = resolve(object).dictValue else { return nil }
        if resolve(dict["Subtype"] ?? .null).nameValue == "Type0" {
            guard resolve(dict["Encoding"] ?? .null).nameValue?.hasPrefix("Identity") == true,
                  let descendant = resolve(dict["DescendantFonts"] ?? .null).arrayValue?.first,
                  let cid = resolve(descendant).dictValue else { return nil }
            var byCode: [UInt32: Double] = [:]
            // /W is a run-length form: either `c [w w w …]` or `cFirst cLast w`.
            let w = resolve(cid["W"] ?? .null).arrayValue ?? []
            var i = 0
            while i < w.count {
                guard let first = resolve(w[i]).doubleValue else { break }
                if i + 1 < w.count, let list = resolve(w[i + 1]).arrayValue {
                    for (offset, value) in list.enumerated() {
                        if let width = resolve(value).doubleValue { byCode[UInt32(first) + UInt32(offset)] = width }
                    }
                    i += 2
                } else if i + 2 < w.count, let last = resolve(w[i + 1]).doubleValue,
                          let width = resolve(w[i + 2]).doubleValue, last >= first, last - first < 65536 {
                    for code in UInt32(first)...UInt32(last) { byCode[code] = width }
                    i += 3
                } else { break }
            }
            return FontWidths(byCode: byCode, defaultWidth: resolve(cid["DW"] ?? .null).doubleValue ?? 1000, codeWidth: 2)
        }

        // A simple font: one byte per code, widths indexed from /FirstChar.
        guard let first = resolve(dict["FirstChar"] ?? .null).doubleValue,
              let list = resolve(dict["Widths"] ?? .null).arrayValue, !list.isEmpty else { return nil }
        var byCode: [UInt32: Double] = [:]
        for (offset, value) in list.enumerated() {
            if let width = resolve(value).doubleValue { byCode[UInt32(first) + UInt32(offset)] = width }
        }
        let descriptor = resolve(dict["FontDescriptor"] ?? .null).dictValue ?? [:]
        let missing = resolve(descriptor["MissingWidth"] ?? .null).doubleValue ?? 0
        return FontWidths(byCode: byCode, defaultWidth: missing, codeWidth: 1)
    }
}

extension ContentOperation {
    /// How far this showing operator moves the pen, in text-space units before
    /// the text matrix. Nil when the operator isn't one that shows text.
    public func advance(widths: FontWidths, showing: TextShowing) -> Double? {
        guard ["Tj", "TJ", "'", "\""].contains(name) else { return nil }
        var total = 0.0
        func account(_ operand: PDFObject) {
            switch operand {
            case .string(let data):
                for code in widths.codes(in: data) {
                    total += widths.width(of: code) / 1000 * showing.fontSize + showing.charSpacing
                    // Word spacing applies to the single-byte code 32 only.
                    if widths.codeWidth == 1 && code == 32 { total += showing.wordSpacing }
                }
            case .array(let items):
                for item in items {
                    if let adjustment = item.doubleValue { total -= adjustment / 1000 * showing.fontSize }
                    else { account(item) }
                }
            default: break
            }
        }
        // The last operand is the string or array; earlier ones set spacing.
        if let last = operands.last { account(last) }
        return total * showing.horizontalScale
    }
}
