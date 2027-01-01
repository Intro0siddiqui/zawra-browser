#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="$ROOT_DIR/webkit/source"
BUILD_DIR="$ROOT_DIR/webkit/build"

# Sync updated WebSQL-free ScriptExecutionContext headers/sources into webkit/source if changed
for rel in \
    CMakeLists.txt \
    Source/cmake/OptionsWPE.cmake \
    Source/WebKit/PlatformWPE.cmake \
    Source/WTF/wtf/glib/RunLoopGLib.cpp \
    Source/WTF/wtf/glib/GSocketMonitor.cpp \
    Source/WebKit/Platform/IPC/Connection.h \
    Source/WebKit/Platform/IPC/unix/ConnectionUnix.cpp \
    Source/WebCore/dom/ScriptExecutionContext.h \
    Source/WebCore/dom/ScriptExecutionContext.cpp \
    Source/WebKit/Shared/NativeWebKeyboardEvent.h \
    Source/WebKit/Shared/NativeWebMouseEvent.h \
    Source/WebKit/Shared/NativeWebWheelEvent.h \
    Source/WebKit/UIProcess/PageClient.h \
    Source/WebKit/UIProcess/PageLoadState.h \
    Source/WebKit/UIProcess/PageLoadState.cpp \
    Source/WebKit/UIProcess/API/wpe/PageClientImpl.h \
    Source/WebKit/UIProcess/WebPageProxy.cpp \
    Source/WebKit/UIProcess/wpe/WebPageProxyWPE.cpp \
    Source/WebKit/UIProcess/wpe/AcceleratedBackingStore.h \
    Source/WebKit/UIProcess/wpe/AcceleratedBackingStore.cpp \
    Source/WebKit/UIProcess/CoordinatedGraphics/DrawingAreaProxyCoordinatedGraphics.h \
    Source/WebKit/UIProcess/CoordinatedGraphics/DrawingAreaProxyCoordinatedGraphics.cpp \
    Source/WebKit/UIProcess/API/zawra/ZawraPageClient.h \
    Source/WebKit/UIProcess/API/zawra/ZawraPageAPI.h \
    Source/WebKit/UIProcess/API/zawra/ZawraPageAPI.cpp \
    Source/WebCore/platform/network/NetworkStorageSession.h \
    Source/WebCore/loader/cache/CachedResourceLoader.cpp \
    Source/WebCore/platform/network/soup/CookieSoup.cpp \
    Source/WebCore/platform/network/soup/NetworkStorageSessionSoup.cpp \
    Source/WebCore/platform/network/zawra/ZawraStorageBridge.h \
    Source/WebCore/platform/network/zawra/ZawraStorageBridge.cpp \
    Source/WebKit/NetworkProcess/NetworkProcess.cpp \
    Source/WebKit/NetworkProcess/znet/NetworkDataTaskZNet.cpp \
    Source/WebKit/NetworkProcess/ServiceWorker/ServiceWorkerFetchTask.cpp \
    Source/WebKit/NetworkProcess/cache/NetworkCacheStorage.cpp \
    Source/WebKit/NetworkProcess/cache/ZawraCacheBridge.h \
    Source/WebKit/NetworkProcess/cache/ZawraCacheBridge.cpp \
    Source/ThirdParty/skia/CMakeLists.txt \
    Source/WebCore/SourcesWPE.txt \
    Source/WebCore/platform/graphics/PlatformDisplay.h \
    Source/WebCore/platform/graphics/skia/PlatformDisplaySkia.cpp \
    Source/WebCore/platform/graphics/skia/ImageBufferSkiaAcceleratedBackend.cpp \
    Source/WebCore/platform/graphics/skia/SkiaPaintingEngine.cpp \
    Source/WebCore/platform/graphics/skia/SkiaBackingStore.cpp \
    Source/WebCore/platform/graphics/skia/SkiaUtilities.cpp \
    Source/WebCore/platform/graphics/skia/SkiaGPUAtlas.cpp \
    Source/WebCore/platform/graphics/skia/NativeImageSkia.cpp \
    Source/WebCore/platform/graphics/zawra/ZawraSkiaVulkan.h \
    Source/WebCore/platform/graphics/zawra/ZawraSkiaVulkan.cpp \
    Source/WebKit/WebProcess/WebPage/CoordinatedGraphics/AcceleratedSurface.h \
    Source/WebKit/WebProcess/WebPage/WebPage.cpp \
    Source/WebKit/WebProcess/WebPage/CoordinatedGraphics/AcceleratedSurface.cpp \
    Source/WebKit/WebProcess/WebPage/CoordinatedGraphics/ThreadedCompositor.cpp \
    Source/WebKit/WebProcess/wpe/WebProcessMainWPE.cpp; do
    if [ -f "$ROOT_DIR/patches/webkit/$rel" ] && [ -d "$SRC_DIR" ]; then
        if ! cmp -s "$ROOT_DIR/patches/webkit/$rel" "$SRC_DIR/$rel" 2>/dev/null; then
            mkdir -p "$(dirname "$SRC_DIR/$rel")"
            cp "$ROOT_DIR/patches/webkit/$rel" "$SRC_DIR/$rel"
        fi
    fi
