#!/usr/bin/env bash
# Regenerate include/zawra_ffi.h from Rust FFI definitions via cbindgen.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONFIG_FILE="${REPO_ROOT}/cbindgen.toml"
OUTPUT_FILE="${REPO_ROOT}/include/zawra_ffi.h"

if ! command -v cbindgen >/dev/null 2>&1; then
    echo "[zawra-ffi] ERROR: 'cbindgen' not found in PATH." >&2
    echo "[zawra-ffi] Install it with: cargo install cbindgen" >&2
    echo "[zawra-ffi] Refusing to overwrite ${OUTPUT_FILE}." >&2
    exit 1
fi

if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "[zawra-ffi] ERROR: cbindgen config not found: ${CONFIG_FILE}" >&2
    exit 1
fi

mkdir -p "${REPO_ROOT}/include"

echo "[zawra-ffi] Generating ${OUTPUT_FILE} using ${CONFIG_FILE}..."
cbindgen \
    --config "${CONFIG_FILE}" \
    --crate zawra-browser \
    --output "${OUTPUT_FILE}"

if [[ ! -s "${OUTPUT_FILE}" ]]; then
    echo "[zawra-ffi] ERROR: cbindgen produced an empty header: ${OUTPUT_FILE}" >&2
    exit 1
fi

echo "[zawra-ffi] Successfully generated ${OUTPUT_FILE}."
