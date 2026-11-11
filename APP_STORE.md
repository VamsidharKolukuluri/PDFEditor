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

## Signing and the embedded PDFium library (read before the first Release build)

PDFium ships as `libpdfium.dylib` inside the app bundle. With Hardened Runtime,
macOS loads an embedded library only when its Team ID matches the app's. An
**ad-hoc** signature has no Team ID, so an ad-hoc Release build fails at launch:

```
dyld: Library not loaded: @rpath/libpdfium.dylib
  Reason: … mapping process and mapped file (non-platform) have different Team IDs
```

This is a signing-configuration artifact, not a defect in the app: set
`DEVELOPMENT_TEAM` and Xcode signs the app and the library with the same team,
and it loads. Do **not** add `com.apple.security.cs.disable-library-validation`
to work around it — that weakens the app and invites review questions.

`Scripts/verify-release.sh [TEAMID]` builds Release, prints the architectures
and signature, verifies it and launches the app. Without a team it re-signs a
throw-away copy without Hardened Runtime so the optimised build can still be
smoke-tested locally (verified working 2026-11-11); never distribute that copy.

Also check before submitting: the Release binary must be universal
(`lipo -archs` should print `x86_64 arm64`). On a machine with only Apple
silicon, Xcode may build arm64 only unless `ARCHS` is set to the standard
architectures for Release.

## Logging and privacy

The app writes nothing to the system log in a Release build except a one-line
summary per edit (kind, byte delta). Document text, file names and gesture
traces are Debug-only, and the typed text is never logged — only its length.
`PrivacyInfo.xcprivacy` declares no tracking and no collected data; the only
network use is the optional Google Fonts download the user starts from the font
badge.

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
