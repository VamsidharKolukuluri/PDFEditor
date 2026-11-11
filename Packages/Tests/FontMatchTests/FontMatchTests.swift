import CoreText
import Foundation
import Testing
@testable import FontMatch

@Test
func fontMatchModuleLoads() {
    #expect(FontMatch.version == "0.1")
}

/// Test 10 — the name-parsing table from the brief.
@Suite
struct FontNameParsingTests {
    struct Case {
        let input: String
        let family: String
        let weight: Int
        let italic: Bool
    }

    static let cases: [Case] = [
        Case(input: "ABCDEF+Calibri-BoldItalic", family: "Calibri", weight: 700, italic: true),
        Case(input: "ArialMT", family: "Arial", weight: 400, italic: false),
        Case(input: "Arial-BoldMT", family: "Arial", weight: 700, italic: false),
        Case(input: "TimesNewRomanPSMT", family: "Times New Roman", weight: 400, italic: false),
        Case(input: "TimesNewRomanPS-BoldItalicMT", family: "Times New Roman", weight: 700, italic: true),
        Case(input: "Times-Roman", family: "Times", weight: 400, italic: false),
        Case(input: "Helvetica-Oblique", family: "Helvetica", weight: 400, italic: true),
        Case(input: "Calibri,Bold", family: "Calibri", weight: 700, italic: false),
        Case(input: "SegoeUI-Semibold", family: "Segoe UI", weight: 600, italic: false),
        Case(input: "OpenSans-SemiBoldItalic", family: "Open Sans", weight: 600, italic: true),
        Case(input: "MinionPro-Regular", family: "Minion Pro", weight: 400, italic: false),
        Case(input: "CourierNewPSMT", family: "Courier New", weight: 400, italic: false),
    ]

    @Test(arguments: cases)
    func parsesName(_ c: Case) {
        let parsed = FontNameParser.parse(c.input)
        #expect(parsed.family == c.family, "family for \(c.input): got \(parsed.family)")
        #expect(parsed.weight == c.weight, "weight for \(c.input): got \(parsed.weight)")
        #expect(parsed.italic == c.italic, "italic for \(c.input): got \(parsed.italic)")
    }

    @Test
    func courierIsMono() {
        #expect(FontNameParser.parse("CourierNewPSMT").category == .mono)
    }

    @Test
    func timesIsSerif() {
        #expect(FontNameParser.parse("TimesNewRomanPSMT").category == .serif)
    }

    @Test
    func calibriIsSans() {
        #expect(FontNameParser.parse("ABCDEF+Calibri-BoldItalic").category == .sans)
    }
}

/// Test 10 — the metric-twin table from the brief.
@Suite
struct MetricTwinTests {
    @Test(arguments: [
        ("Calibri", "Carlito"),
        ("Cambria", "Caladea"),
        ("Arial", "Liberation Sans"),
        ("Helvetica", "Liberation Sans"),
        ("Arial Narrow", "Liberation Sans Narrow"),
        ("Times New Roman", "Liberation Serif"),
        ("Times", "Liberation Serif"),
        ("Courier New", "Liberation Mono"),
        ("Courier", "Liberation Mono"),
        ("Georgia", "Gelasio"),
        ("Segoe UI", "Selawik"),
    ])
    func twin(_ family: String, _ expected: String) {
        #expect(MetricTwins.twin(for: family) == expected)
    }

    @Test
    func unknownFamilyHasNoTwin() {
        #expect(MetricTwins.twin(for: "Comic Sans MS") == nil)
    }
}

@Suite
struct FontResolverTests {
    @Test
    func resolvesInstalledHelvetica() {
        let parsed = FontNameParser.parse("Helvetica")
        let resolved = FontResolver.resolveInstalled(parsed)
        #expect(resolved != nil)
        #expect(resolved.map { FontResolver.familyMatches(requested: "Helvetica", candidate: $0.family) } == true)
    }

    @Test
    func unknownFamilyDoesNotResolve() {
        let parsed = FontNameParser.parse("Zzyzx Nonexistent Family")
        #expect(FontResolver.resolveInstalled(parsed) == nil)
    }
}

