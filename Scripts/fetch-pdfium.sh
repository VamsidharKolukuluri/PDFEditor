#!/usr/bin/env bash
#
# fetch-pdfium.sh
#
# Downloads a pinned PDFium release from bblanchon/pdfium-binaries, verifies its
# SHA-256, and packages the headers + universal dylib into
# Vendor/PDFium.xcframework for consumption by the local PDFiumKit package.
#
# PDFium is BSD-3-Clause licensed; redistribution with the app is permitted.
#
# Usage: Scripts/fetch-pdfium.sh
#
set -euo pipefail

# --- Pinned release -----------------------------------------------------------
# Pin a specific chromium build so the engine behaviour is reproducible.
PDFIUM_TAG="chromium/8138"
PDFIUM_ASSET="pdfium-mac-univ.tgz"
# SHA-256 of the pinned asset (verified at authoring time).
PDFIUM_SHA256="bbc85a8306409267bcca6d961f0b416cde1fac2423411f5c14ab02b0b3e689fd"

# --- Paths --------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
VENDOR_DIR="${REPO_ROOT}/Vendor"
XCFRAMEWORK="${VENDOR_DIR}/PDFium.xcframework"
WORK_DIR="$(mktemp -d)"

cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT

# URL-encode the slash in the tag for the download URL.
TAG_ENCODED="${PDFIUM_TAG/\//%2F}"
DOWNLOAD_URL="https://github.com/bblanchon/pdfium-binaries/releases/download/${TAG_ENCODED}/${PDFIUM_ASSET}"

echo "==> Fetching PDFium ${PDFIUM_TAG} (${PDFIUM_ASSET})"
echo "    ${DOWNLOAD_URL}"
ARCHIVE="${WORK_DIR}/${PDFIUM_ASSET}"

# Retry with backoff; VPNs can drop TLS mid-handshake.
attempt=0
until curl -fSL --retry 5 --retry-delay 2 --connect-timeout 30 -o "${ARCHIVE}" "${DOWNLOAD_URL}"; do
    attempt=$((attempt + 1))
    if [ "${attempt}" -ge 3 ]; then
        echo "error: could not download PDFium after ${attempt} attempts" >&2
        exit 1
    fi
    echo "    download failed, retrying (${attempt})..." >&2
    sleep $((attempt * 3))
done

echo "==> Verifying SHA-256"
ACTUAL_SHA="$(shasum -a 256 "${ARCHIVE}" | awk '{print $1}')"
if [ "${ACTUAL_SHA}" != "${PDFIUM_SHA256}" ]; then
    echo "error: SHA-256 mismatch!" >&2
    echo "  expected: ${PDFIUM_SHA256}" >&2
    echo "  actual:   ${ACTUAL_SHA}" >&2
    exit 1
fi
echo "    OK (${ACTUAL_SHA})"

echo "==> Extracting"
EXTRACT_DIR="${WORK_DIR}/extracted"
mkdir -p "${EXTRACT_DIR}"
tar -xzf "${ARCHIVE}" -C "${EXTRACT_DIR}"

DYLIB_SRC="${EXTRACT_DIR}/lib/libpdfium.dylib"
INCLUDE_SRC="${EXTRACT_DIR}/include"
if [ ! -f "${DYLIB_SRC}" ]; then
    echo "error: libpdfium.dylib not found in archive" >&2
    exit 1
fi

# --- Prepare a staging dylib with an @rpath install name ----------------------
echo "==> Setting install name to @rpath/libpdfium.dylib"
STAGE_DIR="${WORK_DIR}/stage"
mkdir -p "${STAGE_DIR}"
DYLIB_STAGE="${STAGE_DIR}/libpdfium.dylib"
cp "${DYLIB_SRC}" "${DYLIB_STAGE}"
chmod u+w "${DYLIB_STAGE}"
install_name_tool -id "@rpath/libpdfium.dylib" "${DYLIB_STAGE}"

# --- Prepare headers + module map ---------------------------------------------
echo "==> Preparing headers and module map"
HEADERS_STAGE="${WORK_DIR}/headers"
mkdir -p "${HEADERS_STAGE}"
# Copy only the C headers (skip the .orig backup and the C++ cpp/ subdir).
for h in "${INCLUDE_SRC}"/*.h; do
    cp "${h}" "${HEADERS_STAGE}/"
done

# Generate a module map that exposes every top-level fpdf*.h header as module CPDFium.
MODULEMAP="${HEADERS_STAGE}/module.modulemap"
{
    echo "module CPDFium {"
    for h in "${HEADERS_STAGE}"/*.h; do
        echo "    header \"$(basename "${h}")\""
    done
    echo "    export *"
    echo "}"
} > "${MODULEMAP}"

# --- Build the xcframework ----------------------------------------------------
echo "==> Building PDFium.xcframework"
mkdir -p "${VENDOR_DIR}"
rm -rf "${XCFRAMEWORK}"
xcodebuild -create-xcframework \
    -library "${DYLIB_STAGE}" \
    -headers "${HEADERS_STAGE}" \
    -output "${XCFRAMEWORK}"

# Record provenance alongside the framework.
cp "${EXTRACT_DIR}/VERSION" "${VENDOR_DIR}/PDFIUM_VERSION" 2>/dev/null || true
cp "${EXTRACT_DIR}/LICENSE" "${VENDOR_DIR}/PDFIUM_LICENSE" 2>/dev/null || true
if [ -d "${EXTRACT_DIR}/licenses" ]; then
    rm -rf "${VENDOR_DIR}/PDFIUM_THIRD_PARTY_LICENSES"
    cp -R "${EXTRACT_DIR}/licenses" "${VENDOR_DIR}/PDFIUM_THIRD_PARTY_LICENSES"
fi

echo "==> Done: ${XCFRAMEWORK}"
echo "    PDFium ${PDFIUM_TAG}"
