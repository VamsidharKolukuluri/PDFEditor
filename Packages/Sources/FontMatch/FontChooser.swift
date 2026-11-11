import Foundation

/// Where a chosen font came from, mapping to the badge vocabulary in the brief.
public enum FontSource: Sendable, Equatable {
    case original      // green · "original"
    case installed     // green · "installed"
    case sameWidths    // blue  · "same widths"
    case lookAlike     // amber · "look-alike"
    case userPick      // accent · "your pick"
    case unavailable   // no usable font found

    public var badgeWord: String {
        switch self {
        case .original: return "original"
        case .installed: return "installed"
        case .sameWidths: return "same widths"
        case .lookAlike: return "look-alike"
        case .userPick: return "your pick"
        case .unavailable: return "unavailable"
        }
    }
}

/// The resolved font decision for an edit, with a plain reason for the UI.
public struct FontChoice: Sendable, Equatable {
    public let source: FontSource
    public let family: String
    public let postScriptName: String?
    public let canEmbed: Bool
    public let reason: String
    /// A family to offer for download when a better option exists online.
    public let downloadSuggestion: String?
}

/// Implements the font-matching chain (steps 1–5 of the brief). Step 1 (reuse the
/// document's own font) is decided upstream by a PDFium round-trip; pass
/// `originalUsable: true` to short-circuit to it.
public enum FontChooser {

    public static func choose(
        parsed: ParsedFontName,
        originalUsable: Bool,
        missingCharacters: [Character] = []
    ) -> FontChoice {
        if originalUsable {
            return FontChoice(
                source: .original, family: parsed.family, postScriptName: parsed.postScriptName,
                canEmbed: true, reason: "Uses the document’s own font.", downloadSuggestion: nil
            )
        }

        let missingDescription = describeMissing(missingCharacters)

        // 2. Installed exact family (must be embeddable and not variable).
        if let installed = FontResolver.resolveInstalled(parsed),
           installed.canEmbed, !installed.isVariable {
            return FontChoice(
                source: .installed, family: installed.family, postScriptName: installed.postScriptName,
                canEmbed: true,
                reason: "\(parsed.family) is installed\(missingDescription).",
                downloadSuggestion: nil
            )
        }

        // 3. Metric twin (same widths), if installed; else offer it for download.
        if let twinFamily = MetricTwins.twin(for: parsed.family) {
            let twinParsed = ParsedFontName(
                family: twinFamily, weight: parsed.weight, italic: parsed.italic,
                category: parsed.category, postScriptName: twinFamily
            )
            if let twin = FontResolver.resolveInstalled(twinParsed), twin.canEmbed, !twin.isVariable {
                return FontChoice(
                    source: .sameWidths, family: twin.family, postScriptName: twin.postScriptName,
                    canEmbed: true,
                    reason: "\(twinFamily) matches \(parsed.family)’s widths, so lines keep their length.",
                    downloadSuggestion: nil
                )
            }
            return FontChoice(
                source: .sameWidths, family: twinFamily, postScriptName: nil, canEmbed: false,
                reason: "\(twinFamily) matches \(parsed.family)’s widths but isn’t installed.",
                downloadSuggestion: twinFamily
            )
        }

        // 5. Closest installed look-alike in the same category.
        if let lookAlike = LookAlike.closest(to: parsed) {
            return FontChoice(
                source: .lookAlike, family: lookAlike.family, postScriptName: lookAlike.postScriptName,
                canEmbed: lookAlike.canEmbed,
                reason: "Closest installed look-alike for \(parsed.family)\(missingDescription).",
                downloadSuggestion: nil
            )
        }

        return FontChoice(
            source: .unavailable, family: parsed.family, postScriptName: nil, canEmbed: false,
            reason: "No usable font found for \(parsed.family).", downloadSuggestion: nil
        )
    }

    /// Computes the live font choice for a badge: the original font is used when
    /// every typed character (ignoring whitespace) is in the document's coverage
    /// for that font; otherwise the matching chain picks a replacement.
    public static func badge(originalFontName: String, coverage: Set<Character>, typed: String) -> FontChoice {
        let parsed = FontNameParser.parse(originalFontName)
        let missing = Set(typed).subtracting(coverage).filter { !$0.isWhitespace }
        return choose(parsed: parsed, originalUsable: missing.isEmpty, missingCharacters: Array(missing).sorted())
    }

    private static func describeMissing(_ chars: [Character]) -> String {
        guard !chars.isEmpty else { return "" }
        let list = chars.map { "‘\($0)’" }.joined(separator: " ")
        return "; the original font is missing \(list)"
    }
}
