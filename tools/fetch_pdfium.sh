#!/usr/bin/env bash
# Fetches and verifies @embedpdf/pdfium@2.15.1 (Apache-2.0 / MIT / BSD-3-Clause)
# for offline zawra://pdf rendering.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-$REPO_ROOT/resources/pdfium}"
VERSION="2.15.1"
TARBALL_URL="https://registry.npmjs.org/@embedpdf/pdfium/-/pdfium-${VERSION}.tgz"
EXPECTED_SHA512="a831f88049064904f488cfbd3b1e99b72f2be807bce1056d6dd0ca4f8b2f90460b2587c76a09073353b36250ea361033a125182ee24e4cdd313393ff0efbd7c5"

if [[ -f "$OUT_DIR/pdfium.wasm" && -f "$OUT_DIR/index.browser.js" ]]; then
    echo "[fetch_pdfium] Already present in $OUT_DIR"
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[fetch_pdfium] Downloading @embedpdf/pdfium@${VERSION}..."
curl -fsSL -A "Mozilla/5.0 (compatible; zawra-build)" "$TARBALL_URL" -o "$TMP_DIR/pdfium.tgz"

ACTUAL_SHA512="$(sha512sum "$TMP_DIR/pdfium.tgz" | awk '{print $1}')"
if [[ "$ACTUAL_SHA512" != "$EXPECTED_SHA512" ]]; then
    echo "[fetch_pdfium] ERROR: SHA-512 mismatch!" >&2
    echo "  expected: $EXPECTED_SHA512" >&2
    echo "  actual:   $ACTUAL_SHA512" >&2
    exit 1
fi

tar -xzf "$TMP_DIR/pdfium.tgz" -C "$TMP_DIR"
mkdir -p "$OUT_DIR"
cp "$TMP_DIR/package/dist/pdfium.wasm" "$OUT_DIR/pdfium.wasm"
cp "$TMP_DIR/package/dist/index.browser.js" "$OUT_DIR/index.browser.js"
cp "$TMP_DIR/package/LICENSE" "$OUT_DIR/LICENSE"
cp "$TMP_DIR/package/LICENSE.pdfium" "$OUT_DIR/LICENSE.pdfium"
echo "[fetch_pdfium] Installed PDFium WASM (${VERSION}) into $OUT_DIR"
