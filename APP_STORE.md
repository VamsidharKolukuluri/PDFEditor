# App Store readiness

## Done in the project
- Sandbox with user-selected read/write; no network except optional Google Fonts
  download (user-initiated, from the font badge).
- Hardened Runtime (Release), PrivacyInfo.xcprivacy, Info.plist category
  (Productivity), document type (PDF, Alternate handler), copyright with the
  PDFium acknowledgement; Credits.rtf; app icon set.
- No private API. Debug-only automation (`-PDFEditorDebugScript`) is compiled
  out of Release.
- Universal binary (Apple silicon + Intel), macOS 14+.

## Needs the account owner
- Signing team (DEVELOPMENT_TEAM) and bundle identifier of your choice.
- Archive → Distribute → App Store Connect; notarization is implicit for the
  store, `xcrun notarytool` for direct distribution.
- App Store Connect: screenshots (1280×800 or larger), description, keywords,
  support URL, privacy policy URL (the app collects nothing; the Google Fonts
  download contacts fonts.google.com only when the user asks).
- Export compliance: the app uses standard encryption only to open/save
  protected PDFs (exempt category; answer "yes, exempt").

## Review notes (suggested)
"PDF Editor edits text, images, shapes and tables inside PDF files in place.
Changes are written as incremental updates so the original content is never
re-encoded. No account or network is required; an optional feature downloads an
open-licensed font from Google Fonts when the user chooses it."
