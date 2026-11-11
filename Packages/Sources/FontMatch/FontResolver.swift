import CoreText
import Foundation

/// A concrete installed font that CoreText resolved for a request, described by
/// `Sendable` values (no `CTFont` crosses actor boundaries here).
public struct ResolvedFont: Sendable, Equatable {
    public let postScriptName: String
    public let family: String
    public let isVariable: Bool
    public let canEmbed: Bool
}

/// Resolves parsed PDF font names to installed fonts via CoreText, applying the
/// brief's rules: accept only a font whose family actually matches the request
/// (CoreText always returns *something*), exclude variable fonts from embedding,
/// and report embedding permission from the OS/2 `fsType`.
public enum FontResolver {

    /// Resolves an installed font for a parsed name, or nil if no installed family
    /// matches. Prefers the exact PostScript name, then family + traits.
    public static func resolveInstalled(_ parsed: ParsedFontName) -> ResolvedFont? {
        return CoreTextLock.withLock {
            // 1. Try the PostScript name directly, verifying the family matches.
            // Only accept it when its weight and slant agree: a bare family name
            // ("Georgia") resolves to the regular face, which is wrong for a bold run.
            if let byName = fontByPostScriptName(parsed.postScriptName),
               familyMatches(requested: parsed.family, candidate: family(of: byName)),
               traitsMatch(byName, parsed) {
                return describe(byName)
            }
            // 2. Try family + traits.
            if let byTraits = fontByFamilyAndTraits(parsed),
               familyMatches(requested: parsed.family, candidate: family(of: byTraits)) {
                return describe(byTraits)
            }
            return nil
        }
    }

    /// Whether a font has variation axes (variable font). PDF viewers draw a
    /// variable font's default instance, so these are excluded from embedding for
    /// a specific weight unless instanced.
    public static func isVariable(postScriptName: String) -> Bool {
        return CoreTextLock.withLock {
            guard let font = fontByPostScriptName(postScriptName) else { return false }
            return hasVariationAxes(font)
        }
    }

    // MARK: - CoreText helpers

    /// Whether a font's bold/italic traits agree with the requested weight/slant.
    private static func traitsMatch(_ font: CTFont, _ parsed: ParsedFontName) -> Bool {
        let traits = CTFontGetSymbolicTraits(font)
        return traits.contains(.traitBold) == (parsed.weight >= 600)
            && traits.contains(.traitItalic) == parsed.italic
    }

    private static func fontByPostScriptName(_ name: String) -> CTFont? {
        let f = CTFontCreateWithName(name as CFString, 12, nil)
        return f
    }

    private static func fontByFamilyAndTraits(_ parsed: ParsedFontName) -> CTFont? {
        var traits: [CFString: Any] = [:]
        var symbolic: CTFontSymbolicTraits = []
        if parsed.weight >= 600 { symbolic.insert(.traitBold) }
        if parsed.italic { symbolic.insert(.traitItalic) }
        traits[kCTFontSymbolicTrait] = symbolic.rawValue
        traits[kCTFontWeightTrait] = weightTrait(for: parsed.weight)

        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: parsed.family,
            kCTFontTraitsAttribute: traits,
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        guard let match = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, nil) else { return nil }
        return CTFontCreateWithFontDescriptor(match, 12, nil)
    }

    private static func describe(_ font: CTFont) -> ResolvedFont {
        let ps = (CTFontCopyPostScriptName(font) as String?) ?? ""
        return ResolvedFont(
            postScriptName: ps,
            family: family(of: font),
            isVariable: hasVariationAxes(font),
            canEmbed: embeddingAllowed(font)
        )
    }

    private static func family(of font: CTFont) -> String {
        (CTFontCopyFamilyName(font) as String?) ?? ""
    }

    private static func hasVariationAxes(_ font: CTFont) -> Bool {
        if let axes = CTFontCopyVariationAxes(font) as? [Any] {
            return !axes.isEmpty
        }
        return false
    }

    /// Reads the OS/2 `fsType` embedding permission.
    private static func embeddingAllowed(_ font: CTFont) -> Bool {
        guard let data = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?,
              data.count >= 10 else {
            return true // No OS/2 table: treat as permissive.
        }
        // fsType is a UInt16 at byte offset 8 in the OS/2 table.
        return embeddingAllowed(fsType: UInt16(data[8]) << 8 | UInt16(data[9]))
    }

    /// OpenType `fsType` rules: bits 1–3 are the licence levels (restricted,
    /// preview & print, editable). When a font sets several, the least restrictive
    /// applies (Futura ships with 0x0006 and may be embedded). Only
    /// restricted-alone and bitmap-only fonts are refused.
    static func embeddingAllowed(fsType: UInt16) -> Bool {
        if fsType & 0x0200 != 0 { return false } // bitmap embedding only
        let restricted = fsType & 0x0002 != 0
        let previewOrEditable = fsType & 0x000C != 0
        return !restricted || previewOrEditable
    }

    private static func weightTrait(for weight: Int) -> CGFloat {
        // Map 100...900 to CoreText's -1...1 weight scale (approx; 400≈0).
        switch weight {
        case ..<150: return -0.8
        case ..<250: return -0.6
        case ..<350: return -0.4
        case ..<450: return 0.0
        case ..<550: return 0.23
        case ..<650: return 0.3
        case ..<750: return 0.4
        case ..<850: return 0.56
        default: return 0.62
        }
    }

    static func familyMatches(requested: String, candidate: String) -> Bool {
        let r = normalize(requested)
        let c = normalize(candidate)
        if r == c { return true }
        // Accept optical-size variants: "Inter 18pt" for "Inter".
        if c.hasPrefix(r + " ") || r.hasPrefix(c + " ") { return true }
        return false
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: " ", with: "")
    }
}
