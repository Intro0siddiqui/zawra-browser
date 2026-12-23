#pragma once

#if OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)

#include "ZawraGraphicsBridge.h"
#include <cstdint>

enum class ZawraWindowBackendKind : uint32_t {
    None = 0,
    Wayland = 1,
    X11 = 2,
    Cocoa = 3,
    Win32 = 4,
    Android = 5,
};

extern "C" {
void* ZG_CreateWindow(uint32_t width, uint32_t height);
void ZG_DestroyWindow(void* window);
void ZG_PollEvents(void* window);
bool ZG_CheckWindowResize(void* window, uint32_t* outWidth, uint32_t* outHeight);
bool ZG_ShouldClose(void* window);
void ZG_Flush(void* window);
uint32_t ZG_GetWindowBackendKind(void* window);
void* ZG_GetNativeDisplayHandle(void* window);
void* ZG_GetNativeSurfaceHandle(void* window);
}

namespace WebCore {

using ZawraWindowBackendKind = ::ZawraWindowBackendKind;

class ZawraDisplayBackend {
public:
    ZawraDisplayBackend() = default;
    ~ZawraDisplayBackend();

    ZawraDisplayBackend(const ZawraDisplayBackend&) = delete;
    ZawraDisplayBackend& operator=(const ZawraDisplayBackend&) = delete;
    ZawraDisplayBackend(ZawraDisplayBackend&& other) noexcept;
    ZawraDisplayBackend& operator=(ZawraDisplayBackend&& other) noexcept;

    bool createWindow(uint32_t width, uint32_t height);
    void destroy();
    void pollEvents();
    bool checkResize(uint32_t& outWidth, uint32_t& outHeight);
    bool shouldClose() const;
    void flush();

    ZawraWindowBackendKind backendKind() const;
    void* nativeDisplayHandle() const;
    void* nativeSurfaceHandle() const;

    ZawraSurfaceKind externalSurfaceKind() const;
    void* importTextureSurface(void* surfaceHandle, const ZawraGraphicsSurfaceInfo* info) const;

    bool isOpen() const { return m_windowHandle != nullptr; }
    uint32_t width() const { return m_width; }
    uint32_t height() const { return m_height; }

private:
    void* m_windowHandle { nullptr };
    uint32_t m_width { 0 };
    uint32_t m_height { 0 };
};

} // namespace WebCore

#endif // OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)
