import Foundation

/// One selectable font option shown in the popover.
public struct FontOption: Sendable, Equatable, Identifiable {
    public var id: String { "\(source)-\(family)" }
    public let family: String
    public let source: FontSource
    /// Whether this option can be used right now (installed & embeddable).
    public let available: Bool
    /// For the original font when it can't be used: the characters it lacks.
    public let missingNote: String?
    /// A family to offer for download when it isn't installed.
    public let downloadFamily: String?
}

/// Everything the font popover needs: what the PDF asks for, the current reason,
/// the missing characters, and the ranked options with status.
public struct FontReport: Sendable, Equatable {
    public let originalName: String
    /// e.g. "Calibri Bold · sans".
    public let asksFor: String
    public let currentReason: String
    public let currentSource: FontSource
    public let missing: [Character]
    public let options: [FontOption]
}

public enum FontReporter {

    public static func report(originalFontName: String, coverage: Set<Character>, typed: String) -> FontReport {
        let parsed = FontNameParser.parse(originalFontName)
        let missing = Set(typed).subtracting(coverage).filter { !$0.isWhitespace }.sorted()
        let originalUsable = missing.isEmpty
        let current = FontChooser.choose(parsed: parsed, originalUsable: originalUsable, missingCharacters: missing)

        var options: [FontOption] = []

        // 1. Original font (disabled when it can't encode the text).
        options.append(FontOption(
            family: parsed.family, source: .original, available: originalUsable,
            missingNote: originalUsable ? nil : "missing " + missing.map(String.init).joined(separator: " "),
            downloadFamily: nil
        ))

        // 2. Installed exact family.
        if let installed = FontResolver.resolveInstalled(parsed), installed.canEmbed, !installed.isVariable {
            options.append(FontOption(family: installed.family, source: .installed,
                                      available: true, missingNote: nil, downloadFamily: nil))
        }

        // 3. Metric twin (installed, or offered for download).
        if let twin = MetricTwins.twin(for: parsed.family) {
            let twinParsed = ParsedFontName(family: twin, weight: parsed.weight, italic: parsed.italic,
                                            category: parsed.category, postScriptName: twin)
            let installed = FontResolver.resolveInstalled(twinParsed)?.canEmbed == true
            options.append(FontOption(family: twin, source: .sameWidths, available: installed,
                                      missingNote: nil, downloadFamily: installed ? nil : twin))
        }

        // 4. Closest installed look-alike.
        if let look = LookAlike.closest(to: parsed) {
            options.append(FontOption(family: look.family, source: .lookAlike,
                                      available: true, missingNote: nil, downloadFamily: nil))
        }

        let category: String
        switch parsed.category { case .sans: category = "sans"; case .serif: category = "serif"; case .mono: category = "mono" }
        let weightWord = parsed.weight >= 700 ? " Bold" : (parsed.weight >= 600 ? " Semibold" : "")
        let italicWord = parsed.italic ? " Italic" : ""
        let asksFor = "\(parsed.family)\(weightWord)\(italicWord) · \(category)"

        return FontReport(
            originalName: originalFontName, asksFor: asksFor,
            currentReason: current.reason, currentSource: current.source,
            missing: missing, options: options
        )
    }
}
