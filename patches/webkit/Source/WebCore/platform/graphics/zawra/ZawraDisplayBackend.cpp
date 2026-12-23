#include "config.h"
#include "ZawraDisplayBackend.h"

#if OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)

#include "z_runtime.h"
#include <cstdio>
#include <utility>

#define ZDISPLAY_LOG(level, msg, ...) do { \
    std::fprintf(stderr, "[ZAWRA-DISPLAY %s pid=%u tid=%llu] " msg "\n", level, zrt_process_pid(), static_cast<unsigned long long>(zrt_process_tid()), ##__VA_ARGS__); \
    std::fflush(stderr); \
} while (0)

namespace WebCore {

ZawraDisplayBackend::~ZawraDisplayBackend()
{
    destroy();
}

ZawraDisplayBackend::ZawraDisplayBackend(ZawraDisplayBackend&& other) noexcept
    : m_windowHandle(std::exchange(other.m_windowHandle, nullptr))
    , m_width(std::exchange(other.m_width, 0))
    , m_height(std::exchange(other.m_height, 0))
{
}

ZawraDisplayBackend& ZawraDisplayBackend::operator=(ZawraDisplayBackend&& other) noexcept
{
    if (this != &other) {
        destroy();
        m_windowHandle = std::exchange(other.m_windowHandle, nullptr);
        m_width = std::exchange(other.m_width, 0);
        m_height = std::exchange(other.m_height, 0);
    }
    return *this;
}

bool ZawraDisplayBackend::createWindow(uint32_t width, uint32_t height)
{
    if (width == 0 || height == 0) {
        ZDISPLAY_LOG("ERROR", "createWindow: invalid dimensions width=%u height=%u", width, height);
        return false;
    }

    if (m_windowHandle) {
        ZDISPLAY_LOG("ERROR", "createWindow: window already open (handle=%p current=%ux%u requested=%ux%u)", m_windowHandle, m_width, m_height, width, height);
        return false;
    }

    void* handle = ZG_CreateWindow(width, height);
    if (!handle) {
        ZDISPLAY_LOG("ERROR", "createWindow: ZG_CreateWindow(%u, %u) returned null", width, height);
        return false;
    }

    m_windowHandle = handle;
    m_width = width;
    m_height = height;
    return true;
}

void ZawraDisplayBackend::destroy()
{
    if (!m_windowHandle) {
        m_width = 0;
        m_height = 0;
        return;
    }

    void* handle = std::exchange(m_windowHandle, nullptr);
    m_width = 0;
    m_height = 0;
    ZG_DestroyWindow(handle);
}

void ZawraDisplayBackend::pollEvents()
{
    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "pollEvents: called with no open window");
        return;
    }

    ZG_PollEvents(m_windowHandle);
}

bool ZawraDisplayBackend::checkResize(uint32_t& outWidth, uint32_t& outHeight)
{
    outWidth = 0;
    outHeight = 0;

    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "checkResize: called with no open window");
        return false;
    }

    uint32_t newWidth = 0;
    uint32_t newHeight = 0;
    if (!ZG_CheckWindowResize(m_windowHandle, &newWidth, &newHeight))
        return false;

    if (newWidth == 0 || newHeight == 0) {
        ZDISPLAY_LOG("ERROR", "checkResize: ZG_CheckWindowResize(handle=%p) returned invalid dimensions %ux%u", m_windowHandle, newWidth, newHeight);
        return false;
    }

    m_width = newWidth;
    m_height = newHeight;
    outWidth = newWidth;
    outHeight = newHeight;
    return true;
}

bool ZawraDisplayBackend::shouldClose() const
{
    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "shouldClose: called with no open window");
        return false;
    }

    return ZG_ShouldClose(m_windowHandle);
}

void ZawraDisplayBackend::flush()
{
    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "flush: called with no open window");
        return;
    }

    ZG_Flush(m_windowHandle);
}

