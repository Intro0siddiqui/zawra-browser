#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-release}"

if [ "$MODE" = "--dev" ]; then
    echo "=== Building dependencies/z-runtime/ (Zig Debug) ==="
    (cd "$ROOT_DIR/dependencies/z-runtime" && zig build)

    echo "=== Building dependencies/hajr/ (Zig Debug) ==="
    (cd "$ROOT_DIR/dependencies/hajr" && zig build)

    if [ -d "$ROOT_DIR/webkit/build/lib" ] && [ -f "$ROOT_DIR/dependencies/hajr/zig-out/lib/libhajr_ffi.so" ]; then
        cp "$ROOT_DIR/dependencies/hajr/zig-out/lib/libhajr_ffi.so" "$ROOT_DIR/webkit/build/lib/libhajr_ffi.so"
    fi

    echo "=== Building ui/ (Zig Debug) ==="
    (cd "$ROOT_DIR/ui" && zig build)

    echo "=== Building zawra (Cargo dev) ==="
    (cd "$ROOT_DIR" && cargo build --bin zawra)
else
    echo "=== Building dependencies/z-runtime/ (Zig ReleaseSafe) ==="
    (cd "$ROOT_DIR/dependencies/z-runtime" && zig build -Doptimize=ReleaseSafe)

    echo "=== Building dependencies/hajr/ (Zig ReleaseSafe) ==="
    (cd "$ROOT_DIR/dependencies/hajr" && zig build -Doptimize=ReleaseSafe)

    if [ -d "$ROOT_DIR/webkit/build/lib" ] && [ -f "$ROOT_DIR/dependencies/hajr/zig-out/lib/libhajr_ffi.so" ]; then
        cp "$ROOT_DIR/dependencies/hajr/zig-out/lib/libhajr_ffi.so" "$ROOT_DIR/webkit/build/lib/libhajr_ffi.so"
    fi

    echo "=== Building ui/ (Zig ReleaseFast) ==="
    (cd "$ROOT_DIR/ui" && zig build -Doptimize=ReleaseFast)

    echo "=== Building zawra (Cargo release) ==="
    # NOTE: must build the lib target too — libWPEWebKit links
    # target/release/libzawra_browser.a, which --bin-only builds don't refresh.
    (cd "$ROOT_DIR" && cargo build --release)
fi

# Auto-clean Cargo target/ if it exceeds 6 GB (6442450944 bytes)
LIMIT_BYTES=$((6 * 1024 * 1024 * 1024))
if [ -d "$ROOT_DIR/target" ]; then
    TARGET_BYTES=$(du -sb "$ROOT_DIR/target" | awk '{print $1}')
    if [ "$TARGET_BYTES" -gt "$LIMIT_BYTES" ]; then
        echo "=== target/ exceeds 6GB ($((TARGET_BYTES / 1024 / 1024)) MB), running cargo sweep ==="
        if command -v cargo-sweep >/dev/null 2>&1 || cargo sweep --version >/dev/null 2>&1; then
            (cd "$ROOT_DIR" && cargo sweep --maxsize 6GB)
        else
            echo "cargo-sweep not installed; skipping auto-sweep"
        fi
    fi
fi
