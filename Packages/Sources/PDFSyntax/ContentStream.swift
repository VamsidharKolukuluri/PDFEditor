import Foundation

/// One operator with its operands, and where it sits in the content bytes.
public struct ContentOperation: Equatable, Sendable {
    public var operands: [PDFObject]
    public var name: String
    /// Bytes from the first operand to the end of the operator keyword
    /// (for inline images: `BI` through `EI`).
    public var range: Range<Int>
}

/// Splits decoded content-stream bytes into operations. Byte ranges are exact,
/// so an operation can be replaced in place without touching its neighbours.
public enum ContentTokenizer {
    public static func operations(in bytes: [UInt8]) -> [ContentOperation] {
        var result: [ContentOperation] = []
        var parser = ObjectParser(bytes)
        var operands: [PDFObject] = []
        var start: Int? = nil
        while true {
            let tokenStart = parser.lexer.peekOffset()
            guard let token = parser.lexer.nextToken() else { break }
            switch token {
            case .keyword(let k) where k != "true" && k != "false" && k != "null":
                let s = start ?? tokenStart
                if k == "BI" {
                    let end = skipInlineImage(bytes, from: parser.lexer.position)
                    result.append(ContentOperation(operands: [], name: "BI", range: s..<end))
                    parser.lexer.position = end
                } else {
                    result.append(ContentOperation(operands: operands, name: k, range: s..<parser.lexer.position))
                }
                operands = []
                start = nil
            default:
                if start == nil { start = tokenStart }
                if let obj = try? parser.parseObject(startingWith: token) { operands.append(obj) }
                if operands.count > 64 { operands.removeFirst(operands.count - 64) } // garbage guard
            }
        }
        return result
    }

    /// After `BI`: parses the image dictionary, then skips `ID <data> EI`.
    /// Returns the offset just past `EI`.
    private static func skipInlineImage(_ bytes: [UInt8], from: Int) -> Int {
        var parser = ObjectParser(bytes, position: from)
        var dict: [String: PDFObject] = [:]
        while true {
            guard let t = parser.lexer.nextToken() else { return bytes.count }
            if case .keyword("ID") = t { break }
            guard case .name(let key) = t, let vt = parser.lexer.nextToken(),
                  let value = try? parser.parseObject(startingWith: vt) else { continue }
            dict[key] = value
        }
        var p = parser.lexer.position
        if p < bytes.count, PDFChar.isWhitespace(bytes[p]) { p += 1 } // single whitespace after ID
        // Unfiltered data has a computable length; otherwise scan for a delimited EI.
        let filters = dict["F"] ?? dict["Filter"]
        if filters == nil || filters == .array([]) {
            let w = (dict["W"] ?? dict["Width"])?.intValue ?? 0
            let h = (dict["H"] ?? dict["Height"])?.intValue ?? 0
            let bpc = (dict["BPC"] ?? dict["BitsPerComponent"])?.intValue ?? 8
            let mask = (dict["IM"] ?? dict["ImageMask"]) == .boolean(true)
            let cs = (dict["CS"] ?? dict["ColorSpace"])?.nameValue ?? "G"
            let comps = mask ? 1 : (["RGB", "DeviceRGB", "CalRGB"].contains(cs) ? 3 : (["CMYK", "DeviceCMYK"].contains(cs) ? 4 : 1))
            let length = (w * (mask ? 1 : bpc) * comps + 7) / 8 * h
            if length > 0, p + length <= bytes.count {
                var q = p + length
                if let ei = Lexer(bytes).find("EI", from: q, to: min(bytes.count, q + 32)) {
                    q = ei + 2
                    return q
                }
            }
        }
        var q = p
        let lexer = Lexer(bytes)
        while let ei = lexer.find("EI", from: q) {
            let before = ei > 0 ? bytes[ei - 1] : 0x20
            let after = ei + 2 < bytes.count ? bytes[ei + 2] : 0x20
            if PDFChar.isWhitespace(before), PDFChar.isWhitespace(after) || ei + 2 >= bytes.count { return ei + 2 }
            q = ei + 2
        }
        return bytes.count
    }
}

