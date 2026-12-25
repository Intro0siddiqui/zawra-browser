#include "config.h"
#include "ZawraGraphicsBridge.h"
#include "z_runtime.h"
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <wtf/Assertions.h>

#define ZLOG(msg, ...) do { \
    fprintf(stderr, "[ZAWRA-BRIDGE pid=%u tid=%llu] " msg "\n", zrt_process_pid(), (unsigned long long)zrt_process_tid(), ##__VA_ARGS__); \
    fflush(stderr); \
} while(0)

#if OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)

extern "C" {
    // Declarations for Zig FFI functions from z-graphics
    bool ZG_Initialize();
    void* ZG_CreateSurface(void* window, unsigned int width, unsigned int height);
    int ZG_ExportSurfaceFD(void* handle);
    bool ZG_ExportSurfaceDMABuf(void* surface, void* info);
    void ZG_DestroySurface(void* handle);

    // Compositor FFI functions
    void* ZG_CompositorInitialize(void* surface, unsigned int width, unsigned int height);
    bool ZG_CompositorRenderLayer(void* state);
    void ZG_CompositorDestroy(void* state);
    bool ZG_CompositorResize(void* state, unsigned int width, unsigned int height);
    void* ZG_CompositorGetSurfaceHandle(void* state);
}

namespace WebCore {

ZawraGraphicsBridge::~ZawraGraphicsBridge()
{
    if (m_compositorState) {
        ZG_CompositorDestroy(m_compositorState);
        m_compositorState = nullptr;
        m_surfaceHandle = nullptr;
    } else if (m_surfaceHandle) {
        ZG_DestroySurface(m_surfaceHandle);
        m_surfaceHandle = nullptr;
    }
}

ZawraGraphicsBridge& ZawraGraphicsBridge::singleton()
{
    static NeverDestroyed<ZawraGraphicsBridge> bridge;
    return bridge.get();
}

bool ZawraGraphicsBridge::initializeFromHostFD(int fd, uint32_t width, uint32_t height)
{
    ZLOG("initializeFromHostFD: fd=%d, size=%ux%u", fd, width, height);
    if (fd < 0) {
        ZLOG("FATAL: initializeFromHostFD called with invalid fd=%d", fd);
        return false;
    }
    m_hostFD = fd;
    m_compositorWidth = static_cast<int>(width);
    m_compositorHeight = static_cast<int>(height);

    bool initOk = ZG_Initialize();
    ZLOG("ZG_Initialize returned %s", initOk ? "true" : "false");
    if (!initOk) {
        ZLOG("FATAL: ZG_Initialize failed in initializeFromHostFD!");
        return false;
    }

    if (m_surfaceHandle) {
#if OS(LINUX)
        if (!ZG_BindWpeDMABuf(m_surfaceHandle, fd, width, height)) {
            ZLOG("FATAL: ZG_BindWpeDMABuf failed in initializeFromHostFD (fd=%d, size=%ux%u)", fd, width, height);
            return false;
        }
#else
        ZLOG("FATAL: ZG_BindWpeDMABuf is only supported on Linux (fd=%d, size=%ux%u)", fd, width, height);
        return false;
#endif
    }
    return true;
}

bool ZawraGraphicsBridge::initialize(void* windowHandle, int width, int height)
{
    ZLOG("initialize: window=%p, size=%dx%d, existingHandle=%p, hostFD=%d", windowHandle, width, height, m_surfaceHandle, m_hostFD);
    if (m_hostFD >= 0) {
        m_compositorWidth = width;
        m_compositorHeight = height;
        if (!m_surfaceHandle) {
            bool initOk = ZG_Initialize();
            if (!initOk) return false;
            void* handle = ZG_CreateSurface(windowHandle, width, height);
            if (!handle) {
                ZLOG("FATAL: ZG_CreateSurface failed in initialize(hostFD=%d, size=%dx%d)", m_hostFD, width, height);
                return false;
            }
            m_surfaceHandle = handle;
#if OS(LINUX)
            if (!ZG_BindWpeDMABuf(m_surfaceHandle, m_hostFD, width, height)) {
                ZLOG("FATAL: ZG_BindWpeDMABuf failed in initialize(hostFD=%d, size=%dx%d)", m_hostFD, width, height);
                return false;
            }
#else
            ZLOG("FATAL: ZG_BindWpeDMABuf is only supported on Linux (hostFD=%d, size=%dx%d)", m_hostFD, width, height);
            return false;
#endif
        }
        return true;
    }
    if (!m_surfaceHandle) {
        bool initOk = ZG_Initialize();
        ZLOG("ZG_Initialize returned %s", initOk ? "true" : "false");
        if (!initOk) {
            ZLOG("FATAL: ZG_Initialize failed!");
            return false;
        }
        void* handle = ZG_CreateSurface(windowHandle, width, height);
        ZLOG("ZG_CreateSurface returned handle=%p", handle);
        if (!handle) {
            ZLOG("FATAL: ZG_CreateSurface failed!");
            return false;
        }
        m_surfaceHandle = handle;
        m_compositorWidth = width;
        m_compositorHeight = height;

        m_compositorState = ZG_CompositorInitialize(m_surfaceHandle, width, height);
        ZLOG("ZG_CompositorInitialize returned state=%p", m_compositorState);
        if (!m_compositorState) {
            ZLOG("FATAL: ZG_CompositorInitialize returned null!");
            ZG_DestroySurface(m_surfaceHandle);
            m_surfaceHandle = nullptr;
            return false;
        }
    } else if (width != m_compositorWidth || height != m_compositorHeight) {
        ZLOG("Resize requested from %dx%d to %dx%d", m_compositorWidth, m_compositorHeight, width, height);
        if (m_compositorState) {
            bool ok = ZG_CompositorResize(m_compositorState, width, height);
            ZLOG("ZG_CompositorResize returned %s", ok ? "true" : "false");
            if (ok) {
                // CompositorState is an opaque non-extern Zig struct; use the exported accessor
                // instead of assuming field layout with *(void**)m_compositorState.
                m_surfaceHandle = ZG_CompositorGetSurfaceHandle(m_compositorState);
            }
        }
        m_compositorWidth = width;
        m_compositorHeight = height;
    }
    ZLOG("initialize OK: handle=%p, size=%dx%d", m_surfaceHandle, m_compositorWidth, m_compositorHeight);
    return true;
}

int ZawraGraphicsBridge::exportCompositorFD()
{
    ZLOG("exportCompositorFD called: m_surfaceHandle=%p, m_hostFD=%d", m_surfaceHandle, m_hostFD);
    if (m_hostFD >= 0) {
        int dupedFD = fcntl(m_hostFD, F_DUPFD_CLOEXEC, 0);
        if (dupedFD < 0) {
            ZLOG("ERROR: exportCompositorFD failed to dup m_hostFD=%d: errno=%d (%s)", m_hostFD, errno, std::strerror(errno));
            return -1;
        }
        ZLOG("exportCompositorFD: returning duplicated hostFD=%d (from m_hostFD=%d)", dupedFD, m_hostFD);
        return dupedFD;
    }
    if (!m_surfaceHandle) {
        ZLOG("FATAL ERROR: exportCompositorFD called but m_surfaceHandle is null!");
        fprintf(stderr, "FATAL ERROR: exportCompositorFD called but m_surfaceHandle is null!\n");
        fflush(stderr);
        RELEASE_ASSERT_NOT_REACHED();
    }
    ZLOG("About to call ZG_ExportSurfaceFD, handle=%p", m_surfaceHandle);
    int fd = ZG_ExportSurfaceFD(m_surfaceHandle);
    ZLOG("exportCompositorFD: handle=%p -> fd=%d", m_surfaceHandle, fd);
    if (fd < 0) {
        ZLOG("FATAL ERROR: ZG_ExportSurfaceFD failed: fd=%d", fd);
        fprintf(stderr, "FATAL ERROR: ZG_ExportSurfaceFD failed: fd=%d\n", fd);
        fflush(stderr);
        RELEASE_ASSERT_NOT_REACHED();
    }
    return fd;
}

bool ZawraGraphicsBridge::exportDMABuf(ZawraGraphicsDMABufInfo* info)
{
    ZLOG("exportDMABuf called: m_surfaceHandle=%p, info=%p", m_surfaceHandle, info);
    if (!m_surfaceHandle) {
        ZLOG("exportDMABuf failed: m_surfaceHandle is null");
        return false;
    }
    if (!info) {
        ZLOG("exportDMABuf failed: info is null");
        return false;
    }
    bool ok = ZG_ExportSurfaceDMABuf(m_surfaceHandle, static_cast<void*>(info));
    ZLOG("exportDMABuf: ZG_ExportSurfaceDMABuf returned %s", ok ? "true" : "false");
    return ok;
}

ZawraSurfaceKind ZawraGraphicsBridge::surfaceKind() const
{
    uint32_t rawKind = ZG_GetExternalSurfaceKind();
    switch (rawKind) {
    case static_cast<uint32_t>(ZawraSurfaceKind::LinuxDMABuf):
        return ZawraSurfaceKind::LinuxDMABuf;
    case static_cast<uint32_t>(ZawraSurfaceKind::MacOSIOSurface):
        return ZawraSurfaceKind::MacOSIOSurface;
    case static_cast<uint32_t>(ZawraSurfaceKind::WindowsHandle):
        return ZawraSurfaceKind::WindowsHandle;
    default:
        return ZawraSurfaceKind::None;
    }
}

bool ZawraGraphicsBridge::exportSurface(ZawraGraphicsSurfaceInfo* info)
{
    ZLOG("exportSurface called: m_surfaceHandle=%p, info=%p", m_surfaceHandle, info);
    if (!m_surfaceHandle) {
        ZLOG("exportSurface failed: m_surfaceHandle is null");
        return false;
    }
    if (!info) {
        ZLOG("exportSurface failed: info is null");
        return false;
    }
#if OS(LINUX)
    ZawraGraphicsDMABufInfo dmabufInfo {};
    bool ok = ZG_ExportSurfaceDMABuf(m_surfaceHandle, static_cast<void*>(&dmabufInfo));
    ZLOG("exportSurface: ZG_ExportSurfaceDMABuf returned %s", ok ? "true" : "false");
    if (!ok)
        return false;
    info->kind = ZawraSurfaceKind::LinuxDMABuf;
    info->width = dmabufInfo.width;
    info->height = dmabufInfo.height;
    info->stride = dmabufInfo.stride;
    info->offset = dmabufInfo.offset;
    info->format = dmabufInfo.drm_format;
    info->modifier = dmabufInfo.drm_modifier;
    info->handle.fd = dmabufInfo.fd;
    return true;
#else
    info->kind = ZawraSurfaceKind::None;
    fprintf(stderr, "[ZAWRA-GFX] exportSurface is not yet supported on this platform (kind=%u)\n", static_cast<unsigned>(surfaceKind()));
    fflush(stderr);
    return false;
#endif
}

void ZawraGraphicsBridge::presentFrame()
{
    if (m_surfaceHandle) {
        ZLOG("presentFrame: handle=%p, compositorState=%p", m_surfaceHandle, m_compositorState);
        if (m_compositorState) {
            bool rendered = ZG_CompositorRenderLayer(m_compositorState);
            ZLOG("presentFrame: CompositorRenderLayer returned %s", rendered ? "true" : "false");
        }
        // Direct ZG_SwapBuffers removed: presentation is handed over to UIProcess via IPC.
    }
}

void ZawraGraphicsBridge::renderLayer(void* state)
{
    void* targetState = state ? state : m_compositorState;
    if (m_surfaceHandle && targetState) {
        if (!ZG_CompositorRenderLayer(targetState))
            ZLOG("ERROR: ZG_CompositorRenderLayer failed (state=%p)", targetState);
    }
}

} // namespace WebCore

#endif // OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)
