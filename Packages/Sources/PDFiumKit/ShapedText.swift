import Foundation
import PDFSyntax

/// Turns a shaped run — the glyphs CoreText produced for a piece of text, in the
/// order they appear on the page — into content-stream operators.
///
/// Scripts like Arabic, Hebrew, Devanagari and Thai don't draw one glyph per
/// character: letters join and change form, vowel signs move to the other side
/// of the consonant they follow, and whole runs read right to left. So the text
/// can't be written code by code the way Latin is. Instead the glyphs are
/// written as Identity-H codes with explicit positioning, which reproduces
/// CoreText's layout exactly, and the original characters are carried alongside
/// so the text still extracts, copies and reads aloud correctly.
enum ShapedText {

    struct Fragment {
        /// Operators to put in place of the old showing operator.
        var operators: String
        /// Total advance of the run in 1/1000 em.
        var advance: Double
    }

    /// Builds the showing operators. `shift` is an initial offset in 1/1000 em
    /// for alignment, `trailing` one appended afterwards so a following showing
    /// operator still starts where it used to.
    static func fragment(_ run: ShapedRun, resourceName: String, fontSize: Double,
                         shift: Double = 0, trailing: Double = 0, justifyTo: Double? = nil) -> Fragment {
        // Justification widens the gaps between words until the line reaches
        // the column. Word spacing can't do it here — that operator only acts
        // on the single-byte code 32, and these runs are two-byte glyph ids —
        // so the room is added at each space as an extra pen movement.
        let spaces = run.glyphs.filter { $0.characters == [0x20] }.count
        var share = 0.0
        if let target = justifyTo, spaces > 0 {
            let extra = target - run.penAdvance
            // Only ever stretch, and never past the point of absurdity: a line
            // that would need its spaces doubled is better left short.
            if extra > 0.5 && extra / Double(spaces) < 1000 { share = extra / Double(spaces) }
        }

        var body = "["
        if abs(shift) > 1e-6 { body += Serializer.formatReal(-shift) + " " }
        // Walk the glyphs left to right, keeping a pen in 1/1000 em. The pen
        // advances by the *PDF* width — the rounded integer in the font
        // dictionary — so any difference from CoreText's own advance is taken
        // out by the next adjustment and nothing drifts along the line.
        var pen = 0.0
        var hex = ""
        var bonus = 0.0     // room added by justification so far
        for glyph in run.glyphs {
            let target = glyph.x + bonus
            let gap = target - pen
            if abs(gap) > 0.5 {
                if !hex.isEmpty { body += "<" + hex + ">"; hex = "" }
                body += Serializer.formatReal(-gap) + " "
                pen = target
            }
            hex += String(format: "%04X", glyph.glyph)
            pen += Double(run.package.widths[glyph.glyph] ?? 1000)
            if share > 0 && glyph.characters == [0x20] { bonus += share }
        }
        if !hex.isEmpty { body += "<" + hex + ">" }
        if abs(trailing) > 1e-6 { body += " " + Serializer.formatReal(-trailing) }
        body += "] TJ"

        // Character spacing and word spacing would both disturb a layout that is
        // already pinned glyph by glyph, so they are turned off for this run.
        var operators = "/\(resourceName) \(Serializer.formatReal(fontSize)) Tf 0 Tc 0 Tw " + body

        // Left-to-right scripts that reorder — the Devanagari short-i is drawn
        // before the consonant it follows — need the typed text recorded, or it
        // would copy out in the order the glyphs happen to sit. Right-to-left
        // runs don't: readers already reverse those back to logical order, and
        // a span here would be reversed a second time.
        if run.reordered && !run.rightToLeft {
            operators = "/Span <</ActualText <\(utf16BE(run.text))>>> BDC " + operators + " EMC"
        }
        return Fragment(operators: operators, advance: pen + shift + trailing)
    }

    /// A text string as UTF-16 big-endian with a byte-order mark, hex encoded —
    /// the form PDF wants for text that isn't representable in PDFDocEncoding.
    static func utf16BE(_ text: String) -> String {
        var bytes: [UInt8] = [0xFE, 0xFF]
        for unit in text.utf16 { bytes.append(UInt8(unit >> 8)); bytes.append(UInt8(unit & 0xFF)) }
        return bytes.map { String(format: "%02X", $0) }.joined()
    }
}
