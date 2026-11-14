# PDF Editor

**Edit a PDF in place, and keep every other byte.** A native macOS app that opens
any PDF, lets you click text, tables, images and drawings and change them, and
writes the change back as an incremental update — the original file is always a
byte-for-byte prefix of the result. Nothing is converted to another format, and
the page keeps its own fonts, geometry and colour.

![In-place editing of an Arabic heading, with the font HUD showing the original font, size, colour and alignment](docs/screenshots/arabic.jpg)

| | |
|---|---|
| ![Detected objects outlined: heading, lines, paragraph, table cells, shapes and an image](docs/screenshots/detect.jpg) | ![Arrange mode with an image selected, its handles, and the floating panel](docs/screenshots/arrange.jpg) |
| **Show Detected Objects** (⇧⌘I): what the app sees — paragraphs, headings, table cells, rules, shapes, images | **Arrange mode** (⇧⌘A): select, drag, resize; the panel restyles shapes and swaps images |

## What it does

- **Edits text in the document's own font.** Click a line or paragraph, type,
  press Return. Paragraphs rewrap at their own width and keep their justification.
  When the font in the file lacks a character, a matching installed face is
  embedded as a subset; the badge in the toolbar says which font will be used and why.
- **Edits scripts that shape and reorder.** Arabic, Hebrew, the Indic family and
  Thai are edited through a shaper, a line or a paragraph at a time, so letters
  join correctly, vowel signs land where they belong and right-to-left text grows
  from its right edge. Thai paragraphs rebreak without spaces to break at.
- **Moves and resizes anything.** Images, drawings, shapes and whole text blocks;
  eight handles, arrow-key nudges, snapping guides, marquee and ⇧-click
  multi-select, ⌥-click to grab a whole group such as a table.
- **Edits tables and paths.** Drag a column or row rule and the cells move with
  it. Double-click a shape to drag its vertices and Bézier handles, add a point
  with ⌥-click, delete one with Delete.
- **Inserts and reorders.** Text, rectangles, lines and images from the **+**
  menu; bring to front / send to back; ⌘D duplicates.
- **Page operations.** Rotate, reorder, insert a blank page, delete, and
  **File ▸ Insert Pages from PDF…** to merge another document in with its fonts
  and images.
- **Respects the file.** Password-protected files stay protected. Signed files
  warn before the first edit. Every edit is one undo step. Export writes a
  normal PDF that Preview, Acrobat and Quartz all open.

Every change is verified before it is accepted: the result is re-parsed, the new
text is read back, and every untouched glyph on the page is checked to be
exactly where it was. If that check fails, the file is not changed and the app
says why.

## Try it

**Requirements:** a Mac on macOS 14 or later (Apple silicon or Intel; the Intel
build has been run under Rosetta), and Xcode 26 or later to build. The PDFium
library is included in the repository, so a clone builds without any download
step. Xcode is a large download from the Mac App Store; if you don't have it
and don't want it, ask for a build instead — a signed, downloadable app is on
the list and needs a Developer ID, not a code change.

```sh
git clone https://github.com/VamsidharKolukuluri/PDFEditor.git
cd PDFEditor
open PDFEditor.xcodeproj
```

In Xcode, choose the **PDFEditor** scheme and **My Mac**, then press **⌘R**.
The first build takes a couple of minutes. Because the app is built and signed
locally by your own Xcode, Gatekeeper does not get in the way.

For a document with a bit of everything to try on:

```sh
swift Scripts/make-sample-pdf.swift ~/Desktop/sample.pdf
```

Or open any PDF you have: **File ▸ Open**, drag it onto the window, or drop it
on the Dock icon. Keep a copy of anything you care about — this is a beta — though
the app never touches the original until you save, and even then the original
bytes are preserved inside the saved file.

## Your first ten minutes

1. **Open a PDF and look around.** Scroll, pinch to zoom, ⌘9 fits the width. The
   sidebar lists pages; right-click a thumbnail for rotate, move, insert and delete.
2. **Press ⇧⌘I** (or **I**) to see what the app detected. Hover anything for
   details: the PDF font, the font the edit would use, size, colour, position.
   Press it again to hide the outlines.
3. **Click a line of text** and change a word. The floating toolbar shows the
   font badge, size, colour and alignment. **Return** applies; **Esc** cancels.
   Watch that the surrounding text does not move.