done

# Idempotently apply incremental WebKit diffs from patches/webkit/diffs/*.patch
if [ -d "$ROOT_DIR/patches/webkit/diffs" ] && [ -d "$SRC_DIR" ]; then
    for patch_file in "$ROOT_DIR"/patches/webkit/diffs/*.patch; do
        [ -e "$patch_file" ] || continue
        if patch -d "$SRC_DIR" -p1 -R --dry-run --silent < "$patch_file" >/dev/null 2>&1; then
            echo "[configure_webkit] Patch already applied: $(basename "$patch_file")"
        elif patch -d "$SRC_DIR" -p1 --forward --dry-run --silent < "$patch_file" >/dev/null 2>&1; then
            echo "[configure_webkit] Applying patch: $(basename "$patch_file")"
            patch -d "$SRC_DIR" -p1 --forward < "$patch_file"
        else
            echo "[configure_webkit] ERROR: Patch failed dry-run against $SRC_DIR: $(basename "$patch_file")" >&2
            exit 1
        fi
    done
fi

# Clean any orphaned WebSQL headers or generated bindings left in DerivedSources from earlier builds
DERIVED_WEBCORE="$BUILD_DIR/WebCore/DerivedSources"
if [ -d "$DERIVED_WEBCORE" ]; then
    for hdr in "$SRC_DIR"/Source/WebCore/Modules/webdatabase/*.h; do
        [ -e "$hdr" ] || continue
        rm -f "$DERIVED_WEBCORE/$(basename "$hdr")"
    done
    rm -f "$DERIVED_WEBCORE"/JS{Database,DatabaseCallback,SQLError,SQLResultSet,SQLResultSetRowList,SQLStatementCallback,SQLStatementErrorCallback,SQLTransaction,SQLTransactionCallback,SQLTransactionErrorCallback}.{h,cpp,dep}
fi

# Default to OFF for fast incremental C++ edits; override with ENABLE_UNIFIED_BUILDS=ON for clean one-shot builds.
UNIFIED="${ENABLE_UNIFIED_BUILDS:-OFF}"

# Opt-in Vulkan backend (WPE WebKit 2.54 requires the volk CMake package when USE_VULKAN=ON).
USE_VULKAN="${USE_VULKAN:-OFF}"

# Pure-Vulkan Skia Ganesh backend via z-graphics (zero volk / VMA) and pure z-runtime RunLoop.
ZAWRA_SKIA_VULKAN="${ZAWRA_SKIA_VULKAN:-ON}"
ZAWRA_USE_PURE_ZRUNTIME_LOOP="${ZAWRA_USE_PURE_ZRUNTIME_LOOP:-ON}"

# Build-safe non-EGL / non-GBM WPE WebKit 2.54.6 configuration:
# - USE_GBM=OFF, USE_LIBDRM=ON, ENABLE_GPU_PROCESS=OFF, ENABLE_WPE_PLATFORM_DRM=OFF:
#   Removes libgbm linkage and disables the GBM-dependent GPU/DRM paths while keeping libdrm for zero-copy video DMA-BUF IPC.
# - ENABLE_WPE_LEGACY_API=OFF, ENABLE_WPE_QT_API=OFF:
#   Removes libwpe / wpebackend-fdo (libwayland-egl) and qtwpe (Epoxy) linkage.
# - ENABLE_WEBGL=OFF, ENABLE_WEBXR=OFF:
#   Sets USE_ANGLE=OFF (eliminates ANGLE EGL/GLES) and disables XR_USE_PLATFORM_EGL.
# - ENABLE_WPE_PLATFORM_WAYLAND=OFF:
#   Wayland subsurface embedding is retired in favor of ZawraPageAPI + z-graphics compositing.
#   ENABLE_WPE_PLATFORM=ON and ENABLE_WPE_PLATFORM_HEADLESS=ON remain enabled for upstream WPE headless.
# - USE_SKIA is PRIVATE ON by default in WPE 2.54 (CPU rasterization at runtime via
#   WEBKIT_SKIA_ENABLE_CPU_RENDERING=1 and WEBKIT_DISABLE_DMABUF_RENDERER=1).
# - Note: USE_GSTREAMER_GL was removed upstream in WebKit 2.48+, and upstream WPE 2.54
#   still requires Epoxy/USE_LIBEPOXY at compile time for GLDisplay.cpp / PlatformDisplay.cpp.
# WebKitCommon.cmake only defines a compile job pool when WEBKIT_NINJA_COMPILE_MAX
# is set at configure time; the CMAKE_JOB_POOL_* -D flags below are not sufficient
# (they name a pool that build.ninja never defines). Respect caller overrides.
export WEBKIT_NINJA_COMPILE_MAX="${WEBKIT_NINJA_COMPILE_MAX:-8}"
export WEBKIT_NINJA_LINK_MAX="${WEBKIT_NINJA_LINK_MAX:-1}"
# Surgically strip -Wno-sfinae-incomplete if present (idempotent; preserves
# -Wunknown-warning-option so real flag typos still fail loudly).
COMPILER_FLAGS_CMAKE="$SRC_DIR/Source/cmake/WebKitCompilerFlags.cmake"
if [ -f "$COMPILER_FLAGS_CMAKE" ] && grep -q -- '-Wno-sfinae-incomplete' "$COMPILER_FLAGS_CMAKE"; then
    echo "[configure_webkit] Stripping -Wno-sfinae-incomplete from Source/cmake/WebKitCompilerFlags.cmake"
    sed -i 's/-Wno-sfinae-incomplete//g' "$COMPILER_FLAGS_CMAKE"
fi

# Opt-in detachment toggle to configure without WPEPlatform (defaults to 0 / ON).
ZAWRA_DISABLE_WPE_PLATFORM="${ZAWRA_DISABLE_WPE_PLATFORM:-0}"
if [ "$ZAWRA_DISABLE_WPE_PLATFORM" = "1" ]; then
    ENABLE_WPE_PLATFORM_FLAG="OFF"
    ENABLE_WPE_PLATFORM_HEADLESS_FLAG="OFF"
else
    ENABLE_WPE_PLATFORM_FLAG="ON"
    ENABLE_WPE_PLATFORM_HEADLESS_FLAG="ON"
fi

cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G Ninja \
    -DPORT=WPE \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=clang \
    -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_C_COMPILER_LAUNCHER=sccache \
    -DCMAKE_CXX_COMPILER_LAUNCHER=sccache \
    -DCMAKE_EXE_LINKER_FLAGS="-fuse-ld=mold" \
    -DCMAKE_SHARED_LINKER_FLAGS="-fuse-ld=mold" \
    -DCMAKE_JOB_POOLS="compile=${WEBKIT_NINJA_COMPILE_MAX};link=${WEBKIT_NINJA_LINK_MAX}" \
    -DCMAKE_JOB_POOL_COMPILE=compile \
    -DCMAKE_JOB_POOL_LINK=link \
    -DENABLE_UNIFIED_BUILDS="$UNIFIED" \
    -DENABLE_MINIBROWSER=OFF \
    -DENABLE_API_TESTS=OFF \
    -DENABLE_INTROSPECTION=OFF \
    -DENABLE_DOCUMENTATION=OFF \
    -DENABLE_WEBDRIVER=OFF \
    -DZAWRA_USE_ZRUNTIME_LOOP=ON \
    -DZAWRA_USE_PURE_ZRUNTIME_LOOP="$ZAWRA_USE_PURE_ZRUNTIME_LOOP" \
    -DZAWRA_ZRUNTIME_INCLUDE_DIR="$ROOT_DIR/dependencies/z-runtime/include" \
    -DZAWRA_ZRUNTIME_LIBRARY="$ROOT_DIR/dependencies/z-runtime/zig-out/lib/libz_runtime.a" \
    -DUSE_GBM=OFF \
    -DUSE_LIBDRM=ON \
    -DENABLE_GPU_PROCESS=OFF \
    -DENABLE_WPE_PLATFORM="$ENABLE_WPE_PLATFORM_FLAG" \
    -DENABLE_WPE_PLATFORM_DRM=OFF \
    -DENABLE_WPE_PLATFORM_HEADLESS="$ENABLE_WPE_PLATFORM_HEADLESS_FLAG" \
    -DENABLE_WPE_PLATFORM_WAYLAND=OFF \
    -DENABLE_WPE_LEGACY_API=OFF \
    -DENABLE_WPE_QT_API=OFF \
    -DENABLE_WEBGL=OFF \
    -DENABLE_WEBXR=OFF \
    -DUSE_VULKAN="$USE_VULKAN" \
    -DZAWRA_SKIA_VULKAN="$ZAWRA_SKIA_VULKAN" \
    "$@"
