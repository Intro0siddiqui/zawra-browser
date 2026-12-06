#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="$ROOT_DIR/webkit/source"
BUILD_DIR="$ROOT_DIR/webkit/build"

# Default to OFF for fast incremental C++ edits; override with ENABLE_UNIFIED_BUILDS=ON for clean one-shot builds.
UNIFIED="${ENABLE_UNIFIED_BUILDS:-OFF}"

cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
    -DPORT=WPE \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=clang \
    -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_C_COMPILER_LAUNCHER=sccache \
    -DCMAKE_CXX_COMPILER_LAUNCHER=sccache \
    -DCMAKE_EXE_LINKER_FLAGS="-fuse-ld=mold" \
    -DCMAKE_SHARED_LINKER_FLAGS="-fuse-ld=mold" \
    -DCMAKE_JOB_POOLS="compile=8;link=1" \
    -DCMAKE_JOB_POOL_COMPILE=compile \
    -DCMAKE_JOB_POOL_LINK=link \
    -DENABLE_UNIFIED_BUILDS="$UNIFIED" \
    -DENABLE_MINIBROWSER=OFF \
    -DENABLE_API_TESTS=OFF \
    "$@"
