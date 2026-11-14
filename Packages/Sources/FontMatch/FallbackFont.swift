import CoreText
import Foundation

/// A font resolved and packaged for embedding into a PDF.
public struct EmbeddableFont: Sendable, Equatable {
    public let data: Data
    public let family: String
    public let source: FontSource
    /// PostScript name of the installed face the program came from.
    public let postScriptName: String
    /// Whether `data` is a bare CFF program rather than a TrueType sfnt.
    public var isCFF: Bool { SfntBuilder.isCFF(data) }
}

/// Produces embeddable TrueType font data for an original PDF font name, walking
/// the matching chain (installed → metric twin → look-alike) and returning the
/// first candidate that yields a static TrueType `sfnt`.
public enum FallbackFontProvider {

    public static func embeddable(forFontName rawName: String) -> EmbeddableFont? {
        let parsed = FontNameParser.parse(rawName)
        return embeddable(for: parsed)
    }

    /// The user picked `family` in the editor: the face of that family with the
    /// original run's weight and italic. Nil when it can't be embedded; see
    /// `embeddingProblem(family:matching:)` for the reason.
    public static func embeddable(family: String, matching originalFontName: String) -> EmbeddableFont? {
        if case .success(let font) = pick(family: family, matching: originalFontName) { return font }
        return nil
    }

    /// A face that can shape and draw `text`. The document's own font is tried
    /// first, so an edit keeps the page's typeface wherever possible; when it
    /// can't cover the script, CoreText is asked which installed face can, the
    /// same question it answers when laying the text out on screen.
    public static func embeddable(covering text: String, preferring originalFontName: String?) -> EmbeddableFont? {
        if let originalFontName, let face = embeddable(forFontName: originalFontName),
           EmbeddedFontBuilder.shapedRun(for: face, text: text) != nil {
            return face
        }
        guard let name = systemFaceName(covering: text) else { return nil }
        // Take the weight and slope from the font being replaced, not from
        // whichever cut of the substitute family CoreText happened to offer.
        // Without this a regular paragraph can come back set in bold, which is
        // obvious on the page even when every glyph is right.
        if let originalFontName, let family = familyName(ofFace: name),
           let matched = embeddable(family: family, matching: originalFontName),
           EmbeddedFontBuilder.shapedRun(for: matched, text: text) != nil {
            return matched
        }
        guard let face = embeddable(forFontName: name),
              EmbeddedFontBuilder.shapedRun(for: face, text: text) != nil else { return nil }
        return face
    }

    /// The family an installed face belongs to.
    static func familyName(ofFace postScriptName: String) -> String? {
        return CoreTextLock.withLock {
            let font = CTFontCreateWithName(postScriptName as CFString, 12, nil)
            let family = CTFontCopyFamilyName(font) as String
            return family.isEmpty ? nil : family
        }
    }

    /// The PostScript name of the installed face CoreText would use for `text`.
    static func systemFaceName(covering text: String) -> String? {
        return CoreTextLock.withLock {
            let base = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
            let units = Array(text.utf16)
            guard !units.isEmpty else { return nil }
            let substitute = CTFontCreateForString(base, text as CFString, CFRange(location: 0, length: units.count))
            return CTFontCopyPostScriptName(substitute) as String
        }
    }

    /// A user-facing explanation of why `family` can't be used, or nil if it can.
    public static func embeddingProblem(family: String, matching originalFontName: String) -> String? {
        if case .failure(let reason) = pick(family: family, matching: originalFontName) { return reason.text }
        return nil
    }

    private struct Reason: Error { let text: String }

    private static func pick(family: String, matching originalFontName: String) -> Result<EmbeddableFont, Reason> {
        let original = FontNameParser.parse(originalFontName)
        let wanted = ParsedFontName(family: family, weight: original.weight, italic: original.italic,
                                    category: original.category, postScriptName: family)
        guard let face = FontResolver.resolveInstalled(wanted) else {
            return .failure(Reason(text: "“\(family)” isn’t installed."))
        }
        guard face.canEmbed else {
            return .failure(Reason(text: "“\(family)” has a licence that doesn’t allow embedding in a PDF."))
        }
        switch SfntBuilder.fontProgram(postScriptName: face.postScriptName) {
        case .success(let data):
            return .success(EmbeddableFont(data: data, family: face.family, source: .userPick, postScriptName: face.postScriptName))
        case .failure(.variableInstance):
            // A variable family at a non-default weight: use the static sibling
            // families ("SF Pro" → "SF Pro Text", "SF Pro Display") if installed.
            for sibling in staticSiblings(of: family) {
                let w = ParsedFontName(family: sibling, weight: original.weight, italic: original.italic,
                                       category: original.category, postScriptName: sibling)
                if let f = FontResolver.resolveInstalled(w), f.canEmbed,
                   case .success(let data) = SfntBuilder.fontProgram(postScriptName: f.postScriptName) {
                    return .success(EmbeddableFont(data: data, family: f.family, source: .userPick, postScriptName: f.postScriptName))
                }
            }
            return .failure(Reason(text: "“\(family)” is a variable font; a PDF can only embed its regular weight. Pick a static family."))
        case .failure:
            return .failure(Reason(text: "“\(family)” isn’t in a format a PDF can embed."))
        }
    }

    /// Installed families named "<family> <Suffix>" (static cuts of a variable family).
    private static func staticSiblings(of family: String) -> [String] {
        return CoreTextLock.withLock {
            let prefix = family + " "
            let all = (CTFontManagerCopyAvailableFontFamilyNames() as? [String]) ?? []
            return all.filter { $0.hasPrefix(prefix) }.sorted { a, b in
                // Prefer the text-size cut over display/other cuts.
                let ra = a.hasSuffix("Text") ? 0 : 1, rb = b.hasSuffix("Text") ? 0 : 1
                return ra != rb ? ra < rb : a < b
            }
        }
    }

    public static func embeddable(for parsed: ParsedFontName) -> EmbeddableFont? {
        for (psName, family, source) in candidates(for: parsed) {
            if let data = SfntBuilder.trueTypeData(postScriptName: psName) {
                return EmbeddableFont(data: data, family: family, source: source, postScriptName: psName)
            }
        }
        return nil
    }

    /// Ordered (postScriptName, family, source) candidates to try for embedding.
    private static func candidates(for parsed: ParsedFontName) -> [(String, String, FontSource)] {
        var result: [(String, String, FontSource)] = []

        if let installed = FontResolver.resolveInstalled(parsed), installed.canEmbed {
            result.append((installed.postScriptName, installed.family, .installed))
        }
        if let twinFamily = MetricTwins.twin(for: parsed.family) {
            let twinParsed = ParsedFontName(family: twinFamily, weight: parsed.weight,
                                            italic: parsed.italic, category: parsed.category,
                                            postScriptName: twinFamily)
            if let twin = FontResolver.resolveInstalled(twinParsed), twin.canEmbed {
                result.append((twin.postScriptName, twin.family, .sameWidths))
            }
        }
        if let lookAlike = LookAlike.closest(to: parsed), lookAlike.canEmbed {
            result.append((lookAlike.postScriptName, lookAlike.family, .lookAlike))
        }
        return result
    }
}
