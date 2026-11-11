import AppKit

// Regenerates PDFEditor/Credits.rtf (shown in the standard About window) from the
// licences vendored by Scripts/fetch-pdfium.sh: PDFium's BSD-3-Clause licence and
// every third-party notice shipped with the pinned PDFium build.
// Usage: swift Scripts/generate-credits.swift <repo root>

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let vendor = root.appendingPathComponent("Vendor")
let licensesDir = vendor.appendingPathComponent("PDFIUM_THIRD_PARTY_LICENSES")
let output = root.appendingPathComponent("PDFEditor/Credits.rtf")

let body = NSFont.systemFont(ofSize: 11)
let heading = NSFont.boldSystemFont(ofSize: 12)
let mono = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
let text = NSMutableAttributedString()

func add(_ string: String, _ font: NSFont, _ color: NSColor = .labelColor) {
    text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
}

let version = (try? String(contentsOf: vendor.appendingPathComponent("PDFIUM_VERSION"), encoding: .utf8))?
    .split(separator: "\n").compactMap { $0.split(separator: "=").last }.joined(separator: ".") ?? ""

add("PDF Editor edits PDF text in the document’s own font.\n\n", body)
add("No fonts are bundled. Fonts you download are fetched only when you ask, from Google Fonts.\n\n", body,
    .secondaryLabelColor)
add("Acknowledgements\n\n", heading)
add("This app includes PDFium \(version) (https://pdfium.googlesource.com/pdfium), distributed under the BSD 3-Clause licence, together with the third-party components listed below.\n\n", body)

let pdfiumLicense = (try? String(contentsOf: vendor.appendingPathComponent("PDFIUM_LICENSE"), encoding: .utf8)) ?? ""
add("PDFium\n", heading)
add(pdfiumLicense.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n", mono)

let files = (try? FileManager.default.contentsOfDirectory(at: licensesDir, includingPropertiesForKeys: nil)) ?? []
for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.lastPathComponent != "pdfium.txt" {
    // Some notices (e.g. FreeType's) aren't UTF-8.
    guard let content = (try? String(contentsOf: file, encoding: .utf8))
            ?? (try? String(contentsOf: file, encoding: .isoLatin1)) else { continue }
    let name = file.deletingPathExtension().lastPathComponent
    add(name + "\n", heading)
    add(content.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n", mono)
}

let rtf = try text.data(from: NSRange(location: 0, length: text.length),
                        documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
try rtf.write(to: output)
print("wrote \(output.path) (\(files.count) third-party notices)")
