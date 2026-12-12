#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="$ROOT_DIR/webkit/source"
BUILD_DIR="$ROOT_DIR/webkit/build"

# Default to OFF for fast incremental C++ edits; override with ENABLE_UNIFIED_BUILDS=ON for clean one-shot builds.
UNIFIED="${ENABLE_UNIFIED_BUILDS:-OFF}"

# Opt-in Vulkan backend (WPE WebKit 2.54 requires the volk CMake package when USE_VULKAN=ON).
USE_VULKAN="${USE_VULKAN:-OFF}"

# Build-safe non-EGL / non-GBM WPE WebKit 2.54.3 configuration:
# - USE_GBM=OFF, USE_LIBDRM=OFF, ENABLE_GPU_PROCESS=OFF, ENABLE_WPE_PLATFORM_DRM=OFF:
#   Removes libgbm and libdrm linkage and disables the GBM-dependent GPU/DRM paths.
# - ENABLE_WPE_LEGACY_API=OFF, ENABLE_WPE_QT_API=OFF:
#   Removes libwpe / wpebackend-fdo (libwayland-egl) and qtwpe (Epoxy) linkage.
# - ENABLE_WEBGL=OFF, ENABLE_WEBXR=OFF:
#   Sets USE_ANGLE=OFF (eliminates ANGLE EGL/GLES) and disables XR_USE_PLATFORM_EGL.
# - USE_SKIA is PRIVATE ON by default in WPE 2.54 (CPU rasterization at runtime via
#   WEBKIT_SKIA_ENABLE_CPU_RENDERING=1 and WEBKIT_DISABLE_DMABUF_RENDERER=1).
# - Note: USE_GSTREAMER_GL was removed upstream in WebKit 2.48+, and upstream WPE 2.54
#   still requires Epoxy/USE_LIBEPOXY at compile time for GLDisplay.cpp / PlatformDisplay.cpp.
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
    -DUSE_GBM=OFF \
    -DUSE_LIBDRM=OFF \
    -DENABLE_GPU_PROCESS=OFF \
    -DENABLE_WPE_PLATFORM=ON \
    -DENABLE_WPE_PLATFORM_DRM=OFF \
    -DENABLE_WPE_PLATFORM_HEADLESS=ON \
    -DENABLE_WPE_PLATFORM_WAYLAND=ON \
    -DENABLE_WPE_LEGACY_API=OFF \
    -DENABLE_WPE_QT_API=OFF \
    -DENABLE_WEBGL=OFF \
    -DENABLE_WEBXR=OFF \
    -DUSE_VULKAN="$USE_VULKAN" \
    "$@"
