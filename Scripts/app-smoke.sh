#!/bin/bash
# Drives the built app over a directory of PDFs with a scripted session and
# reports anything that went wrong. Catches app-layer problems the package
# tests can't see: hit-testing, selection, menus, rendering, crashes.
#
#   Scripts/app-smoke.sh /tmp/corpus [count]
set -uo pipefail
cd "$(dirname "$0")/.."
DIR="${1:-/tmp/corpus}"
COUNT="${2:-10}"
# PDFEDITOR_APP overrides the app to drive, so a long run can use a snapshot
# copy while the build in DerivedData changes underneath it.
APP="${PDFEDITOR_APP:-$(xcodebuild -scheme PDFEditor -configuration Debug -destination 'platform=macOS' -showBuildSettings 2>/dev/null \
      | awk -F' = ' '/ BUILT_PRODUCTS_DIR/ {print $2}' | head -1)/PDFEditor.app}"
LOG=/tmp/app-smoke-stream.log

pkill -9 -f "log stream" 2>/dev/null
: > "$LOG"
nohup log stream --level debug --predicate 'subsystem == "com.example.pdfeditor"' --style compact > "$LOG" 2>&1 &
sleep 1

# One script that works on any document: edit the first text, then arrange,
# duplicate, nudge, delete and undo an object, then a page operation.
SCRIPT="fit|wait:2500|click:#text|wait:1200|key:selectall|type:PDFEditor smoke|wait:300|applyedit|wait:2500"
SCRIPT="$SCRIPT|arrange:on|wait:600|click:#object|wait:900|key:tab|wait:500|arrangecmd:duplicate|wait:2500"
SCRIPT="$SCRIPT|arrangecmd:delete|wait:2000|key:undo|wait:1500|pagecmd:rotateRight|wait:2500|key:undo|wait:1500"

pass=0; fail=0; failed=()
# Largest files first: they have real text and graphics, not single icons.
# A third argument skips that many from the top, so successive runs can walk
# further down a big corpus instead of repeating the same files.
SKIP="${3:-0}"
for f in $(ls -S "$DIR"/*.pdf 2>/dev/null | tail -n +"$((SKIP + 1))" | head -"$COUNT"); do
    name=$(basename "$f")
    cp "$f" /tmp/app-smoke.pdf
    pkill -9 -f "PDFEditor.app/Contents/MacOS/PDFEditor" 2>/dev/null; sleep 1
    mark=$(( $(wc -l < "$LOG" | tr -d " ") + 1 ))
    open -a "$APP" /tmp/app-smoke.pdf --args -ApplePersistenceIgnoreState YES -PDFEditorDebugScript "$SCRIPT"
    sleep 24
    if pgrep -f "PDFEditor.app/Contents/MacOS/PDFEditor" >/dev/null; then
        slice=$(sed -n "${mark},\$p" "$LOG" 2>/dev/null)
        ops=$(echo "$slice" | grep -ac "Edit\] \(apply\|arranged\|inserted\|page command\)")
        printf "ok    %-44s %s operations\n" "$name" "$ops"
        pass=$((pass+1))
    else
        printf "CRASH %-44s\n" "$name"
        failed+=("$name"); fail=$((fail+1))
    fi
done
pkill -9 -f "PDFEditor.app/Contents/MacOS/PDFEditor" 2>/dev/null
echo "---"
echo "app smoke: $pass ran to completion, $fail crashed"
[ ${#failed[@]} -eq 0 ] || printf 'crashed: %s\n' "${failed[@]}"
[ "$fail" -eq 0 ]
