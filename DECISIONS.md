# Engineering Decisions

This records choices the prompt left open, with the reasoning, as required by the
brief.

## Platform & project shape

- **Document architecture: SwiftUI `DocumentGroup` with `ReferenceFileDocument`.**
  _Why:_ it is the conventional SwiftUI macOS document flow and inherits Autosave,
  Versions, Revert, tabs, Recent Items and the edited indicator for free, with a
  clean `@main` App integration. The engine's needs are still met: the document
  holds the PDF `Data`; snapshot undo swaps that `Data` through `UndoManager`;
  atomic full-rewrite save is provided by returning the current `Data` as the
  snapshot; a password sheet is shown by the document view when PDFium reports the
  bytes are encrypted, deferring the PDFium open until the password is supplied.
  (A reference type is required because the model is mutated in place and shared
  with the engine actor.)
- The starter template was multi-platform (iOS/macOS/visionOS). Reconfigured to a
  **macOS-only** app, deployment target **macOS 14.0**, **Swift 6 language mode**
  with strict concurrency.
- Bundle identifier placeholder `com.example.pdfeditor` (was `vamsidhar.PDFEditor`).

## PDF engine

- **PDFium** via prebuilt universal binary from `bblanchon/pdfium-binaries`,
  pinned to release **`chromium/8138`** (PDFium 159.0.8138), asset
  `pdfium-mac-univ.tgz`, SHA-256
  `bbc85a8306409267bcca6d961f0b416cde1fac2423411f5c14ab02b0b3e689fd`.
  The universal build already contains arm64 + x86_64, so no `lipo` step is needed.
- `Scripts/fetch-pdfium.sh` downloads the pinned asset, verifies the SHA-256, sets
  the dylib install name to `@rpath/libpdfium.dylib`, generates a C `module.modulemap`
  exposing module **`CPDFium`**, and packages everything into
  `Vendor/PDFium.xcframework` with `xcodebuild -create-xcframework`.
- **Threading:** every PDFium call runs on a single global actor, `@PDFiumActor`.
  Only `Sendable` value types and `CGImage`s (wrapped as `SendableImage`) cross the
  boundary. The one entry point is `PDFiumActor.run { … }`.

## Package layout

- The three logical libraries (**PDFiumKit**, **EditorCore**, **FontMatch**) are
  separate targets inside **one** local Swift package at `Packages/`.
  _Why:_ a single package keeps the binary PDFium dependency and `swift test`
  wiring simple while preserving clean target layering (EditorCore → PDFiumKit +
  FontMatch; FontMatch standalone). They can be split into separate packages later
  with no source changes.
- `CPDFium` is a `binaryTarget` pointing at `../Vendor/PDFium.xcframework`.

## Rendering

- Pages render into a PDFium `BGRA` bitmap (opaque white background), wrapped as a
  `CGImage` using `premultipliedFirst | byteOrder32Little` so the B,G,R,A byte
  order is interpreted correctly. The pixel buffer's lifetime is owned by the
  image's `CGDataProvider`, freed by a non-isolated C callback (CoreGraphics tears
  the image down on an arbitrary thread).

## Testing

- Engine/package tests use **Swift Testing**. They run from the CLI via
  `Scripts/test-packages.sh`, which forces `DEVELOPER_DIR` to the full Xcode (the
  machine's `xcode-select` points at Command Line Tools, which lacks the Testing
  framework).

## Edit engine

- **Save:** `FPDF_SaveAsCopy` with `FPDF_NO_INCREMENTAL` (full rewrite, written
  atomically by the document architecture). Without `FPDF_REMOVE_SECURITY` this
  **preserves encryption** — verified by a test that edits a password-protected
  PDF, saves, and confirms it still needs the password. So no "save unprotected?"
  prompt is needed.
