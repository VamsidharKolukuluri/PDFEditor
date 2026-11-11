import Foundation

public enum FontCategory: Sendable, Equatable {
    case sans, serif, mono
}

/// A PDF font name parsed into family, weight, italic and category.
public struct ParsedFontName: Sendable, Equatable {
    public var family: String
    public var weight: Int        // 100...900
    public var italic: Bool
    public var category: FontCategory
    /// The original name with any subset tag removed (useful as a PostScript name).
    public var postScriptName: String
}

/// Parses messy PDF font names per the brief. Names are trusted over flags.
public enum FontNameParser {

    /// Style keywords mapped to weights. Compound keywords are checked before
    /// their substrings (e.g. "extrabold" before "bold").
    private static let weightKeywords: [(String, Int)] = [
        ("extralight", 200), ("ultralight", 200),
        ("extrabold", 800), ("ultrabold", 800),
        ("semibold", 600), ("demibold", 600),
        ("thin", 100), ("light", 300), ("medium", 500),
        ("black", 900), ("heavy", 900),
        ("bold", 700),
        ("book", 400), ("regular", 400), ("normal", 400), ("roman", 400),
    ]

    /// Style words peeled from a CamelCase/spaced family when there is no
    /// explicit separator. "Roman" is deliberately excluded (TimesNewRomanPSMT).
    private static let peelableStyleWords: Set<String> = [
        "regular", "bold", "italic", "oblique", "light", "medium", "semibold",
        "demibold", "extrabold", "ultrabold", "extralight", "ultralight",
        "black", "heavy", "thin", "book", "normal",
    ]

    private static let suffixTokens: Set<String> = ["mt", "ps", "psmt"]

    public static func parse(_ rawName: String) -> ParsedFontName {
        let name = stripSubsetTag(rawName)

        // Separate family part from an explicit style part.
        var familyPart = name
        var stylePart: String? = nil
        if let comma = name.firstIndex(of: ",") {
            familyPart = String(name[..<comma])
            stylePart = String(name[name.index(after: comma)...])
        } else if let hyphen = name.lastIndex(of: "-") {
            familyPart = String(name[..<hyphen])
            stylePart = String(name[name.index(after: hyphen)...])
        }

        var familyWords = splitWords(familyPart)
        familyWords.removeAll { suffixTokens.contains($0.lowercased()) }

        // Collect the style string used for weight/italic detection.
        var styleString: String
        if let stylePart {
            styleString = stylePart
        } else {
            // No separator: peel trailing style words off the family itself.
            var peeled: [String] = []
            while let last = familyWords.last, peelableStyleWords.contains(last.lowercased()) {
                peeled.insert(last, at: 0)
                familyWords.removeLast()
            }
            styleString = peeled.joined(separator: " ")
        }

        let lowerStyle = styleString.lowercased()
        var weight = 400
        for (keyword, w) in weightKeywords where lowerStyle.contains(keyword) {
            weight = w
            break
        }
        let italic = lowerStyle.contains("italic") || lowerStyle.contains("oblique")

        let family = familyWords.joined(separator: " ")
        let category = detectCategory(fullName: name)

        return ParsedFontName(
            family: family, weight: weight, italic: italic,
            category: category, postScriptName: name
        )
    }

    // MARK: - Helpers

    static func stripSubsetTag(_ name: String) -> String {
        // A subset tag is six uppercase letters followed by '+'.
        guard name.count > 7 else { return name }
        let prefix = name.prefix(7)
        if prefix.count == 7, prefix.last == "+",
           prefix.dropLast().allSatisfy({ $0.isUppercase && $0.isLetter }) {
            return String(name.dropFirst(7))
        }
        return name
    }

    static func detectCategory(fullName: String) -> FontCategory {
        let n = fullName.lowercased()
        let mono = ["mono", "courier", "consol", "code", "menlo"]
        let serif = ["times", "roman", "georgia", "garamond", "cambria",
                     "palatino", "minion", "baskerville", "caslon"]
        if mono.contains(where: n.contains) { return .mono }
        if serif.contains(where: n.contains) { return .serif }
        return .sans
    }

    /// Splits a token into words on whitespace and CamelCase boundaries, keeping
    /// acronyms together (SegoeUI → "Segoe UI", TimesNewRoman → "Times New Roman").
    static func splitWords(_ input: String) -> [String] {
        var words: [String] = []
        for chunk in input.split(whereSeparator: { $0 == " " || $0 == "_" }) {
            words.append(contentsOf: splitCamel(String(chunk)))
        }
        return words
    }

    private static func splitCamel(_ s: String) -> [String] {
        guard !s.isEmpty else { return [] }
        let chars = Array(s)
        var result: [String] = []
        var current = String(chars[0])
        for i in 1..<chars.count {
            let prev = chars[i - 1]
            let cur = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            let lowerToUpper = prev.isLowercase && cur.isUppercase
            // Acronym run ending: "UIElement" -> UI|Element (upper,upper,lower).
            let acronymEnd = prev.isUppercase && cur.isUppercase && (next?.isLowercase ?? false)
            let digitBoundary = (prev.isLetter && cur.isNumber) || (prev.isNumber && cur.isLetter)
            if lowerToUpper || acronymEnd || digitBoundary {
                result.append(current)
                current = String(cur)
            } else {
                current.append(cur)
            }
        }
        result.append(current)
        return result
    }
}