4. **Click a paragraph** and add a sentence. It rewraps. **⌘Return** applies a
   paragraph (⇧Return adds a line). If it grew into what follows, a notice says so
   and offers Undo.
5. **Click the font badge** and pick another family. Fonts that cannot be
   embedded say why; the rest are subset into the file.
6. **Press ⇧⌘A** for Arrange mode. Click the image, drag it, resize it with a
   corner handle (hold ⇧ for aspect ratio). Click a table rule and drag it.
   Select a shape and change its fill in the panel. **⌘Z** undoes each step.
7. **Save** (⌘S) and open the result in Preview. It should look the same except
   for your changes. Open the original and the saved file in a hex viewer if you
   are curious: the saved file begins with the original, byte for byte.
8. **Try something hard.** A scanned PDF, a form, a document in Arabic or Hindi,
   a dense table, a 300-page report. When the app will not edit something it says
   what and why; that message is useful feedback.

## What to tell me

The most useful reports are:

- A PDF where an edit changed something you did not touch, or moved text.
- A PDF where the app refuses to edit text you expected it to edit, and the
  reason it gives.
- Anything that felt slow, flickered, or needed a second try.
- A saved file that another app opens differently from the original.

Attach the PDF if you can share it, or describe where it came from (which app
produced it). The app writes a short log under the `com.example.pdfeditor`
subsystem; `log show --predicate 'subsystem == "com.example.pdfeditor"' --last 10m`
captures it, with no document content in it.

## Known limitations

- Text on a rotated page is read-only (it can be moved, restyled and deleted).
  Why is written up in [DECISIONS.md](DECISIONS.md): the two cases a rotation
  produces are opposites, and the one that reads normally is the one the
  splicer cannot yet write.
- A paragraph in a shaped script that mixes fonts (a bold lead-in, say) comes
  back in one font, with a notice.
- Rotated text, invisible OCR text and Type 3 fonts are shown but not editable.
- A restyle applies to a whole text block, not to a selection within it.
- Reflowed paragraphs reproduce the original's line breaks closely, not always
  identically.
- Not yet signed with a Developer ID or notarized, so there is no downloadable
  build; build it with Xcode as above.

## Project layout

```
PDFEditor.xcodeproj         The macOS app (SwiftUI shell, AppKit canvas)
PDFEditor/                  App sources, entitlements, privacy manifest, credits
Packages/                   Local Swift package "PDFEditorKit"
  Sources/PDFSyntax/        Pure-Swift PDF parsing and writing: objects, xref,
                            filters, encryption, content streams, incremental updates,
                            page tree, page import, embedded fonts
  Sources/PDFiumKit/        PDFium behind a global actor: render, extract, verify,
                            and the splicers that write each kind of edit
  Sources/EditorCore/       Page model: lines, paragraphs, tables, shapes, images
  Sources/FontMatch/        Font matching, CoreText shaping, TrueType/CFF subsetting
  Tests/                    99 tests across the four targets
Vendor/PDFium.xcframework   Prebuilt universal PDFium (BSD-3-Clause), committed
Scripts/                    fetch-pdfium.sh, test-packages.sh, app-smoke.sh,
                            verify-release.sh, make-sample-pdf.swift
docs/screenshots/           The images above
```

Design decisions and the reasons behind them are in [DECISIONS.md](DECISIONS.md);
what has been tested and how is in [QA.md](QA.md); App Store readiness is in
[APP_STORE.md](APP_STORE.md).

## Testing

```sh
Scripts/test-packages.sh          # the 99 package tests (Swift Testing)
Scripts/app-smoke.sh ~/pdfs 20    # drive the built app over real PDFs
PDFEDITOR_CORPUS=~/pdfs Scripts/test-packages.sh   # parse and edit every PDF in a folder
```

The suites cover lossless splicing of every edit kind, Quartz cross-checks,
fuzzed and malformed files, 50-edit endurance runs, a 300-page performance
budget, edits applied while pages render, shaped-script editing against Apple's
own licence documents in four scripts, and a 220-document real-world corpus.
The UI test target needs macOS automation permission for Xcode the first time.

## Licensing

Apache License 2.0; see [LICENSE](LICENSE) and [NOTICE](NOTICE). Includes PDFium
under the BSD-3-Clause license; see the About window and
`Vendor/PDFIUM_LICENSE` / `Vendor/PDFIUM_THIRD_PARTY_LICENSES`.