@Suite
struct FontChooserTests {
    @Test
    func originalUsableShortCircuits() {
        let choice = FontChooser.choose(parsed: FontNameParser.parse("ABCDEF+Calibri"), originalUsable: true)
        #expect(choice.source == .original)
        #expect(choice.source.badgeWord == "original")
    }

    @Test
    func calibriFallsBackToCarlitoWidths() {
        // Calibri is rarely installed on macOS; its metric twin is Carlito.
        let choice = FontChooser.choose(parsed: FontNameParser.parse("Calibri"), originalUsable: false)
        #expect(choice.source == .sameWidths || choice.source == .installed)
        if choice.source == .sameWidths { #expect(choice.family == "Carlito" || choice.downloadSuggestion == "Carlito") }
    }

    @Test
    func helveticaFallsBackToInstalled() {
        let choice = FontChooser.choose(parsed: FontNameParser.parse("Helvetica"), originalUsable: false)
        #expect(choice.source == .installed || choice.source == .sameWidths)
        #expect(choice.canEmbed || choice.downloadSuggestion != nil)
    }
}

@Suite
struct SfntBuilderTests {
    @Test
    func buildsTrueTypeDataForTimes() {
        // Times is a TrueType .ttc face on macOS; expect a non-trivial sfnt.
        let parsed = FontNameParser.parse("Times-Bold")
        if let resolved = FontResolver.resolveInstalled(parsed) {
            let data = SfntBuilder.trueTypeData(postScriptName: resolved.postScriptName)
            print("SFNT \(resolved.postScriptName) bytes=\(data?.count ?? -1)")
            if let data { #expect(data.count > 1000) }
        }
    }
    @Test
    func embeddableForTimesBold() {
        let e = FallbackFontProvider.embeddable(forFontName: "Times-Bold")
        print("EMBEDDABLE \(String(describing: e.map { ($0.family, $0.source, $0.data.count) }))")
        #expect(e != nil)
    }
}

@Suite
struct FontReportTests {
    @Test
    func reportMarksOriginalMissingChars() {
        // Coverage has only the original title's letters; typing "Z" and "6" misses.
        let coverage = Set("Quarterly Report")
        let report = FontReporter.report(originalFontName: "Times-Bold", coverage: coverage, typed: "Zonal Report 2026")
        #expect(report.missing.contains("Z"))
        let original = report.options.first { $0.source == .original }
        #expect(original?.available == false)
        #expect(original?.missingNote?.contains("Z") == true)
        #expect(report.asksFor.contains("serif"))
    }

    @Test
    func reportOriginalUsableWhenCovered() {
        let coverage = Set("Quarterly Report 0123456789")
        let report = FontReporter.report(originalFontName: "Times-Bold", coverage: coverage, typed: "Report 2024")
        #expect(report.missing.isEmpty)
        #expect(report.currentSource == .original)
    }
}

@Suite
struct MetadataParseTests {
    static let sample = """
    name: "Roboto"
    fonts {
      name: "Roboto"
      style: "normal"
      weight: 400
      filename: "Roboto-Regular.ttf"
    }
    fonts {
      name: "Roboto"
      style: "normal"
      weight: 700
      filename: "Roboto-Bold.ttf"
    }
    fonts {
      name: "Roboto"
      style: "italic"
      weight: 400
      filename: "Roboto-Italic.ttf"
    }
    """

