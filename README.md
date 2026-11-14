# PDF Editor

A native macOS app that opens any PDF, lets you click text and edit it in place,
and writes the change back **in the document's own font**, on the same baseline,
without disturbing the surrounding content. Built on PDFium for both rendering and
geometry, with CoreText for font matching.

> Status: feature-complete against the v1 brief at the engine and app level, with
> 49 engine tests passing and zero warnings (Swift 6, strict concurrency). Remaining
> before shipping: signing and notarization, the UI-test run (needs macOS
> automation permission), and the real-world corpus QA pass. See "Status &
> limitations".

**Lossless edits (M7):** simple text edits are written as an incremental update that rewrites only the edited object's showing operator — the original file is a byte-for-byte prefix of the result. Paragraph, restyle and fallback-font edits still regenerate the page through PDFium (with the fidelity guard) until the splicer covers them.

## What you can do right now (2026-11-11)

- **Edit text in place** in the document's own font (or a matched/embedded
  subset when the font lacks a glyph), including paragraphs that re-wrap, mixed
  styles, size / colour / alignment / family changes — all written as
  incremental updates that leave every other byte of the file untouched.
- **Arrange mode (⌘⇧A):** click any image, drawing, shape or text block to
  select it; drag to move; eight handles resize (⇧ keeps the aspect ratio; text
  scales uniformly); arrow keys nudge (⇧: 10 pt); Delete removes; the floating
  panel sets a shape's fill, stroke and line width; ⌥-click selects a whole
  group (a table's rules); ⇧-click or drag a marquee to select several things
  and move or scale them together — e.g. a table with its text. Dragging snaps
  to the edges and centres of other objects and of the page, with pink guides;
  hold ⌘ to drag freely.
- **Tables:** with a table selected, hover a column or row rule and drag it —
  the rule moves and the cells beside/below it move with it. Double-click a shape
  to edit its vertices (white) and Bézier control points (orange): drag to
  move, ⌥-click an edge to add a point, select a point and press Delete.
- **Insert (toolbar “+”):** add text, a rectangle, a line or an image — click
  to place at a default size or drag to size it; the new object is selected and
  editable at once. **Replace Image…** swaps a picture while keeping its frame.
- Password-protected files get the same lossless treatment and stay protected.
- **Scripts that shape and reorder** — Arabic, Hebrew, the Indic family, Thai —
  are editable a line at a time. The line is reshaped as a whole and redrawn, so
  letters join correctly, vowel signs land where they belong and right-to-left
  text grows from its right edge. Paragraphs rewrap, with the line breaks the
  language calls for — Thai has no spaces to break at. Text the editor can't
  rewrite faithfully says so and changes nothing.
- Rotated pages: everything can be moved, resized, restyled or deleted; text on
  them is read-only for now — the app says so on hover.
- **Merge:** File › Insert Pages from PDF… copies another document's pages in,
  with their fonts and images, after the current page.
- **Pages:** the Page menu (or right-click a thumbnail) rotates (⌘[ / ⌘]), reorders
  (⌥⌘↑ / ⌥⌘↓), inserts a blank page and deletes — all as incremental updates.
- **Order:** ⇧⌘] brings the selection to the front, ⇧⌘[ sends it to the back.
- **⌘D duplicates** the selection (objects or text blocks); Help › Editing Guide lists every gesture and key.
- Every change is one undo step; saving writes the updated bytes as they are.

## Requirements

- macOS 14 Sonoma or later (universal: Apple silicon + Intel)
- Xcode 26 / Swift 6 (strict concurrency)

## Project layout

```
PDFEditor.xcodeproj         The macOS app (SwiftUI shell + AppKit canvas)
PDFEditor/                  App sources, entitlements, privacy manifest, credits
Config/Info.plist           App Info.plist (outside the synced source folder)
Packages/                   Local Swift package "PDFEditorKit" (3 library targets)
  Sources/PDFiumKit/        @PDFiumActor wrappers: open, render, extract, edit, save
  Sources/EditorCore/       Extraction → segmentation → units → edit model
  Sources/FontMatch/        Name parsing, CoreText matching, metric twins, embedding
Vendor/PDFium.xcframework   Prebuilt universal PDFium (produced by the fetch script)
PDFEditorUITests/           XCUITest: open fixture → click cell → type → Return
Scripts/                    fetch-pdfium.sh, test-packages.sh, make-sample-pdf.swift,
                            generate-appicon.swift, generate-credits.swift
```

The package folder on disk is `Packages/`; Xcode shows it by its package name
`PDFEditorKit`.

## Fetching PDFium

The PDFium binary is not committed. Build the xcframework with:

```sh
Scripts/fetch-pdfium.sh
```

This downloads a pinned PDFium release (`chromium/8138`), verifies its SHA-256,
sets the dylib install name to `@rpath`, generates a C module map, and assembles
`Vendor/PDFium.xcframework` (arm64 + x86_64). Re-run it on a fresh checkout.

## Build & run

1. Run `Scripts/fetch-pdfium.sh`.
2. Open `PDFEditor.xcodeproj` in Xcode.
3. The app target already links the local `PDFEditorKit` package (products
   `PDFiumKit`, `EditorCore`, `FontMatch`); the PDFium dylib is embedded and
   signed automatically.
4. Build & Run (⌘R). Open a PDF with **File ▸ Open**, Open With, or by dropping it
   on the window or Dock icon. For a ready-made test document:
   `swift Scripts/make-sample-pdf.swift ~/Desktop/sample.pdf`.

### Using it

- **View:** continuous scroll, thumbnails sidebar, zoom (⌘+/⌘−/⌘0, ⌘9 fit width,
  pinch, ⌘-scroll), page-number field. Password-protected files prompt for a
  password; they stay protected when saved.
- **Inspect:** View ▸ Show Detected Objects (⇧⌘I, or **I** when not editing)
  outlines paragraphs, headings, table cells, images, shapes, annotations and form
  fields. Hover any object for details (PDF font, matched font, size, colour,
  position; image pixel size).
- **Edit:** hover a text unit (accent outline; units that can't be edited say why),
  click to edit in place. Paragraphs wrap at their own width. **Return** applies a
  single line, **⇧Return** adds a line, **⌘Return** applies a paragraph, **Esc**
  cancels (also Edit ▸ Apply Edit / Cancel Edit). The floating toolbar's badge
  shows which font the edit will use and why (click for the font popover:
  choices, missing characters, Download); the family, size, colour and alignment
  controls restyle the unit. Each edit is one undo step (⌘Z / ⇧⌘Z). If a paragraph
  grows, a notice says so and offers Undo. Editing a signed PDF asks first.
- **Export:** File ▸ Export as PDF… (⇧⌘E).

## Testing

Engine/package tests use Swift Testing:

```sh
Scripts/test-packages.sh
```

(The script forces `DEVELOPER_DIR` to the full Xcode, which the Swift Testing
framework requires.) The suites cover the brief's tests 1–11, pixel diffs, edit →
undo pixel identity, encryption preservation, tiling and the undo budget.

The UI test (`PDFEditorUITests`) opens a generated fixture, clicks a table cell,
types, presses Return and checks the page. Run it with the `PDFEditorUITests`
scheme. macOS must allow UI automation for Xcode the first time (an admin prompt;
or run `sudo automationmodetool enable-automationmode-without-authentication`).

## Status & limitations

Done and verified by tests: open/password/render (tiled above 4096 px, LRU render
cache, memory-pressure purge); detection of paragraphs, headings, table cells,
images, shapes, rules, annotations; editing single units, paragraphs (reflow,
justify, growth warning) and mixed-style lines in the document's own font, with
embedded TrueType fallback chosen by the font chain; snapshot undo/redo; atomic
full-rewrite save that keeps encryption; a fidelity guard that re-checks every
untouched glyph's position and colour after regeneration.

Known limitations (v1): rotated text and text on rotated pages, invisible (OCR)
text and Type 3 fonts are shown but not editable; a restyle applies to the whole
unit (not to a selection);
untouched text that PDFium would re-encode inaccurately is re-emitted as
word-segment objects at its exact origins (renders identically; byte-level
structure of those objects changes). Details in `DECISIONS.md` and `QA.md`.

To ship: choose a signing team and notarize (Developer ID) or archive for the App
Store; run the real-world corpus pass in `QA.md`.

## Licensing

Includes PDFium under the BSD-3-Clause license; see the About window
(acknowledgements) and `Vendor/PDFIUM_LICENSE` / `Vendor/PDFIUM_THIRD_PARTY_LICENSES`.
No fonts are bundled.
