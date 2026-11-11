#!/usr/bin/env bash
#
# Runs the PDFEditorKit package tests from the command line.
#
# `swift test` must run under the full Xcode toolchain (not Command Line Tools),
# otherwise the Swift Testing framework is not on the search path. We point
# DEVELOPER_DIR at Xcode explicitly in case `xcode-select -p` is CommandLineTools.
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "${SCRIPT_DIR}/../Packages" && pwd)"

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [ ! -d "${DEV_DIR}/Platforms/MacOSX.platform" ]; then
    DEV_DIR="/Applications/Xcode.app/Contents/Developer"
fi

cd "${PKG_DIR}"
exec env DEVELOPER_DIR="${DEV_DIR}" swift test "$@"