    @Test func picksBoldRegular() {
        #expect(GoogleFontsDownloader.pickFilename(from: Self.sample, weight: 700, italic: false) == "Roboto-Bold.ttf")
    }
    @Test func picksItalic() {
        #expect(GoogleFontsDownloader.pickFilename(from: Self.sample, weight: 400, italic: true) == "Roboto-Italic.ttf")
    }
    @Test func picksNearestWeight() {
        #expect(GoogleFontsDownloader.pickFilename(from: Self.sample, weight: 500, italic: false) == "Roboto-Regular.ttf")
    }
}

@Suite
struct EmbeddingPermissionTests {
    @Test(arguments: [
        (UInt16(0x0000), true),   // installable
        (UInt16(0x0008), true),   // editable
        (UInt16(0x0004), true),   // preview & print
        (UInt16(0x0002), false),  // restricted only
        (UInt16(0x0006), true),   // Futura: restricted + preview & print → least restrictive wins
        (UInt16(0x000A), true),
        (UInt16(0x0200), false),  // bitmap only
        (UInt16(0x0108), true),   // editable, no subsetting
    ])
    func fsTypeRule(_ fsType: UInt16, _ allowed: Bool) {
        #expect(FontResolver.embeddingAllowed(fsType: fsType) == allowed)
    }

    /// Futura ships with macOS (Supplemental) and fsType 6.
    @Test
    func futuraIsEmbeddable() {
        guard FontResolver.resolveInstalled(FontNameParser.parse("Futura")) != nil else { return }
        let problem = FallbackFontProvider.embeddingProblem(family: "Futura", matching: "Helvetica") ?? ""
        #expect(FallbackFontProvider.embeddable(family: "Futura", matching: "Helvetica") != nil, Comment(rawValue: problem))
    }

    /// CFF-outline fonts (e.g. SF Mono, SF Pro Text — user-installed) embed as bare CFF.
    @Test
    func cffFontsProduceABareCFFProgram() {
        for family in ["SF Mono", "SF Pro Text", "SF Pro Display"] {
            guard let face = FontResolver.resolveInstalled(FontNameParser.parse(family)) else { continue }
            guard case .success(let data) = SfntBuilder.fontProgram(postScriptName: face.postScriptName) else {
                Issue.record("\(family) produced no program"); continue
            }
            #expect(SfntBuilder.isCFF(data), "\(family) should be bare CFF")
            #expect(FallbackFontProvider.embeddable(family: family, matching: "Helvetica") != nil)
        }
    }

    /// A variable font embeds its default instance without the variation tables;
    /// another weight falls back to a static sibling family when one is installed.
    @Test
    func variableFontDefaultInstanceEmbeds() {
        guard let face = FontResolver.resolveInstalled(FontNameParser.parse("SF Pro")), face.isVariable else { return }
        guard case .success(let data) = SfntBuilder.fontProgram(postScriptName: face.postScriptName) else {
            Issue.record("SF Pro regular should embed"); return
        }
        #expect(!SfntBuilder.isCFF(data))
        let fvar = Data("fvar".utf8)
        #expect(data.range(of: fvar, in: 0..<min(data.count, 4096)) == nil, "variation tables should be stripped")
        let bold = FallbackFontProvider.embeddable(family: "SF Pro", matching: "Helvetica-Bold")
        let hasSibling = FontResolver.resolveInstalled(FontNameParser.parse("SF Pro Text")) != nil
        let problem = FallbackFontProvider.embeddingProblem(family: "SF Pro", matching: "Helvetica-Bold") ?? ""
        if hasSibling { #expect(bold != nil, Comment(rawValue: problem)) }
    }

    @Test
    func problemsAreExplained() {
        let reason = FallbackFontProvider.embeddingProblem(family: "Zzyzx Nonexistent Family", matching: "Helvetica")
        #expect(reason?.contains("isn’t installed") == true)
    }
}

@Suite struct EmbeddedFontPackageTests {
    @Test func helveticaSubsetIsSmallAndKeepsGlyphIds() throws {
        let face = try #require(FallbackFontProvider.embeddable(forFontName: "Helvetica"))
        let package = try #require(EmbeddedFontBuilder.package(for: face, text: "Zürich 2026"))
        #expect(!package.isCFF)
        // A subset carries the text plus printable ASCII, so later edits reuse it.
        #expect(package.program.count < face.data.count / 4, "subset is \(package.program.count) bytes (full: \(face.data.count))")
        for scalar in "AZaz09 .,-".unicodeScalars {
            let gid = try #require(EmbeddedFontBuilder.glyphs(for: String(Character(scalar)), face: face)?.first)
            #expect(package.widths[gid] != nil, "subset lacks '\(Character(scalar))'")
        }
        let gids = try #require(EmbeddedFontBuilder.glyphs(for: "Zürich 2026", face: face))
        #expect(Set(gids).isSubset(of: Set(package.widths.keys)))
        #expect(package.widths.values.allSatisfy { $0 > 0 })
        #expect(package.ascent > 600 && package.descent < 0 && package.capHeight > 500)
        // Structure: a glyf font with the same glyph count, no variation/cmap tables.
        // (Loading it through CTFontManager here would deadlock with the font
        // matching other suites do concurrently; PDFium renders it in SpliceEmbeddingTests.)
        let tables = sfntTableTags(package.program)
        #expect(tables.isSuperset(of: ["glyf", "loca", "head", "hhea", "hmtx", "maxp"]), "\(tables)")
        #expect(tables.isDisjoint(with: ["fvar", "gvar", "cmap", "GSUB", "GPOS"]))
        #expect(numGlyphs(face.data) == numGlyphs(package.program))
    }

