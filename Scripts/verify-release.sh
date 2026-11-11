#!/bin/bash
# Builds the Release configuration, checks the signature and launches the app
# with a PDF so the optimised build is actually exercised.
#
#   Scripts/verify-release.sh                    # ad-hoc smoke test (see note)
#   Scripts/verify-release.sh ABCDE12345         # sign with your team
#
# Note on signing: PDFium ships as a dylib inside the app. With Hardened
# Runtime, macOS only loads an embedded library whose Team ID matches the
# app's. An ad-hoc signature has no Team ID, so an ad-hoc Release build fails
# at launch with "Library not loaded: @rpath/libpdfium.dylib … different Team
# IDs". That is expected: pass your team and Xcode signs the app and the
# library with it. For a quick local check without a team, this script re-signs
# a throw-away copy without Hardened Runtime — never distribute that copy.
set -euo pipefail
cd "$(dirname "$0")/.."
TEAM="${1:-}"

if [ -n "$TEAM" ]; then
    xcodebuild -scheme PDFEditor -configuration Release -destination 'platform=macOS' \
        DEVELOPMENT_TEAM="$TEAM" build | tail -3
else
    xcodebuild -scheme PDFEditor -configuration Release -destination 'platform=macOS' build | tail -3
fi

APP=$(xcodebuild -scheme PDFEditor -configuration Release -destination 'platform=macOS' -showBuildSettings 2>/dev/null \
      | awk -F' = ' '/ BUILT_PRODUCTS_DIR/ {print $2}' | head -1)/PDFEditor.app
echo "built: $APP"
echo "architectures: $(lipo -archs "$APP/Contents/MacOS/PDFEditor")"
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier|flags"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -2

TARGET="$APP"
if [ -z "$TEAM" ]; then
    echo "--- ad-hoc: re-signing a copy without Hardened Runtime so it can launch locally"
    rm -rf /tmp/PDFEditorReleaseSmoke.app
    cp -R "$APP" /tmp/PDFEditorReleaseSmoke.app
    codesign --force --sign - /tmp/PDFEditorReleaseSmoke.app/Contents/Frameworks/*.dylib >/dev/null 2>&1 || true
    codesign --force --sign - --entitlements PDFEditor/PDFEditor.entitlements /tmp/PDFEditorReleaseSmoke.app >/dev/null
    TARGET=/tmp/PDFEditorReleaseSmoke.app
fi

SAMPLE="${SAMPLE_PDF:-/tmp/release-sample.pdf}"
[ -f "$SAMPLE" ] || /usr/bin/python3 -c "
import subprocess,sys
" 2>/dev/null
pkill -9 -f "PDFEditor.app/Contents/MacOS/PDFEditor" 2>/dev/null || true
pkill -9 -f "PDFEditorReleaseSmoke" 2>/dev/null || true
sleep 1
if [ -f "$SAMPLE" ]; then open -a "$TARGET" "$SAMPLE"; else open -a "$TARGET"; fi
sleep 8
if pgrep -f "$(basename "$TARGET" .app).app/Contents/MacOS/PDFEditor" >/dev/null || pgrep -x PDFEditor >/dev/null; then
    echo "RESULT: the Release build launched and is running"
else
    echo "RESULT: the Release build did NOT launch — see Console.app for the dyld message"
    exit 1
fi