/// A 2-D affine matrix `[a b c d e f]`.
public struct Matrix: Equatable, Sendable {
    public var a = 1.0, b = 0.0, c = 0.0, d = 1.0, e = 0.0, f = 0.0
    public static let identity = Matrix()
    public init() {}
    public init(a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.e = e; self.f = f
    }
    /// `self × other` (apply self first, then other).
    public func concatenated(_ o: Matrix) -> Matrix {
        Matrix(a: a * o.a + b * o.c, b: a * o.b + b * o.d,
               c: c * o.a + d * o.c, d: c * o.b + d * o.d,
               e: e * o.a + f * o.c + o.e, f: e * o.b + f * o.d + o.f)
    }
    /// Length of the transformed unit x vector (horizontal scale).
    public var xScale: Double { (a * a + b * b).squareRoot() }

    public var isIdentity: Bool { self == .identity }

    public var inverted: Matrix? {
        let det = a * d - b * c
        guard abs(det) > 1e-12 else { return nil }
        return Matrix(a: d / det, b: -b / det, c: -c / det, d: a / det,
                      e: (c * f - d * e) / det, f: (b * e - a * f) / det)
    }

    public func apply(x: Double, y: Double) -> (x: Double, y: Double) {
        (a * x + c * y + e, b * x + d * y + f)
    }

    public var pdfOperands: String {
        [a, b, c, d, e, f].map { Serializer.formatReal($0) }.joined(separator: " ")
    }
}

/// What a content stream paints, in the order PDFium creates page objects, so
/// index `i` here is `FPDFPage_GetObject(page, i)`.
public struct PaintedObject: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case text, path, image, form, shading }
    public var kind: Kind
    /// Index into the tokenizer's operations of the painting operator.
    public var operationIndex: Int
    /// First operation belonging to this object: the first path-construction
    /// operator for paths, the painting operator itself otherwise.
    public var startOperationIndex: Int
    /// CTM in force at the painting operator.
    public var ctm: Matrix
    /// Whether the path also set a clip (`W`/`W*`): transforming it would
    /// change what later content is clipped to unless the clip is re-established.
    public var clipped: Bool
    /// The clip operator used (`W` or `W*`) when `clipped`.
    public var clipOperator: String?
    public var text: TextShowing?

    public init(kind: Kind, operationIndex: Int, startOperationIndex: Int? = nil, ctm: Matrix = .identity,
                clipped: Bool = false, clipOperator: String? = nil, text: TextShowing? = nil) {
        self.kind = kind
        self.operationIndex = operationIndex
        self.startOperationIndex = startOperationIndex ?? operationIndex
        self.ctm = ctm
        self.clipped = clipped
        self.clipOperator = clipOperator
        self.text = text
    }
}

/// The text state in force at a showing operator.
public struct TextShowing: Equatable, Sendable {
    public var fontResource: String
    public var fontSize: Double
    public var charSpacing: Double
    public var wordSpacing: Double
    /// Tz as a factor (1.0 = 100%).
    public var horizontalScale: Double
    public var rise: Double
    public var renderMode: Int
    /// Tm × CTM at the start of the operator (translation is unreliable after
    /// earlier showings; the scale is what the splicer needs).
    public var matrix: Matrix
    /// Index of the `BT` operation this showing belongs to.
    public var beginTextIndex: Int
    /// Index of the matching `ET` (or the last operation if unterminated).
    public var endTextIndex: Int
    /// Whether the next showing operator in this text object continues from
    /// this one's advance with no positioning operator in between.
    public var continuesIntoNext: Bool
    /// The CTM alone (without Tm).
    public var ctm: Matrix
    /// Operations establishing the fill colour (colour space + colour) and the
    /// ExtGState in force, by index, so they can be copied verbatim.
    public var fillColorOperations: [Int]
}