    @Test func missingGlyphsAreReported() throws {
        let face = try #require(FallbackFontProvider.embeddable(forFontName: "Helvetica"))
        #expect(EmbeddedFontBuilder.glyphs(for: "漢字", face: face) == nil)
        #expect(EmbeddedFontBuilder.package(for: face, text: "漢字") == nil)
    }
}


/// Table tags of an sfnt.
func sfntTableTags(_ data: Data) -> Set<String> {
    let b = [UInt8](data)
    guard b.count > 12 else { return [] }
    let n = Int(b[4]) << 8 | Int(b[5])
    var tags = Set<String>()
    for i in 0..<n where 12 + i * 16 + 4 <= b.count {
        tags.insert(String(decoding: b[(12 + i * 16)..<(12 + i * 16 + 4)], as: UTF8.self))
    }
    return tags
}

/// maxp.numGlyphs of an sfnt.
func numGlyphs(_ data: Data) -> Int {
    let b = [UInt8](data)
    guard b.count > 12 else { return -1 }
    let n = Int(b[4]) << 8 | Int(b[5])
    for i in 0..<n {
        let rec = 12 + i * 16
        guard rec + 16 <= b.count else { break }
        if String(decoding: b[rec..<rec + 4], as: UTF8.self) == "maxp" {
            let off = Int(b[rec + 8]) << 24 | Int(b[rec + 9]) << 16 | Int(b[rec + 10]) << 8 | Int(b[rec + 11])
            return off + 5 < b.count ? Int(b[off + 4]) << 8 | Int(b[off + 5]) : -1
        }
    }
    return -1
}


@Suite struct CFFSubsetTests {
    /// SF Mono / SF Pro Text (CFF) subset to a fraction of their size while
    /// keeping glyph ids; the splice tests render the result through PDFium.
    @Test func cffProgramsShrink() throws {
        for family in ["SF Mono", "SF Pro Text"] {
            guard let face = FallbackFontProvider.embeddable(family: family, matching: "Helvetica"), face.isCFF else { continue }
            let package = try #require(EmbeddedFontBuilder.package(for: face, text: "Subset 123"))
            #expect(package.isCFF)
            // CFF subsetting replaces unused charstrings; the rest of the structure stays.
            #expect(package.program.count < face.data.count * 3 / 4, "\(family): \(package.program.count) of \(face.data.count)")
            #expect(package.program.first == 1) // still a CFF header
            // Re-subsetting the subset with the same glyphs is a fixed point in size.
            let again = try #require(CFFSubsetter.subset(package.program, glyphs: Set(package.widths.keys)))
            #expect(abs(again.count - package.program.count) <= 8)
        }
    }

    @Test func garbageIsRefusedNotCrashed() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let bytes = [1, 0, 4, 1] + (0..<Int.random(in: 0...300, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
            _ = CFFSubsetter.subset(Data(bytes), glyphs: [1, 2, 3])
        }
    }
}