- **Two edit paths, one policy.**
  - *Fast path* (`replacingTextObject`): a single-object, single-line unit.
  - *Unit planner* (`replacingUnit`): paragraphs and multi-run/multi-object lines.
    It reads the unit's glyphs from all its objects, rebuilds each line with
    per-character style (font object, size, colour, render mode, baseline offset)
    and diffs old → new at character level: the unchanged prefix/suffix keep their
    styles, and typed text inherits the style before the cursor (so the bold red
    amount stays bold red). Lines wholly in the unchanged prefix/suffix are **not
    touched**. One changed line that still fits is rewritten in place; otherwise
    the paragraph re-wraps from that line to its end (greedy, same pitch, body
    indent; justified non-last lines get the slack when it's under 30 %). The
    outcome reports the line delta for the growth notice and the written bounds
    for the overlap warning.
  - Words are written one object per (word × style) piece; **spaces are advances,
    never glyphs**, with the space width measured from the original text.
- **One font per original font:** the original `FPDF_FONT` if a round trip
  (`FPDFText_SetText` → `FPDFTextObj_GetText`) reproduces every character it must
  draw; otherwise the matched fallback for that font name, embedded once.
- **Fallback embedding:** `SfntBuilder` assembles a standalone **TrueType** `sfnt`
  from an installed face (`CTFontCopyAvailableTables` — read via
  `CFArrayGetValueAtIndex`, not an `as? [NSNumber]` cast, which crashes — and
  `CTFontCopyTable`), excluding variable and CFF fonts; PDFium loads it with
  `FPDFText_LoadFont(cid: true)`. The font comes from the matching chain (installed
  → metric twin → look-alike), respecting `fsType`.
- **What `FPDFPage_GenerateContent` drops, and how we compensate.** With no object
  changes it is faithful. After an edit it re-serializes the whole page and
  (1) drops **fill colours** of paths *and text* — filled backgrounds and coloured
  text turned black — and (2) loses per-glyph positioning of text that a producer
  wrote as one **kerned showing** split into several objects, even far from the
  edit. Compensation: re-assert every path/text colour before regenerating, then a
  **fidelity guard** saves, reloads, compares every text object's glyph origins
  *and* colours with what is in memory, and re-emits any object that drifted at its
  exact origins, then regenerates again. Untouched content therefore renders
  identically (pixel-diff tests).
- **Pinned re-emission uses word segments, not single glyphs.** One glyph per
  object is positionally exact but PDFium's text extraction then drops adjacent
  identical glyphs ("ll" → "l") and loses word spaces, breaking copy/search. Words
  are split further only where the producer kerned (where default advances
  wouldn't land the next glyph on its original origin).
- **Model word breaks:** spaces are often not glyphs (PDFium infers "generated"
  spaces; our own edits write words individually), so the model inserts a word
  break wherever two glyphs are separated by more than 0.15 × size. The engine uses
  the same rule, so model text and engine text always agree.
- **Undo:** snapshot-based — each applied edit swaps the document `Data` through
  `UndoManager` (re-registering inside the undo handler gives redo). Levels are
  capped by `UndoBudget` (50 steps or 500 MB of snapshots). A no-op edit creates no
  step and doesn't mark the document edited. Every edit runs on a fresh copy of the
  bytes, so a failed edit leaves the document untouched and no stale PDFium handles
  survive an undo.
- **Signed documents:** the first edit asks for confirmation that signatures will
  no longer verify.

## Editor UI

- **Backdrop:** while editing, the page area under the unit is shown re-rendered
  *without the unit's text objects* (`renderPageRegion(hidingObjects:)` drops them
  from a transient page load; without `GenerateContent` the document is untouched —
  verified by a test). The original text never shows double.
- **In-place text:** a TextKit 2 `NSTextView`, transparent, styled per run with the
  installed match for each PDF font at size × zoom, in the run's colour, with
  baseline offsets for superscripts. The view is positioned from TextKit 2's first
  line fragment so its baselines land exactly on the PDF's (verified visually with
  the backdrop off: no doubling). Paragraphs use the PDF's pitch as a fixed line
  height and wrap live at the paragraph width; single lines grow as you type,
  anchored left/centre/right by alignment. Plain text only: paste is converted,
  ⌘B/⌘I/⌘U and the font panel do nothing, and smart quotes, dashes, text
  replacement, spelling correction and link detection are off so typed characters
  are never altered. The caret lands where you clicked.
- **Outline:** a light accent border with a faint tint (stronger with Increase
  Contrast); no form-field bezel.
- **Toolbar (HUD):** a material card above the unit (below it near the top edge),
  never over the edited text: status badge (dot + original / installed / same
  widths / look-alike / your pick; click for the font popover), family field
  (installed families, completion), size (pt), colour, alignment, Cancel, Apply.
  Family, size, colour and alignment are real: they become engine
  `StyleOverrides` (a family pick embeds that family's face matching each run's
  weight/italic; size scales runs, pitch and word spacing; any override rewrites
  every line of the unit). Faces that can't be embedded (variable-only, CFF-only,
  `fsType`-restricted) are refused with a notice.
