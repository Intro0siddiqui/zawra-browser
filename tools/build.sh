#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-release}"
ZIG_BIN="${ZIG:-zig}"

copy_hajr_ffi() {
    if [ -d "$ROOT_DIR/webkit/build/lib" ]; then
        for ext in so dylib; do
            if [ -f "$ROOT_DIR/dependencies/hajr/zig-out/lib/libhajr_ffi.$ext" ]; then
                cp "$ROOT_DIR/dependencies/hajr/zig-out/lib/libhajr_ffi.$ext" "$ROOT_DIR/webkit/build/lib/libhajr_ffi.$ext"
            fi
        done
    fi
}

echo "=== Checking Zig code safety rules ==="
if ! python3 "$ROOT_DIR/tools/check_zig_rules.py"; then
    echo "error: Zig safety rules check failed (see violations above)" >&2
    exit 1
fi

if [ "$MODE" = "--dev" ]; then
    echo "=== Building dependencies/z-runtime/ (Zig Debug) ==="
    (cd "$ROOT_DIR/dependencies/z-runtime" && "$ZIG_BIN" build)

    echo "=== Building dependencies/hajr/ (Zig Debug) ==="
    (cd "$ROOT_DIR/dependencies/hajr" && "$ZIG_BIN" build)

    copy_hajr_ffi

    if [ -f "$ROOT_DIR/dependencies/z-graphics/build.zig" ]; then
        echo "=== Building dependencies/z-graphics/ (Zig Debug) ==="
        (cd "$ROOT_DIR/dependencies/z-graphics" && "$ZIG_BIN" build)
    fi

    echo "=== Building ui/ (Zig Debug) ==="
    (cd "$ROOT_DIR/ui" && "$ZIG_BIN" build)

    echo "=== Building zawra (Cargo dev) ==="
    # Build both lib and bin targets so target/debug/libzawra_browser.a stays fresh for WebKit.
    # Also build standalone z-net-engine so target/debug/libz_net_engine.a stays fresh for libWPEWebKit.
    (cd "$ROOT_DIR" && cargo build -p z-net-engine)
    (cd "$ROOT_DIR" && cargo build)
else
    echo "=== Building dependencies/z-runtime/ (Zig ReleaseSafe) ==="
    (cd "$ROOT_DIR/dependencies/z-runtime" && "$ZIG_BIN" build -Doptimize=ReleaseSafe)

    echo "=== Building dependencies/hajr/ (Zig ReleaseSafe) ==="
    (cd "$ROOT_DIR/dependencies/hajr" && "$ZIG_BIN" build -Doptimize=ReleaseSafe)

    copy_hajr_ffi

    if [ -f "$ROOT_DIR/dependencies/z-graphics/build.zig" ]; then
        echo "=== Building dependencies/z-graphics/ (Zig ReleaseFast) ==="
        (cd "$ROOT_DIR/dependencies/z-graphics" && "$ZIG_BIN" build -Doptimize=ReleaseFast)
    fi

    echo "=== Building ui/ (Zig ReleaseFast) ==="
    (cd "$ROOT_DIR/ui" && "$ZIG_BIN" build -Doptimize=ReleaseFast)

    echo "=== Building zawra (Cargo release) ==="
    # NOTE: must build the lib target too — libWPEWebKit links
    # target/release/libzawra_browser.a, which --bin-only builds don't refresh.
    # NOTE: cargo build --release does NOT refresh standalone target/release/libz_net_engine.a;
    # build z-net-engine explicitly before relinking libWPEWebKit-2.0.so.
    (cd "$ROOT_DIR" && cargo build --release -p z-net-engine)
    (cd "$ROOT_DIR" && cargo build --release)
fi

# Auto-clean Cargo target/ if it exceeds 6 GB (6442450944 bytes)
LIMIT_BYTES=$((6 * 1024 * 1024 * 1024))
if [ -d "$ROOT_DIR/target" ]; then
    TARGET_KB=$(du -sk "$ROOT_DIR/target" | awk '{print $1}')
    TARGET_BYTES=$((TARGET_KB * 1024))
    if [ "$TARGET_BYTES" -gt "$LIMIT_BYTES" ]; then
        echo "=== target/ exceeds 6GB ($((TARGET_BYTES / 1024 / 1024)) MB), running cargo sweep ==="
        if command -v cargo-sweep >/dev/null 2>&1 || cargo sweep --version >/dev/null 2>&1; then
            (cd "$ROOT_DIR" && cargo sweep --maxsize 6GB)
        else
            echo "cargo-sweep not installed; skipping auto-sweep"
        fi
    fi
fi
