import Foundation

/// Decides which of a unit's styles each character of its replacement text is
/// set in, so a shaped rewrite keeps a bold lead-in bold and a superscript
/// small.
///
/// The old text's runs give every old character a style. Characters the edit
/// kept — a common prefix and a common suffix — keep theirs; characters that
/// were typed take the style of the character just before the change. This is
/// the rule the Latin planner has used all along, applied per unicode scalar.
public enum ShapedStyleCarrier {

    public struct Style: Equatable, Sendable {
        public var fontName: String
        public var size: Double
    }

    public struct Carried: Sendable {
        /// Distinct styles, dominant first; a face index refers into this.
        public var styles: [Style]
        /// Index of the style most of the old text was set in — always 0.
        public var dominant: Int
        /// One entry per unicode scalar of the new text.
        public var faceOfScalar: [Int]

        /// The characters of `text` that fall in one style, for coverage checks.
        public func text(ofStyle index: Int, in text: String) -> String {
            var out = String.UnicodeScalarView()
            for (scalar, face) in zip(text.unicodeScalars, faceOfScalar) where face == index { out.append(scalar) }
            return String(out)
        }
    }

    /// Carries the unit's styles onto `newText`.
    public static func carry(unit: TextUnit, newText: String) -> Carried {
        // The old text as the editor showed it: lines of a paragraph are joined
        // with spaces, which is what the person edited.
        var oldScalars: [UInt32] = []
        var oldStyleKeys: [Style] = []
        for (lineIndex, line) in unit.lines.enumerated() {
            if lineIndex > 0, unit.lines.count > 1 {
                oldScalars.append(0x20)
                oldStyleKeys.append(oldStyleKeys.last ?? Style(fontName: line.runs.first?.fontName ?? "", size: line.fontSize))
            }
            // A run that is only whitespace doesn't define a style: producers
            // often draw spaces with a different font at a nominal size — a
            // 1pt Helvetica between 9pt Arabic words — and taking that as a
            // style of its own would shape every space at a ninth of its size
            // and run the words together. Spaces take the style beside them.
            var pendingSpaces: [UInt32] = []
            var lastStyle: Style? = oldStyleKeys.last
            func flushSpaces(as style: Style) {
                for scalar in pendingSpaces { oldScalars.append(scalar); oldStyleKeys.append(style) }
                pendingSpaces.removeAll()
            }
            for run in line.runs {
                let isSpace = run.text.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
                if isSpace || run.fontName.isEmpty {
                    pendingSpaces.append(contentsOf: run.text.unicodeScalars.map(\.value))
                    continue
                }
                let style = Style(fontName: run.fontName, size: run.fontSize)
                flushSpaces(as: lastStyle ?? style)
                lastStyle = style
                for scalar in run.text.unicodeScalars {
                    oldScalars.append(scalar.value)
                    oldStyleKeys.append(style)
                }
            }
            flushSpaces(as: lastStyle ?? Style(fontName: line.runs.first?.fontName ?? "", size: line.fontSize))
        }

        // Distinct styles, dominant (most characters) first.
        var counts: [Style: Int] = [:]
        var order: [Style] = []
        for style in oldStyleKeys {
            if counts[style] == nil { order.append(style) }
            counts[style, default: 0] += 1
        }
        if order.isEmpty {
            order = [Style(fontName: unit.lines.first?.runs.first?.fontName ?? "", size: unit.lines.first?.fontSize ?? 12)]
        }
        let dominant = order.max { counts[$0, default: 0] < counts[$1, default: 0] } ?? order[0]
        let styles = [dominant] + order.filter { $0 != dominant }
        func index(of style: Style) -> Int { styles.firstIndex(of: style) ?? 0 }

        // Prefix and suffix the edit kept.
        let newScalars = newText.unicodeScalars.map(\.value)
        var p = 0
        while p < oldScalars.count, p < newScalars.count, oldScalars[p] == newScalars[p] { p += 1 }
        var s = 0
        while s < min(oldScalars.count, newScalars.count) - p,
              oldScalars[oldScalars.count - 1 - s] == newScalars[newScalars.count - 1 - s] { s += 1 }

        var faceOfScalar = [Int](repeating: 0, count: newScalars.count)
        for i in 0..<p { faceOfScalar[i] = index(of: oldStyleKeys[i]) }
        let donor = oldStyleKeys.isEmpty ? styles[0] : oldStyleKeys[max(0, min(p, oldScalars.count) - 1)]
        for i in p..<max(p, newScalars.count - s) { faceOfScalar[i] = index(of: donor) }
        for k in 0..<s {
            faceOfScalar[newScalars.count - 1 - k] = index(of: oldStyleKeys[oldScalars.count - 1 - k])
        }
        return Carried(styles: styles, dominant: 0, faceOfScalar: faceOfScalar)
    }
}

extension ShapedStyleCarrier.Style: Hashable {}