ZawraWindowBackendKind ZawraDisplayBackend::backendKind() const
{
    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "backendKind: called with no open window");
        return ZawraWindowBackendKind::None;
    }

    uint32_t rawKind = ZG_GetWindowBackendKind(m_windowHandle);
    switch (rawKind) {
    case static_cast<uint32_t>(ZawraWindowBackendKind::Wayland):
        return ZawraWindowBackendKind::Wayland;
    case static_cast<uint32_t>(ZawraWindowBackendKind::X11):
        return ZawraWindowBackendKind::X11;
    case static_cast<uint32_t>(ZawraWindowBackendKind::Cocoa):
        return ZawraWindowBackendKind::Cocoa;
    case static_cast<uint32_t>(ZawraWindowBackendKind::Win32):
        return ZawraWindowBackendKind::Win32;
    case static_cast<uint32_t>(ZawraWindowBackendKind::Android):
        return ZawraWindowBackendKind::Android;
    case static_cast<uint32_t>(ZawraWindowBackendKind::None):
        ZDISPLAY_LOG("WARN", "backendKind: ZG_GetWindowBackendKind(handle=%p) returned None (0)", m_windowHandle);
        return ZawraWindowBackendKind::None;
    default:
        ZDISPLAY_LOG("WARN", "backendKind: ZG_GetWindowBackendKind(handle=%p) returned unknown kind=%u", m_windowHandle, rawKind);
        return ZawraWindowBackendKind::None;
    }
}

void* ZawraDisplayBackend::nativeDisplayHandle() const
{
    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "nativeDisplayHandle: called with no open window");
        return nullptr;
    }

    void* displayHandle = ZG_GetNativeDisplayHandle(m_windowHandle);
    if (!displayHandle)
        ZDISPLAY_LOG("WARN", "nativeDisplayHandle: ZG_GetNativeDisplayHandle(handle=%p) returned null while window is open (size=%ux%u)", m_windowHandle, m_width, m_height);

    return displayHandle;
}

void* ZawraDisplayBackend::nativeSurfaceHandle() const
{
    if (!m_windowHandle) {
        ZDISPLAY_LOG("WARN", "nativeSurfaceHandle: called with no open window");
        return nullptr;
    }

    void* surfaceHandle = ZG_GetNativeSurfaceHandle(m_windowHandle);
    if (!surfaceHandle)
        ZDISPLAY_LOG("WARN", "nativeSurfaceHandle: ZG_GetNativeSurfaceHandle(handle=%p) returned null while window is open (size=%ux%u)", m_windowHandle, m_width, m_height);

    return surfaceHandle;
}

ZawraSurfaceKind ZawraDisplayBackend::externalSurfaceKind() const
{
    uint32_t rawKind = ZG_GetExternalSurfaceKind();
    switch (rawKind) {
    case static_cast<uint32_t>(ZawraSurfaceKind::LinuxDMABuf):
        return ZawraSurfaceKind::LinuxDMABuf;
    case static_cast<uint32_t>(ZawraSurfaceKind::MacOSIOSurface):
        return ZawraSurfaceKind::MacOSIOSurface;
    case static_cast<uint32_t>(ZawraSurfaceKind::WindowsHandle):
        return ZawraSurfaceKind::WindowsHandle;
    case static_cast<uint32_t>(ZawraSurfaceKind::None):
        ZDISPLAY_LOG("WARN", "externalSurfaceKind: ZG_GetExternalSurfaceKind() returned None (0)");
        return ZawraSurfaceKind::None;
    default:
        ZDISPLAY_LOG("WARN", "externalSurfaceKind: ZG_GetExternalSurfaceKind() returned unknown kind=%u", rawKind);
        return ZawraSurfaceKind::None;
    }
}

void* ZawraDisplayBackend::importTextureSurface(void* surfaceHandle, const ZawraGraphicsSurfaceInfo* info) const
{
    if (!surfaceHandle) {
        ZDISPLAY_LOG("ERROR", "importTextureSurface: called with null surfaceHandle");
        return nullptr;
    }

    if (!info) {
        ZDISPLAY_LOG("ERROR", "importTextureSurface: called with null info (surfaceHandle=%p)", surfaceHandle);
        return nullptr;
    }

    if (info->kind == ZawraSurfaceKind::None || info->width == 0 || info->height == 0) {
        ZDISPLAY_LOG("ERROR", "importTextureSurface: invalid surface descriptor (surfaceHandle=%p kind=%u size=%ux%u)", surfaceHandle, static_cast<unsigned>(info->kind), info->width, info->height);
        return nullptr;
    }

    void* texture = ZG_ImportTextureSurface(surfaceHandle, info);
    if (!texture)
        ZDISPLAY_LOG("ERROR", "importTextureSurface: ZG_ImportTextureSurface(surfaceHandle=%p, kind=%u, size=%ux%u) returned null", surfaceHandle, static_cast<unsigned>(info->kind), info->width, info->height);

    return texture;
}

} // namespace WebCore

#endif // OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)
