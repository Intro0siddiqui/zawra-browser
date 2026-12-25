#!/usr/bin/env sh
# Generate or verify include/zawra_ffi.h using standalone cbindgen (no build-dep needed).
# Usage:
#   ./tools/gen_ffi_header.sh          # write include/zawra_ffi.h
#   ./tools/gen_ffi_header.sh --check  # fail if committed header is out of sync (for CI)
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT_FILE="$REPO_ROOT/include/zawra_ffi.h"
CONFIG_FILE="$REPO_ROOT/cbindgen.toml"

if ! command -v cbindgen >/dev/null 2>&1; then
    echo "error: cbindgen not found on PATH." >&2
    echo "Install with: cargo install --locked cbindgen@^0.29" >&2
    exit 1
fi

mkdir -p "$REPO_ROOT/include"

if [ "${1:-}" = "--check" ]; then
    TMP_FILE="$(mktemp "${TMPDIR:-/tmp}/zawra_ffi.XXXXXX.h")"
    trap 'rm -f "$TMP_FILE"' EXIT
    cbindgen --config "$CONFIG_FILE" --crate zawra-browser --output "$TMP_FILE" "$REPO_ROOT"
    if [ ! -f "$OUT_FILE" ]; then
        echo "error: $OUT_FILE does not exist. Run ./tools/gen_ffi_header.sh" >&2
        exit 1
    fi
    if ! diff -u "$OUT_FILE" "$TMP_FILE"; then
        echo "error: $OUT_FILE is out of date. Run ./tools/gen_ffi_header.sh" >&2
        exit 1
    fi
    echo "ok: $OUT_FILE is up to date."
else
    cbindgen --config "$CONFIG_FILE" --crate zawra-browser --output "$OUT_FILE" "$REPO_ROOT"
    echo "wrote: $OUT_FILE"
fi