/// Walks operations, tracking the graphics state well enough to reproduce
/// PDFium's object list.
public struct ContentWalker {
    private struct GState {
        var ctm = Matrix.identity
        var font: String? = nil
        var fontSize = 0.0
        var charSpacing = 0.0, wordSpacing = 0.0, hscale = 1.0, leading = 0.0, rise = 0.0
        var renderMode = 0
    }

    public let operations: [ContentOperation]
    public private(set) var objects: [PaintedObject] = []
    /// Names of resources the walker could not classify (missing XObjects etc.).
    public private(set) var problems: [String] = []
    /// The CTM in force after the last operation (content appended after the
    /// stream inherits it).
    public private(set) var finalCTM: Matrix = .identity

    /// `xobjectKind(name)` must report "Image" or "Form" (the /Subtype) for a
    /// name in the page's /XObject resources, or nil.
    public init(operations: [ContentOperation], xobjectKind: (String) -> String?, hasShading: (String) -> Bool) {
        self.operations = operations
        var stack: [GState] = []
        var g = GState()
        var tm = Matrix.identity, tlm = Matrix.identity
        var pathPoints = 0
        var pathClosedSinglePoint = false
        var pathStart: Int? = nil
        var pathClipped = false
        var pathClipOperator: String? = nil
        var beginText = -1
        var lastShowingInBT: Int? = nil   // index into `objects`
        var showingsInBT: [Int] = []      // objects created since the current BT
        var fillSpace: Int? = nil, fillColor: Int? = nil, extGState: Int? = nil
        var colorStack: [(Int?, Int?, Int?)] = []

        func num(_ ops: [PDFObject], _ i: Int) -> Double { i < ops.count ? (ops[i].doubleValue ?? 0) : 0 }

        for (i, op) in operations.enumerated() {
            let o = op.operands
            switch op.name {
            case "q": stack.append(g); colorStack.append((fillSpace, fillColor, extGState))
            case "Q":
                if let s = stack.popLast() { g = s }
                if let c = colorStack.popLast() { (fillSpace, fillColor, extGState) = c }
            case "cs": fillSpace = i; fillColor = nil
            case "g", "rg", "k", "sc", "scn":
                if ["g", "rg", "k"].contains(op.name) { fillSpace = nil }
                fillColor = i
            case "gs": extGState = i
            case "cm":
                guard o.count >= 6 else { break }
                g.ctm = Matrix(a: num(o, 0), b: num(o, 1), c: num(o, 2), d: num(o, 3), e: num(o, 4), f: num(o, 5)).concatenated(g.ctm)
            case "BT":
                tm = .identity; tlm = .identity; beginText = i; lastShowingInBT = nil; showingsInBT = []
            case "ET":
                lastShowingInBT = nil
                for k in showingsInBT { objects[k].text?.endTextIndex = i }
                showingsInBT = []
            case "Tf":
                g.font = o.first?.nameValue
                g.fontSize = num(o, 1)
            case "Tc": g.charSpacing = num(o, 0)
            case "Tw": g.wordSpacing = num(o, 0)
            case "Tz": g.hscale = num(o, 0) / 100
            case "TL": g.leading = num(o, 0)
            case "Ts": g.rise = num(o, 0)
            case "Tr": g.renderMode = Int(num(o, 0))
            case "Td":
                tlm = Matrix(a: 1, b: 0, c: 0, d: 1, e: num(o, 0), f: num(o, 1)).concatenated(tlm); tm = tlm
                lastShowingInBT = nil
            case "TD":
                g.leading = -num(o, 1)
                tlm = Matrix(a: 1, b: 0, c: 0, d: 1, e: num(o, 0), f: num(o, 1)).concatenated(tlm); tm = tlm
                lastShowingInBT = nil
            case "Tm":
                guard o.count >= 6 else { break }
                tlm = Matrix(a: num(o, 0), b: num(o, 1), c: num(o, 2), d: num(o, 3), e: num(o, 4), f: num(o, 5)); tm = tlm
                lastShowingInBT = nil
            case "T*":
                tlm = Matrix(a: 1, b: 0, c: 0, d: 1, e: 0, f: -g.leading).concatenated(tlm); tm = tlm
                lastShowingInBT = nil
            case "Tj", "'", "\"", "TJ":
                if op.name == "'" || op.name == "\"" {
                    if op.name == "\"" { g.wordSpacing = num(o, 0); g.charSpacing = num(o, 1) }
                    tlm = Matrix(a: 1, b: 0, c: 0, d: 1, e: 0, f: -g.leading).concatenated(tlm); tm = tlm
                    lastShowingInBT = nil
                }
                let strings: Int = {
                    if op.name == "TJ" { return (o.last?.arrayValue ?? []).filter { $0.stringValue != nil }.count }
                    return o.last?.stringValue != nil ? 1 : 0
                }()
                guard g.font != nil, strings > 0 else { break }
                if let last = lastShowingInBT { objects[last].text?.continuesIntoNext = true }
                let showing = TextShowing(fontResource: g.font ?? "", fontSize: g.fontSize, charSpacing: g.charSpacing,
                                          wordSpacing: g.wordSpacing, horizontalScale: g.hscale, rise: g.rise,
                                          renderMode: g.renderMode, matrix: tm.concatenated(g.ctm),
                                          beginTextIndex: beginText, endTextIndex: operations.count - 1,
                                          continuesIntoNext: false, ctm: g.ctm,
                                          fillColorOperations: [extGState, fillSpace, fillColor].compactMap { $0 })
                objects.append(PaintedObject(kind: .text, operationIndex: i, ctm: g.ctm, text: showing))
                lastShowingInBT = objects.count - 1
                showingsInBT.append(objects.count - 1)
            case "m":
                if pathStart == nil { pathStart = i }
                pathPoints += 1; pathClosedSinglePoint = false
            case "l": if pathStart == nil { pathStart = i }; pathPoints += 1
            case "c": if pathStart == nil { pathStart = i }; pathPoints += 3
            case "v", "y": if pathStart == nil { pathStart = i }; pathPoints += 3
            case "re": if pathStart == nil { pathStart = i }; pathPoints += 5
            case "h": if pathStart == nil { pathStart = i }; if pathPoints == 1 { pathClosedSinglePoint = true }
            case "S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "n":
                let stroke = ["S", "s", "B", "B*", "b", "b*"].contains(op.name)
                let fill = op.name != "n" && !["S", "s"].contains(op.name)
                let paints = stroke || fill
                if paints, pathPoints > 1 || (pathPoints == 1 && pathClosedSinglePoint && stroke && !fill) {
                    objects.append(PaintedObject(kind: .path, operationIndex: i, startOperationIndex: pathStart ?? i,
                                                 ctm: g.ctm, clipped: pathClipped, clipOperator: pathClipOperator))
                }
                pathPoints = 0; pathClosedSinglePoint = false; pathStart = nil; pathClipped = false; pathClipOperator = nil
            case "W", "W*": pathClipped = true; pathClipOperator = op.name
            case "Do":
                guard let name = o.first?.nameValue else { break }
                switch xobjectKind(name) {
                case "Image": objects.append(PaintedObject(kind: .image, operationIndex: i, ctm: g.ctm))
                case "Form": objects.append(PaintedObject(kind: .form, operationIndex: i, ctm: g.ctm))
                default: problems.append("XObject /\(name)")
                }
            case "BI":
                objects.append(PaintedObject(kind: .image, operationIndex: i, ctm: g.ctm))
            case "sh":
                if let name = o.first?.nameValue, hasShading(name) {
                    objects.append(PaintedObject(kind: .shading, operationIndex: i, ctm: g.ctm))
                } else {
                    problems.append("shading")
                }
            default:
                break
            }
        }
        finalCTM = g.ctm
    }
}
