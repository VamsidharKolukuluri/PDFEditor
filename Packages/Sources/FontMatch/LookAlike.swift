import Foundation

/// Finds a close installed look-alike in the same category. A full implementation
/// ranks candidates by width error against the PDF's measured run widths; this
/// returns the nearest installed, embeddable, non-variable family in the same
/// category from a curated candidate list (width ranking is a planned refinement).
public enum LookAlike {
    private static let candidates: [FontCategory: [String]] = [
        .sans: ["Helvetica Neue", "Helvetica", "Arial", "Verdana", "Tahoma"],
        .serif: ["Times New Roman", "Georgia", "Times", "Palatino", "Charter"],
        .mono: ["Menlo", "Courier New", "Courier", "Monaco"],
    ]

    public static func closest(to parsed: ParsedFontName) -> ResolvedFont? {
        let list = candidates[parsed.category] ?? candidates[.sans]!
        for family in list {
            let probe = ParsedFontName(
                family: family, weight: parsed.weight, italic: parsed.italic,
                category: parsed.category, postScriptName: family
            )
            if let resolved = FontResolver.resolveInstalled(probe),
               resolved.canEmbed, !resolved.isVariable {
                return resolved
            }
        }
        return nil
    }
}