- **Lifecycle:** clicking elsewhere applies (moving focus into the toolbar
  doesn't); a relayout at the same zoom moves the editor with its page; a zoom
  change applies the edit; opening another document cancels it. Keys: Return
  applies a single line, ⇧Return adds a line, ⌘Return applies a paragraph, Esc
  cancels; Edit ▸ Apply Edit / Cancel Edit mirror them. **I** toggles Inspect.
- **Coverage = what the font already draws.** A subset's encoding can name
  characters it has no glyph for, so a round trip alone isn't enough (typed letters
  rendered as boxes). The original font is used only if every character is among
  those the page already draws with it *and* the round trip matches.
- Developer aid (Debug builds only): `-PDFEditorDebugEditUnit "<prefix>"` opens the
  editor on a unit; `-PDFEditorDebugType`, `-PDFEditorDebugApply`,
  `-PDFEditorDebugNoBackdrop` help check layout without UI automation.
- Accessibility: every text unit is an accessibility element (static text, role
  description, press opens the editor); not-editable units expose the reason. The
  toolbar is an accessibility toolbar with labelled controls.

## Rendering & memory

- Pages up to 4096 px render as one image; larger ones get a 2048 px backdrop plus
  1024 px tiles for the visible area only (`renderPageRegion`). Page images live
  in an LRU capped at 256 MB, evicting offscreen pages first; a memory-pressure
  source drops every offscreen image.

## Shipping

- Sandbox with only user-selected read-write and outgoing network (user-initiated
  font downloads). Hardened Runtime on. Privacy manifest: no tracking, no collected
  data, no required-reason APIs used by our code.
- About window credits (`Credits.rtf`) are generated from the vendored licences by
  `Scripts/generate-credits.swift`: PDFium's BSD-3-Clause licence plus all 18
  third-party notices. No fonts are bundled.
- App icon generated by `Scripts/generate-appicon.swift`.
- The UI test target targets the app by bundle identifier (the project tool can't
  set `TEST_TARGET_NAME`).

## Still open / to confirm with the maintainer

- **Signing team** for Developer ID notarization / App Store (local builds use
  sign-to-run-locally).
- **UI automation permission** on the build machine to run the XCUITest.

## Roadmap beyond text (added 2026-11-08)

Goal stated by the owner: edit every kind of content in place — vector shapes,
images, table geometry — with the saved file looking identical except for the
change, and never by converting to another format.

Architectural consequence: PDFium's `FPDFPage_GenerateContent` re-serializes the
whole page and is already known to drop colours and kerned positioning (see
above). For non-text content (shadings, patterns, soft masks, blend modes, form
XObjects, marked content) the losses would be worse and harder to guard. The
plan is therefore to stop regenerating pages and instead **splice the content
stream**: keep PDFium for parsing, hit-testing and rendering, but write edits
ourselves as an incremental update that replaces only the operators belonging
to the touched object(s), leaving every other byte of the page untouched.

