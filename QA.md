# QA Notes

## Automated tests

### Engine (`Scripts/test-packages.sh`)

138 tests (several parameterized) passing, zero warnings, Swift 6 strict
concurrency. Repeated full runs are stable.

| Brief test | What is checked | Status |
|---|---|---|
| 1 Units follow the document | Heading, 3-line paragraph, 2-run total line, 9 separate table cells, 1 image, 2 shapes (band + whole table) | ✅ |
| 2 Original font reused | Digit edit draws with the original font object; page renders identically outside the edited cell (pixel diff < 0.05 %) | ✅ |
| 3 Missing characters fall back | "Zonal Report 2026" embeds an installed serif and stays centred within 1.5 pt | ✅ |
| 4 Mixed styles survive | Bold red amount stays bold and red; label stays regular black | ✅ |
| 5 Growing paragraph reflows | Re-wraps inside the right edge at the same pitch, gains one line, reports `lineDelta = 1` | ✅ |
| 6 Unchanged lines untouched | Every glyph not on the edited line keeps its origin (≤ 0.06 pt), page-wide | ✅ |
| 7 Undo, redo, save, reopen | Snapshot restore + full-rewrite save + reopen read correctly | ✅ |
| 8 Edit → undo → edit again | Correct glyphs; every character's font resolves | ✅ |
| 9 No-op edit | Engine returns no data; UI creates no undo step | ✅ |
| 10 Font matching | Name-parsing table (12), metric twins (11); fsType least-restrictive rule (Futura 0x0006 embeds, restricted-only and bitmap-only refused); CFF fonts (SF Mono, SF Pro Text) embed as bare CFF and render; variable fonts embed their default instance, other weights use static siblings | ✅ |
| 11 Shared text objects | Editing one run of a shared kerned showing leaves the neighbour in place | ✅ |
| Render comparison | Edit then undo reproduces the original pixels exactly | ✅ |
| §3.6 protection | Edited + saved password-protected PDF still requires the password | ✅ |
| Tiling | A rendered tile equals the same region of a full render | ✅ |
| Splice (M7) | Single-run edits are incremental updates: original bytes are a prefix, +<2 KB, every other glyph origin identical, pixel-identical outside the cell, centring kept, sibling run on the same line stays put, chains onto PDFium-written files, unsupported characters refused without changing the file | ✅ |
| Splice + embedding | Missing glyphs (“Zürich 2026”) use an embedded Helvetica subset (<80 KB update, real ink, neighbours untouched); a family pick (Georgia) embeds that family as a subset (<60 KB) and the following operators keep their own font; a CFF pick (SF Mono) embeds and renders; subset keeps glyph count, drops cmap/variation tables, widths match CoreText | ✅ |
| Splice + units | Paragraph grows and re-wraps inside its right edge at the same pitch (+1 line), nothing outside moves (page-wide, exact); mixed line keeps the bold red amount's font and colour; no-op reports no change; uncovered characters refused; new characters via an embedded subset; ligatures the package lacks are written as component letters | ✅ |
| Splice + restyle | Colour override recolours a mixed line (bold amount stays bold); 1.5× size scales a cell to 16.5 pt with neighbours untouched; centre alignment moves every paragraph line to the unit's centre | ✅ |
| Arrange (M8) | Image moves/resizes about an anchor with zero pixel change elsewhere; the table's rules move together while every glyph stays; delete removes only the object; stroke colour + 2 pt width restyle; a paragraph moves and scales 1.2× as a whole | ✅ |
| Paths (M9/M10) | Path points come back in page space; moving an interior column rule by 25 pt moves only that rule's points, other rules and all text exact; a rectangle corner edit becomes a polygon while a consistent edge move stays `re` | ✅ |
| Encryption | A password-protected file (as CoreGraphics writes it) parses with the password, refuses a wrong one, splices a text edit, and the result still needs the password and shows the new text | ✅ |
| Insert / replace | New rectangle + line land on top with the right style; inserted text uses an embedded Georgia subset and is editable losslessly afterwards; JPEG passes through, PNG becomes Flate RGB + SMask; replacing an image keeps its frame and pixel size changes | ✅ |
| Robustness sweep | Every object × {move, delete, restyle} and every unit edit across the fixture; declines only for text objects (object splicer) and image restyles; classic xref, xref-stream and standard-14 font files splice | ✅ |
| Vertices | Add after an anchor / split a curve / grow a rectangle into a polygon; remove including the start point; a table gains and loses a vertex with all text exact | ✅ |
| Fuzz | Truncated/corrupted files, garbage content and filter input, CFF garbage: no crash; an update on a reconstructed file re-reads | ✅ |
| CFF subset | SF Mono / SF Pro Text programs shrink below half, header intact, re-subsetting is a fixed point; rendered by PDFium in the embedding tests | ✅ |
| Diverse fixture | 3 pages: CJK Identity-H text splices; every non-text object on every page moves/deletes or declines only for a modelled reason; rotated page read-only; clipping path moves while later content stays clipped (render-sampled) | ✅ |
| Font reuse | A second edit needing a subset of the first edit's glyphs reuses its font resource; the update stays under 1.5 KB | ✅ |
| Rotated pages | PageSpace round-trips all four rotations; the rotated page's text block sits inside the displayed page and moves 30/−10 pt on screen through the mapped transform | ✅ |
| Performance | 300-page file: parse < 0.5 s, page model < 0.5 s, splice on page 151 < 0.8 s | ✅ |
| Operators | Kerned TJ arrays, `'` and `"` operators, Tz 80 + Tc + Tw with a continuation run: the edit reads back and the following run does not move | ✅ |
| Duplicate | Image + table copies land offset with originals untouched; a text block copies through the unit splicer | ✅ |
| Page operations | Delete, reorder, rotate and insert on a nested tree with inherited MediaBox/Rotate/Resources: content follows its page, inherited attributes survive flattening, rotation normalises, removing every page is refused | ✅ |
| Endurance | 50 mixed operations on one document: all apply, the file stays valid, the original bytes are never rewritten, growth under 6× with ≤3 embedded fonts; 50 edits from the same source never mutate it | ✅ |
| Complex scripts | Arabic, Hebrew, Devanagari and Tamil are named and not offered for editing; Latin, Greek, Cyrillic, CJK and Thai stay editable | ✅ |
| Page updates stay small | A no-op reorder adds < 400 bytes; rotating one page touches that page, not every page | ✅ |
| Z-order | An image moves to the last object and back to the first, keeping its position, with the text untouched | ✅ |
| Page import | A page carries its fonts, content and inherited size into another document; objects shared by two imported pages are copied once; a missing page index is refused | ✅ |
| PDFSyntax | Lexer/parser, Flate round trip, PNG predictor, ASCII filters, pages + content via xref table and xref stream (object streams), broken-xref reconstruction, incremental update on both xref styles | ✅ |
| Consecutive cells | Editing R3C1, R3C2, R3C3 one after another all apply (PDFium's generated trailing space is not a coverage failure) | ✅ |
| Fidelity | Header band colour and coloured text survive an edit | ✅ |

### UI test (`PDFEditorUITests`)

`testEditTableCellInPlace` opens a generated fixture through Launch Services,
clicks table cell R2C2 (exposed as an accessibility element), types "C2R2",
presses Return, and checks the page reads C2R2 while neighbours are unchanged.
It compiles and the runner starts, but **has not run yet**: macOS refused to
enter UI-automation mode on this machine ("Timed out while enabling automation
mode"). Allow automation once (admin prompt on first run from Xcode, or
`sudo automationmodetool enable-automationmode-without-authentication`), then run
the `PDFEditorUITests` scheme.

### Test-suite note: fixtures are generated under a lock

CoreGraphics' PDF font subsetting is process-global. With suites running in
parallel, two `CGPDFContext`s open at once leaked one document's Helvetica
subset into the other (the invoice fixture gained a second `+Helvetica` with
LastChar 116 — the glyphs of "Secret 1234"). The engine then regenerated the
page against the wrong font and glyph widths collapsed, which showed up as a
1-in-4 intermittent failure. All fixture generators now take a process-wide
file lock (`withSerializedPDFContext`). The app never writes two PDF contexts
concurrently, so this does not affect it — but a real-world PDF containing two
fonts with the same BaseFont is worth a corpus check (see table below).

## What PDFium's `FPDFPage_GenerateContent` drops

Characterized by tests; compensation in DECISIONS.md.

- With **no** object changes it is faithful.
- After an edit it re-serializes the page and **drops fill colours** of paths and
  text (backgrounds and coloured text turned black). Fixed by re-asserting colours
  before regenerating.
- It loses per-glyph positioning of text a producer wrote as **one kerned showing
  split into several objects**, anywhere on the page. Fixed by the fidelity guard:
  reload, compare every glyph's origin and colour, re-emit drifted objects as word
  segments pinned to their exact origins.
- Pinning one glyph per object made PDFium's extractor drop adjacent identical
  glyphs ("All" → "Al") and lose word spaces — so pins are word segments, split
  only at kerned pairs. Copy/search stay correct.
- Marked-content (tagged PDF) preservation has **not** been verified on a tagged
  document yet — check in the corpus pass below.

## Performance and memory (by design; measure in the corpus pass)

- Opening reads page sizes only (no page loads); the first page renders on its own.
- Rendering is off the main thread on the PDFium actor; pages over 4096 px are
  tiled (1024 px tiles, visible area only); page images sit in a 256 MB LRU and
  are purged under memory pressure.
- Edits run on a fresh copy of the document; typical-page edits in the test suite
  complete well under 100 ms on Apple silicon.

Budgets to confirm on real hardware: first page < 500 ms on a 300-page file;
60 fps scroll on a 2020 MacBook Air; editor opens < 150 ms; apply < 200 ms;
< 500 MB while scrolling 300 pages.

## Real-world corpus — automated

`CorpusTests` runs the whole stack over a directory of real PDFs. It is opt-in
so it never depends on one machine:

```sh
PDFEDITOR_CORPUS=/path/to/pdfs swift test --filter CorpusTests
```

For every file it checks that our own parser agrees with PDFium on the page
count, that a text edit and an object move either apply **with** their internal
verification or decline cleanly, that a declined splice returns the file
unchanged, that an applied splice keeps the original bytes as a prefix and
re-opens, and that **Quartz** (an engine unrelated to PDFium and to our writer)
still reads and renders the result.

Run of 2026-11-11 over 260 PDFs shipped with macOS and installed apps
(manuals, licences, acknowledgements, regulatory notices, UI assets — Word,
InDesign, Quartz, LaTeX and Distiller producers):

| Measure | Result |
|---|---|
| Parsed by our own syntax layer, page count equal to PDFium's | 260 / 260 |
| Needed xref reconstruction | 0 |
| Text edits applied with verification | 112 / 114 (the two refusals: no available font could draw the new characters) |
| Object moves applied with verification | 234 / 234 |
| Page rotate + delete applied (multi-page files) | 98 / 98, MediaBox preserved |
| Page 1 imported into another document | 120 / 120 (first 120 files), Quartz-verified, text intact |
| Edited files re-read and rendered by Quartz | all (112 cross-checked) |
| Crashes, hangs, unverified writes | 0 |

`Scripts/app-smoke.sh DIR [count]` drives the built app over the same files with
one scripted session (edit, arrange, Tab, duplicate, delete, undo, rotate,
undo). Runs of 2026-11-11: 10 + 14 of the largest files, 24 ran to completion,
0 crashed. Documents that do fewer operations are doing the right thing — the
Arabic macOS licence, for instance, offers no text editing (all 53 units are
marked "Arabic text can't be edited yet") but still duplicates its artwork.

### Release bundle check (2026-11-11)

Built Release bundle contains the icon, `PrivacyInfo.xcprivacy`, Credits, and a
signature carrying the sandbox, user-selected-files and network-client
entitlements; Info.plist has the identifier, version, category, minimum system
version and the PDFium acknowledgement. Universal (`x86_64 arm64`) when built
for a generic macOS destination.

Still to do by hand: open a few edited files in Preview and Acrobat and compare
them against the originals by eye.

| Source (hand check) | Result |
|---|---|
| Word export (Calibri, Cambria) | — |
| Google Docs export | — |
| Pages export | — |
| Chrome "Save as PDF" | — |
| LaTeX (Type 1 fonts) | — |
| Scanned PDF with OCR layer (OCR text must not be editable) | — |
| Rotated page (objects arrangeable, text read-only with reason) | — |
| Password-protected file | — |
| Digitally signed file (warning before first edit) | — |
| 300-page file (performance budgets) | — |
| Tagged PDF (marked content survives an edit) | — |
| Two fonts sharing one BaseFont name (PDFium regenerates against the right one) | — |

## Real-world sweep, 2026-11-15

| Check | Result |
| --- | --- |
| Every PDF on this Mac (1,940 files, 184 MB) parsed by the pure-Swift layer | 1,940 / 1,940 |
| Page imported into a three-page target | 1,940 / 1,940 |
| Page rotate and delete | 354 / 354 |
| Object moves | 1,817 / 1,819 (2 refused: operator straddles two content streams) |
| Lossless text edit of the first editable unit, Quartz-verified | 372 / 380 (7 Japanese fonts using the mixed-width Shift-JIS CMap `90msp-RKSJ-H`, 1 unmeasurable advance) |
| Built app driven through a full scripted session (edit, arrange, duplicate, delete, undo, rotate, undo) | 36 / 36, no crash reports |

The text-edit figure was 321 / 380 before three fixes the same day. Fourteen
refusals were subset fonts whose every showing contained a ligature — one code
drawing "fi" — so the code-to-character mapping was never learned; the learner
now lines characters up with codes through known ligatures, and the splicer
writes a ligature code when the font has one. The other two: a line
ending in a space could not have its advance measured (PDFium's text page
drops a whitespace-only scratch run), and the scratch object was created at
the raw `Tf` size, which for the many producers that set 1pt and scale in the
text matrix is too small to measure.

The app sweep found a crash: four of thirty-six sessions died on ⌘Z with
`EXC_BAD_ACCESS` in `-[_NSUndoStack popAndInvoke]`. The inline editor's text
view registered its typing with the window's undo manager, which doesn't retain
targets, so undo after Apply invoked a freed text view. It now has a private
undo manager. Ten runs on the two worst documents and a fresh 36-document
sweep afterwards: no crash.

## Edit latency on a long document

A 310-page real PDF (2.9 MB), driven in the built app: jump to page 150, edit
a line, jump to page 300, edit another. The engine's time per edit, as the app
now logs it (`apply … in Nms`), with a subset font embedded both times:

| Edit | Engine time |
| --- | --- |
| Page 150, 25 characters | 56 ms |
| Page 300, 41 characters | 50 ms |

Modelling a page after a jump took about a second, all of it off the main
thread.

## A long session's memory

Forty-six operations in one scripted session on the dense Arabic licence —
thirty edit-and-undo cycles, ten duplicate-and-undo, six rotate-and-undo —
with the process's resident size sampled every five seconds:

| | |
| --- | --- |
| At open | 172 MB |
| Peak during the run | 272 MB |
| Two minutes idle afterwards | 188 MB |

Every operation applied; memory came back down when the work stopped, which
is the shape a session without a leak has.

## Editing while pages are being drawn

Everything PDFium does goes through one global actor, so an edit shares a
queue with every page being rendered. Measured by hand on a quiet machine: an
edit behind eight full-page renders of a dense licence took 91ms against 7ms
unqueued — under the threshold where anyone notices. The automated test
asserts the part that doesn't depend on the machine: edits applied while
rendering is in flight still come out correct and still leave the original
bytes alone.

## Rotated pages

| Check | Result |
| --- | --- |
| Upright text on a page turned 90°, 180°, 270° splices and verifies | yes |
| Text drawn at an angle is refused up front, and the refusal is warranted | yes |
| The refusal says what can still be done to the text | yes |

## Scripts that shape and reorder

Automated, in `ShapedEditTests` and `RealShapedDocumentTests`. The documents are
Apple's own macOS licence in four scripts, which are real typeset files with
lines split across many text objects and fonts subset to the glyphs they used.

| Check | Result |
| --- | --- |
| Shaped text written as glyph ids reads back as the text typed in | Arabic, Hebrew, Devanagari, Thai |
| A whole line rewritten in a page macOS itself drew | 4/4 scripts |
| Every shaped paragraph on page 1 of the real licence, rewritten in turn | Arabic 12/17, Hebrew 13/15, Devanagari 9/10, Thai 10/10 |
| A justified paragraph is still justified after rewriting | yes |
| The replacement face and size match what most of the paragraph is set in | yes |
| A paragraph that opens in bold and continues in regular keeps both faces after a rewrite | Arabic, Hebrew, Devanagari, Thai (real licence pages) |
| Typing inside the bold word stays bold; typing in the body stays regular | yes (`ShapedStyleCarrierTests`) |
| A paragraph rewritten with the text it already holds, where nothing should move | all four scripts |
| A paragraph rebroken into lines, including Thai, which has no spaces | yes |
| Clipping paths are not mistaken for rules between paragraphs | yes |
| Refused lines leave the document untouched, with a reason | yes |
| Edited file is still the original bytes plus an update | yes |
| Rendering inspected, not just extraction | joined forms, conjuncts, reordered short-i all correct |

Worth knowing by hand:

- Type a word into an Arabic or Hebrew line and check the letters still join
  either side of it, and that the line grows leftward from its right edge.
- Type into a Devanagari line with a short-i and copy the result out of Preview:
  it should come back in the order it was typed, not the order it is drawn.
- Add a sentence to an Arabic or Thai paragraph and check it rewraps, and that
  the warning appears if it now runs into what follows.
- Edit a paragraph that opens with a bold heading: the heading should still be
  bold and the body still regular afterwards.
- A line that is refused should say so and change nothing.
- A reshaped line that outgrows its column should warn about the overlap.