**M7 status (2026-11-10):** the `PDFSyntax` target (lexer, object parser,
xref tables/streams, object streams, Flate/LZW/ASCII filters with predictors,
damaged-file reconstruction, incremental writer) and `TextSplice` in PDFiumKit
are in. Single-run edits (table cells, headings, numbers, one-line labels) now
go through the splicer: the content stream is tokenised, the walker reproduces
PDFium's object list and is *proved* against it (count and kind per object), the
showing operator of the edited object is rewritten as `[shift <codes> comp] TJ`
— shift for centre/right alignment, comp so a following run on the same line
keeps its start — and the result is an incremental update whose first N bytes
are the original file. Character codes are learned from the page itself
(operator bytes aligned with PDFium's per-character unicode), so the original
font is only used for glyphs it already draws. A fresh parse verifies the edited
object reads as the new text and every other glyph has the same origin; any
doubt returns nil and the regenerating engine takes over. **Slice 2 (same day):** fallback and family-pick edits are lossless too. The
splicer writes its own font objects (`PDFFontWriter`: Type0 → CIDFontType2 or
CIDFontType0 with Identity-H, FontDescriptor, FontFile2/FontFile3, ToUnicode)
and switches font for the one operator (`/PDFEdF1 size Tf [...] TJ /Orig size
Tf`). TrueType programs are subset by `TrueTypeSubsetter` (glyph ids kept, so
`/CIDToGIDMap /Identity` and the font's own metrics stay valid; composites pull
in their components; only head/hhea/hmtx/maxp/loca/glyf/cvt/fpgm/prep/post are
kept) — SF Pro dropped from 3.5 MB to ~220 KB, Helvetica subsets are ~20 KB.
CFF programs are embedded whole (CFF subsetting is a later task). CoreText
access in FontMatch is serialised behind `CoreTextLock`: concurrent glyph lookups
and table copies deadlocked in the parallel test suite. **Slice 3 (2026-11-11):** multi-object units. `UnitPlanner` is the planning
half of the old `replacingUnit` (styles → glyphs → lines → prefix/suffix diff →
word layout → placed pieces) made emitter-agnostic; `UnitSplice` emits it as
content-stream edits: each of the unit's showing operators is neutralised in
place — `[advance] TJ` keeps the text matrix advancing so any run that follows on
the same line stays put, `'`/`"` keep their `T*` — and the new text is a single
`q [CTM⁻¹ cm] BT 0 Tc 0 Tw 100 Tz … ET Q` block inserted right after the `ET`
of the text block that held the first removed object (z-order equivalent: a BT
block contains only text). Each piece re-emits the original object's colour /
colour-space / ExtGState operators verbatim, then `/Res size Tf` and
`1 0 0 1 x y Tm <codes> Tj`. Verification re-parses the file: every glyph not in
a removed object must have the identical origin, and the new glyphs, read in
line order, must spell the rewritten lines. `PDFiumDocument.lastSpliceDecline`
records why a splice was refused (logged by the session before regenerating).
**Slice 4 (same day):** restyles. Size scale, colour and alignment changes go
through the same unit splice (`sizeScale`, `color`, `rewriteAll`); a colour
override replaces the copied colour operators with `r g b rg` while keeping any
`gs`. Translucent text (alpha < 1) still regenerates — it needs an ExtGState.
Still on the old engine: encrypted files, objects only partly inside a unit,
Type3 and non-Identity CMap fonts, rotated text, clipping render modes,
translucent text.

**M8 (2026-11-11, overnight):** Arrange mode. `ObjectSplice` moves / resizes /
deletes / restyles non-text objects by wrapping their own operators in
`q M cm … Q` (M = CTM·T·CTM⁻¹ so a page-space transform T lands in the right
user space), removing them, or prefixing colour/width operators (`S`→`B` etc.
when a fill or stroke is added); text blocks move/scale through the unit splicer
(`transform:`), which re-emits every line. Paths that also set a clip are
declined (the clip would change for everything after). Verification compares
every object's PDFium bounds with the expectation. The page model now carries
object indices (images, forms, shape parts with fill/stroke/width). In the app,
Arrange (⌘⇧A) turns clicks into selection: smallest object under the pointer,
⌥-click for a whole shape group (e.g. a table's rules), drag to move, eight
handles to resize (⇧ or text: uniform), arrows nudge (⇧: 10 pt), Delete removes;
a drag shows a snapshot ghost and applies on release; the style panel edits
fill / stroke / line width. Every change is one undo step.

**M9/M10 first cut (same night):** `PathGeometry` parses a path's construction
operators (`m l c v y h re`) into grab points and writes them back; `PathSplice`
exposes the points in page space, moves any of them (a `re` whose corners stop
being a rectangle becomes `m l l l h`), and `splicingRule` moves every point on
one vertical/horizontal line — which is exactly a table's column or row
boundary. In Arrange mode a selected shape's straight rules highlight on hover
and drag with a resize cursor (column/row), and a double-click enters vertex
editing: anchors (white) and Bézier controls (orange) become draggable. Cell
text is not reflowed when a column changes width — the text block can be moved
or scaled separately; automatic cell reflow is the next table step.

**Encryption (same night):** `SecurityHandler` implements the standard
security handler — RC4 40/128 (R2–R4), AESV2 and AESV3 (R5/R6 with the hardened
hash), user or owner password, crypt filters, EncryptMetadata. `PDFFile`
decrypts strings and streams of top-level objects (objects inside object streams
are already clear; the xref stream, the /Encrypt dictionary and unencrypted
Metadata are skipped) and `IncrementalUpdate` encrypts what it writes with the
same file key, so a protected file edited losslessly stays protected with the
same passwords. The splicers take the document's open password; encrypted files
no longer fall back to the regenerating engine.

**Inserting and replacing (same night):** `ObjectInsert` appends a
self-contained `q [CTM⁻¹ cm] … Q` block to the page's last content stream for
new text (with an embedded font package), rectangles, lines and images, and
registers the fonts/XObjects it needs. Images: JPEG (RGB/Gray) passes through
as DCTDecode; everything else is decoded to 8-bit RGB + an SMask when it has
transparency (colours un-premultiplied). `splicingReplaceImage` writes a new
XObject and renames the `Do` operator, so the frame is kept exactly. In the
app: Insert › Text / Rectangle / Line / Image… arms a tool; the next click (or
drag, for a size) places it, selects it, and it's immediately editable like any
other object; the style panel offers Replace Image… for a selected image.

**Closing the gaps (2026-11-11, morning):** row rules move the cells below
them (mirror of columns); vertices can be added (⌥-click an edge, Bézier
curves split at their midpoint) and removed (pick, Delete) — `PathGeometry
.inserting/.removing`, `splicingPathEdit`; translucent colours no longer
regenerate: a `/PDFEdGS<n>` ExtGState with `ca`/`CA` carries the alpha for both
text restyles and shape restyles; non-embedded simple fonts (the standard 14)
are known to cover ASCII without having drawn it. A robustness sweep drives
every splicer over every object and unit of the fixtures and over classic,
xref-stream and PDFium-written files: each call must apply with verification or
decline cleanly, and declines are only allowed where they are by design.

**CFF subsetting and parser hardening (2026-11-11):** `CFFSubsetter` keeps
the CFF structure (charset, encoding, Private DICTs with their local Subrs,
FDArray/FDSelect for CID-keyed fonts, global subrs) and replaces unused
charstrings with a bare `endchar`; DICT offsets are re-encoded as fixed 5-byte
integers so a three-pass layout converges. SF Mono / SF Pro Text subsets drop
to under half their size with glyph ids intact, and PDFium renders them.
Parser fuzzing (truncation at many offsets, random byte flips, garbage content
streams and filter input, operator soup) runs in the suite: everything must
throw or return, never trap.

**Second fixture and clip handling (2026-11-11):** a three-page fixture with
CJK text (Type0 / Identity-H — the two-byte code path, now verified), a rotated
page, a drawn-in PDF page (form XObject), a clipped image, a dashed stroke and a
gradient. Sweeping every object on every page surfaced two rules: a shading's
visible extent is its clip, so transforming the gradient alone is declined by
design (delete works); a path that both paints and clips (`re W f`) is now
movable — it is wrapped in `q M cm … Q` and the original path is re-issued as
`… W n` afterwards, so later content stays clipped exactly as before (the
painting itself was never clipped by its own `W`, so it moves freely). Rotated
pages stay read-only in both editors.

**Font reuse (2026-11-11):** every embedding edit used to add another subset
font to the page, so twenty edits in Helvetica cost twenty copies. The splicers
now return `EmbeddedFontRecord`s (PostScript name, resource name, glyph set);
the session keeps them per page and passes them back as `existingFonts`, and a
later edit whose glyphs are a subset reuses the resource name without writing
a font. A new glyph set still gets a fresh (sparse) subset. The registry is per
document: reopening a different file clears it.

**Rotated pages (2026-11-11):** PDFium reports glyph and object geometry in
the page's unrotated user space but renders /Rotate; the two never lined up, so
rotated pages were read-only. `PageSpace` maps between the two (points, boxes,
affine transforms, with user size derived from the displayed size and the
rotation). Extraction stays in user space; `PageModelBuilder` presents every box
in displayed space when the page is rotated, and the session maps Arrange and
Insert requests back to user space before the splicers see them (rules swap
orientation; path points come back mapped). Result: everything on a rotated
page can be moved, resized, restyled or deleted; in-place text editing stays
off there (the baselines run across the screen) and text insertion too.
Also: TrueType subsets drop the hinting programs (cvt/fpgm/prep — most of a
subset's bytes; PDF rasterisers don't use them), and inserted text reuses
already-embedded fonts like edits do.

**Groups (2026-11-11, afternoon):** ⇧-click toggles items in and out of the
selection and a drag on empty space rubber-bands everything fully inside;
handles sit on the union. A group change is one `ArrangeRequest.Target.group`:
the session applies one object splice for all path/image/form members, then
one unit splice per text block, chained, and the document swaps the final bytes
once (one undo step). Any text in the selection forces uniform scaling. This is
how a whole table — rules and cells — moves or scales together.

**Duplicate and selection persistence (2026-11-11):** ⌘D / Edit › Duplicate
copies objects by running their own operators again under a shifted CTM at the
end of the stream (`splicingDuplicate`), and text blocks through the unit
splicer with `duplicate: true` (the originals are not neutralised). Copies are
offset 20 pt so a copied line isn't read as a second line of the original, and
become the selection. Selections now survive their own edits reliably: the
"find the object again" step waits for the revision the request was made
against to change (a model refresh already in flight used to consume it early),
and a revision change with nothing pending (undo, revert) clears a stale
selection. ⌘D is handled in the canvas's `performKeyEquivalent`: menu items
driven by SwiftUI focused values are disabled while AppKit views hold focus.

**M11 page operations (2026-11-11):** `PageTreeEditor` deletes, reorders,
rotates and inserts pages as incremental updates. The tree is rewritten as one
flat `/Pages` node; every attribute a page used to inherit from an intermediate
node (`/Resources`, `/MediaBox`, `/CropBox`, `/Rotate`) is written onto the page
first, so flattening cannot change how a page draws. Rotation accumulates in
quarter turns and normalises; deleting the last page is refused; `/PageLabels`
is dropped when the count changes rather than left renumbering wrongly. Page
content objects are never touched. In the app: a Page menu (⌘[ / ⌘] rotate,
⌥⌘↑ / ⌥⌘↓ reorder, insert, delete) and the same actions in the thumbnail
sidebar's context menu. Verified on the 51 multi-page files of the corpus with
both PDFium and Quartz.

**Endurance and file growth (2026-11-11):** fifty mixed operations chained onto
one document — cell edits, object moves, shape restyles, paragraph reflows and
page insert/delete — each one verified, the file valid throughout and the
original bytes never rewritten. The run showed subsets proliferating: every
paragraph edit that needed one more character embedded another font. Subsets
now carry printable ASCII as well as the text, so the registry reuses them; the
same fifty operations went from 284 KB with eight fonts to 157 KB with two
(4.8× growth on a 32 KB file, asserted). A padded Helvetica subset is ~64 KB
against 421 KB for the whole face, so one edit costs a little more and every
edit after it costs nothing.

**App-level smoke on real documents (2026-11-11):** `Scripts/app-smoke.sh`
drives the built app over a directory of PDFs with one script that works on any
document (`#text` and `#object` targets pick whatever the page has). Ten of the
largest corpus files ran a full session — edit, arrange, Tab, duplicate,
delete, undo, rotate, undo — with no crashes. It found two real things. Page
rotation was rewriting every page dictionary (+56 KB on a 20-page file) because
the tree was always flattened; flattening now happens only when the page list
actually changes and the tree is nested, so a rotation touches one object.
And the first text unit of one licence PDF is Arabic: the editor let the user
type into it and the engine then refused the result. Units whose text is in a
script that needs shaping or reordering — Arabic, Hebrew, Syriac, Thaana, NKo
and the Indic scripts — are now marked not editable with the script named, the
same way rotated text is. They can still be moved, scaled and deleted.

**M12 page import (2026-11-11):** `PageImporter` copies pages from one document
into another. Every object a page reaches — content streams, fonts, images,
colour spaces, form XObjects — is copied with a fresh number and its references
rewritten; a map from source object number to new reference means an object two
pages share is copied once, and a reserved placeholder breaks reference cycles.
Attributes the page inherited in its old tree are written onto it, and the
destination's own objects are never touched, so its pages keep their bytes.
Verified by importing page 1 of each of 120 real PDFs into a three-page target:
120/120 merged, all readable by Quartz, imported text intact. In the app:
File › Insert Pages from PDF… inserts the chosen document's pages after the
current one as one undoable step.

## Editing text in scripts that shape and reorder

Arabic, Hebrew, Devanagari, Thai and their neighbours don't draw one glyph per
character. Letters join and change form by context, vowel signs move across the
consonant they follow, pairs collapse into ligatures, and whole runs read right
to left. The character-by-character path every Latin edit takes cannot write
these scripts at all, so until now the editor marked such lines not editable.

They are now edited through a shaper. CoreText lays the typed text out with the
face that will be embedded and reports the glyphs it chose, in the order and at
the offsets they belong on the page. Those glyphs are written as Identity-H
codes with explicit positioning, which reproduces that layout exactly, and the
subset embedded alongside carries the glyphs the shaping produced rather than
the ones the characters map to. A ToUnicode map runs the other way so the text
still extracts, copies and reads aloud as it was typed.

Four decisions worth recording:

- **The whole line is replaced, never patched.** Changing one word changes the
  joining of its neighbours, so there is no such thing as editing part of a
  shaped run. The unit's showing operators are neutralised and one new text
  block is drawn from the unit's own bounds, which also means nothing depends
  on where the old pen ended up. Right-to-left runs anchor to the right edge.
  Paragraphs are still refused: wrapping shaped text across lines is not
  modelled, and a wrong line break would be worse than no edit.

- **`/ActualText` for left-to-right scripts only.** The Devanagari short-i is
  drawn before the consonant it follows, so without help the text copies out in
  the order the glyphs sit. A marked-content span carrying the typed text fixes
  that. Right-to-left runs must not have one: readers already reorder those
  back to logical order, and a span would be reversed a second time. Measured
  both ways — with the span, Arabic came back as `ابحرم ملاعلاب`.

- **The model now reads right-to-left lines in reading order.** Glyphs sit on
  the page left to right whatever the script, so sorting them by position gave
  a reversed string — what the editor showed, and what any edit would reshape.
  Directional runs are found in the visual sequence and the sequence reversed,
  so an Arabic line quoting a product name in Latin keeps that name readable.

- **Advances come from the font dictionary, not the engine.** A run the engine
  reports no characters for — a space in a font without `/ToUnicode` — can't be
  measured from the page, and a neighbouring line would shift. The widths are
  in the file either way. Reading them there took Devanagari from 5 lines in 30
  to 30 in 30.

Paragraphs are rebroken by CoreText's typesetter rather than by us, because
where a line may break is a property of the language: Thai and Khmer are
written without spaces and need a dictionary to break at all. The rewritten
paragraph keeps the baseline and spacing the old one had, so it sits where it
sat; the app warns when the line count changes or the text outgrows its column.

Mixed-direction lines are verified by character content rather than exact
order: a sentence that quotes a Latin name has no single order a writer and a
reader agree on, but nothing may be lost, gained or swapped. Single-direction
lines keep the strict check.

Justification is kept. Every line of a justified paragraph but the last is
stretched back out to its column, and the room goes into the spaces. Word
spacing can't do it: that operator acts only on the single-byte code 32, and
these runs are two-byte glyph ids, so the space is added as an extra pen
movement at each gap. A line that would need its spaces doubled is left short
instead — better a short line than a line with holes in it.

A shaped run can now be set in several faces at once. Every character of the
new text is given a style by the same rule the Latin planner uses — characters
the edit kept take the style they had, typed characters take the style of the
character before the change — and CoreText lays the mixed run out as one line,
so a face change inside a word still joins correctly. Each face becomes its own
subset font, and the operator stream switches `Tf` where the face changes with
the pen carried across. A paragraph that opens with a bold heading now comes
back with the heading bold, verified on Apple's licence in all four scripts.

One lesson from the first attempt: producers often draw spaces with a different
font at a nominal size — a 1pt Helvetica between 9pt Arabic words — and taking
that as a style of its own shaped every space at a ninth of its size and ran the
words together. A whitespace-only run defines no style; its spaces take the
style beside them.

Three things a reader and a writer can legitimately disagree about, which
verification therefore tolerates: where the spaces fall, since a PDF stores
gaps between glyphs and not spaces; which way a bracket faces, since right-to-
left text mirrors them; and where neutral characters sit, since `1.` in an
Arabic sentence is read back as `.1`. None of these change what is drawn.

Measured on Apple's own macOS licence in four scripts, rewriting every shaped
paragraph on page 1: Arabic 12/17, Hebrew 13/15, Devanagari 9/10, Thai 10/10.
The rest are refused with the document untouched and a reason given. Rewriting
a paragraph with the text it already holds — where nothing should move —
works in all four. Rendering was inspected, not just extraction: joined forms,
conjuncts and the reordered short-i all draw correctly.

## Measuring an advance

Two things the splicer measures through a scratch PDFium text object turned out
to fail for whole families of files, and both are now written down.

The scratch object was created at the font's own `Tf` size. A great many
producers — CoreGraphics among them — set the font at 1pt and carry the real
size in the text matrix, and at 1pt the text page cannot tell two glyphs
apart, so the character count the measurement relies on came back wrong. It is
now measured at 100pt and scaled back; advances are linear in size, so this is
exact.

The last glyph of a line is often a space, and the text page drops a
whitespace-only scratch run altogether. For that case the advance comes from
the text page's *loose* character box — origin to next origin — which is
defined for a space as much as for a letter. Together these took the lossless
text edit rate across 1,940 real PDFs from 321/380 to 362/380; the remaining
18 are fonts whose mapping can't be learned or whose encoding can't be written.

## Learning a font's encoding past its ligatures

The splicer learns how to write with a page's own font by lining each
showing's codes up with the characters PDFium reads back for it. When the
counts differed the showing was skipped, since a dropped glyph would teach the
wrong code. Subset fonts from a typesetter broke this completely: every showing
on a title page contained "fi" or "fl" drawn by one code, PDFium reads those
back as two characters, nothing was ever learned, and the edit was refused.

Now a surplus of characters over codes is allowed only where a known ligature
sits at exactly that spot, consuming exactly the surplus; anything else still
skips the showing. A ligature learned that way is written back as its one code
when the new text contains the same letters — necessary, because such a font
often has an "fi" glyph and no "f" of its own. Fourteen files became editable.

## Mixed-width CMaps are left to the regenerating engine

The splicer splits a showing's string into codes by a single width: one byte
for simple fonts, two for Identity-H. The remaining refusals in the corpus are
Japanese documents whose fonts use the predefined Shift-JIS CMap
`90msp-RKSJ-H`, where a code is one byte or two depending on its lead byte.
Supporting that means a code splitter in place of a width at every site that
reads codes, and the payoff is small: a Japanese edit would rarely find its
characters already drawn on the page, so most such edits would fall back to
an embedded font anyway. Left as a known limit, with the reason recorded.

## Why text on a rotated page is still read-only

Worth writing down, because the obvious relaxation looks right and isn't.

A page can carry a `/Rotate`, and the two cases that produces are opposites.
A sheet scanned sideways has its glyphs drawn at an angle in page space and a
`/Rotate` that sets them upright, so the text reads normally on screen. A page
the reader has turned — with this app's own Page menu, say — has upright
glyphs and a rotation that makes them read sideways on screen.

So "text is upright on screen" and "text the splicer can write" are opposite
sets, which was measured both ways:

- Upright glyphs on a turned page: every splicer rewrites them correctly and
  verifies, at 90°, 180° and 270°. The text just shows up sideways to read.
- Glyphs drawn at an angle, set upright by the rotation: reads normally, and
  every splicer refuses, because they lay a line out along the page's x axis
  and cannot write one that runs at an angle to it.

Offering the second case because it looks editable only moves the refusal to
after the reader has typed. Both stay read-only until a splicer can write a
line at an angle, which means a rotated text matrix and a layout that advances
along it. The reason shown now says what can still be done — moved, restyled,
deleted — rather than only what can't.

While measuring this, the unit splicer turned out to guard the CTM for
rotation but not the text matrix, so a run turned by its own `Tm` would have
been rewritten flat along the page. That guard is now on both.

## A clipping path is not a line on the page

Whether a path is painted is decided by the operator it was drawn with, not by
the colours in force at the time. Asking only about the colour — which is what
the extractor did — made every clipping rectangle look like a stroked shape.
Converters emit one such rectangle per line of text, and their horizontal edges
were being read as rules between paragraphs, so three of the four licence
documents came out as fifty-odd loose lines with no paragraph anywhere. Reading
the painting operator instead takes Arabic from 53 units and no paragraphs to
17 units and 13 paragraphs, and stops clip rectangles appearing as selectable
shapes in Arrange mode.

Milestones: M7 content-stream splicer (text first, drop FidelityGuard
re-pinning); M8 object selection, move and resize for images and vector paths
(matrix edits), with handles; M9 path editing (segments/points, stroke/fill);
M10 table geometry (rule paths + cell text move together, column/row resize);
M11 page-level ops (insert/delete/reorder/rotate pages, images in/out).
