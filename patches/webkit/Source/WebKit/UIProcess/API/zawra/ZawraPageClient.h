#pragma once

#ifndef ZAWRA_PAGE_CLIENT_H
#define ZAWRA_PAGE_CLIENT_H

/*
 * Zawra Browser — Headless / Offscreen WebKit::PageClient Implementation
 *
 * Backs a WebKit::WebPageProxy created via ZawraPageAPI without WPEPlatform,
 * providing minimal viewport/activity state management, DrawingAreaProxy
 * creation, and validated frame delivery (SHM and DMA-BUF) to the flat C-ABI
 * on_frame_ready callback.
 *
 * Pure C++17 + WTF/WebKit internals only; zero GLib/GObject dependencies.
 */

#include "ZawraPageAPI.h"

#include "DrawingAreaProxy.h"
#if USE(COORDINATED_GRAPHICS)
#include "DrawingAreaProxyCoordinatedGraphics.h"
#endif
#include "LayerTreeContext.h"
#include "NativeWebKeyboardEvent.h"
#include "NativeWebWheelEvent.h"
#include "PageClient.h"
#include "PageLoadState.h"
#include "WebColorPicker.h"
#include "WebContextMenuProxy.h"
#include "WebDataListSuggestionsDropdown.h"
#include "WebDateTimePicker.h"
#include "WebEditCommandProxy.h"
#include "WebPageProxy.h"
#include "WebPopupMenuProxy.h"
#include "WebProcessProxy.h"
#include "WebsiteDataStore.h"
#include "../../../../WebCore/platform/network/zawra/ZawraStorageBridge.h"
#if USE(WPE_RENDERER) && (OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS))
#include "../../../../WebCore/platform/graphics/zawra/ZawraGraphicsBridge.h"
#endif
#include <WebCore/ActivityState.h>
#include <WebCore/Color.h>
#include <WebCore/Cursor.h>
#include <WebCore/DOMPasteAccess.h>
#include <WebCore/FloatPoint.h>
#include <WebCore/FloatRect.h>
#include <WebCore/FloatSize.h>
#include <WebCore/IntPoint.h>
#include <WebCore/IntRect.h>
#include <WebCore/IntSize.h>
#include <WebCore/Region.h>
#include <WebCore/SystemSettings.h>
#include <WebCore/UserInterfaceLayoutDirection.h>
#include <wtf/CompletionHandler.h>
#include <wtf/OptionSet.h>
#include <wtf/Ref.h>
#include <wtf/RefPtr.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/Vector.h>
#include <wtf/text/WTFString.h>
#if USE(WPE_RENDERER)
#include <wtf/unix/UnixFileDescriptor.h>
#endif

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <unistd.h>
#include <cstdlib>
#include <limits>
#include <memory>
#include <optional>
#include <span>
#include <utility>

#if USE(LIBWPE)
struct wpe_view_backend;
#endif
#if ENABLE(WPE_PLATFORM)
typedef struct _WPEView WPEView;
#endif
#if USE(ATK)
typedef struct _AtkObject AtkObject;
#endif


namespace WebCore {
class SelectionData;
class ShareableBitmap;
enum class DragOperation : uint8_t;
} // namespace WebCore

namespace WebKit {
class ContextMenuContextData;
class UserData;
class ViewSnapshot;
class WebBackForwardListItem;
class WebFullScreenManagerProxyClient;
class WebTouchEvent;
enum class ColorControlSupportsAlpha : bool;
enum class SameDocumentNavigationType : uint8_t;
enum class UndoOrRedo : bool;
struct FrameInfoData;
struct InputMethodState;
struct UserMessage;
} // namespace WebKit

namespace API {
class Navigation;
} // namespace API

#if ENABLE(CONTEXT_MENUS)
class ZawraContextMenuProxy final : public WebKit::WebContextMenuProxy {
    WTF_MAKE_TZONE_ALLOCATED_INLINE(ZawraContextMenuProxy);
public:
    static Ref<ZawraContextMenuProxy> create(
        WebKit::WebPageProxy& page,
        WebKit::FrameInfoData&& frameInfo,
        WebKit::ContextMenuContextData&& context,
        const WebKit::UserData& userData,
        ZawraPageHandle* handle,
        const ZawraPageCallbacks* callbacks)
    {
        return adoptRef(*new ZawraContextMenuProxy(page, WTF::move(frameInfo), WTF::move(context), userData, handle, callbacks));
    }

    ~ZawraContextMenuProxy() override = default;

    void show() override
    {
        if (m_handle && m_callbacks && m_callbacks->on_context_menu) {
            ZawraContextMenuInfo info { };
            m_callbacks->on_context_menu(m_handle, &info, m_callbacks->user_data);
            return;
        }
        std::fprintf(stderr,
            "[ZAWRA-PAGE-CLIENT] ZawraContextMenuProxy::show: no on_context_menu callback registered (handle=%p)\n",
            static_cast<void*>(m_handle));
    }

    void showContextMenuWithItems(Vector<Ref<WebKit::WebContextMenuItem>>&&) override
    {
        show();
    }

private:
    ZawraContextMenuProxy(
        WebKit::WebPageProxy& page,
        WebKit::FrameInfoData&& frameInfo,
        WebKit::ContextMenuContextData&& context,
        const WebKit::UserData& userData,
        ZawraPageHandle* handle,
        const ZawraPageCallbacks* callbacks)
        : WebKit::WebContextMenuProxy(page, WTF::move(frameInfo), WTF::move(context), userData)
        , m_handle(handle)
        , m_callbacks(callbacks)
    {
    }

    ZawraPageHandle* m_handle { nullptr };
    const ZawraPageCallbacks* m_callbacks { nullptr };
};
#endif

#if ENABLE(FULLSCREEN_API)
#include "WebFullScreenManagerProxy.h"
#endif

class ZawraPageClient final
    : public WebKit::PageClient
#if ENABLE(FULLSCREEN_API)
    , public WebKit::WebFullScreenManagerProxyClient
#endif
{
    WTF_MAKE_TZONE_ALLOCATED_INLINE(ZawraPageClient);
public:
    explicit ZawraPageClient(ZawraPageHandle* handle, const ZawraPageCallbacks* callbacks = nullptr)
        : m_handle(handle)
        , m_callbacks(callbacks)
    {
    }

    ~ZawraPageClient() override
    {
        flushPresentationUpdateCallbacks();
    }

    void attachPage(WebKit::WebPageProxy* page)
    {
        m_page = page;
        if (m_page && m_pendingWebProcessProxy) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] attachPage: resolving deferred WebProcessProxy=%p for page=%p\n",
                static_cast<void*>(m_pendingWebProcessProxy.get()),
                static_cast<void*>(m_page));
            m_pendingWebProcessProxy = nullptr;
        }
    }
    void setCallbacks(const ZawraPageCallbacks* callbacks) { m_callbacks = callbacks; }

    /* ========================================================================
     * Viewport, Visibility & Positioning State
     * ======================================================================== */

    void setSize(uint32_t width, uint32_t height)
    {
        m_size = WebCore::IntSize(static_cast<int>(width), static_cast<int>(height));
    }

    void setVisible(bool visible) { m_visible = visible; }
    void setFocused(bool focused) { m_focused = focused; }
    void setDarkMode(bool enabled) { m_darkMode = enabled; }

    void setScaleFactor(double scaleFactor)
    {
        if (scaleFactor <= 0.0) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] setScaleFactor: invalid scaleFactor=%f; ignoring\n",
                scaleFactor);
            return;
        }
        m_scaleFactor = scaleFactor;
    }

    void setPosition(int32_t x, int32_t y)
    {
        m_subsurfaceX = x;
        m_subsurfaceY = y;
    }

    bool isVisible() const { return m_visible; }
    bool isFocused() const { return m_focused; }
    double scaleFactor() const { return m_scaleFactor; }
    int32_t subsurfaceX() const { return m_subsurfaceX; }
    int32_t subsurfaceY() const { return m_subsurfaceY; }

    /* ========================================================================
     * Frame Delivery (on_frame_ready C-ABI bridge)
     * ======================================================================== */

    bool deliverFrame(const ZawraFrameReadyInfo& frame)
    {
        if (frame.width == 0 || frame.height == 0 || frame.stride == 0) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverFrame: invalid dimensions width=%u height=%u stride=%u\n",
                frame.width, frame.height, frame.stride);
            return false;
        }

        const bool hasDmaBuf = frame.dmabuf_fd >= 0;
        const bool hasShm = frame.shm_pixels != nullptr && frame.shm_len > 0;
        if (!hasDmaBuf && !hasShm) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverFrame: neither dmabuf_fd (%d) nor shm buffer (%p, len=%zu) is valid for %ux%u (stride=%u)\n",
                frame.dmabuf_fd,
                static_cast<const void*>(frame.shm_pixels),
                frame.shm_len,
                frame.width,
                frame.height,
                frame.stride);
            return false;
        }

        if (!hasDmaBuf && hasShm) {
            const size_t minRequired = checkedRowTotal(frame.stride, frame.height);
            if (minRequired == 0 || frame.shm_len < minRequired) {
                std::fprintf(stderr,
                    "[ZAWRA-PAGE-CLIENT] deliverFrame: shm buffer too small (len=%zu required>=%zu for %ux%u stride=%u)\n",
                    frame.shm_len,
                    minRequired,
                    frame.width,
                    frame.height,
                    frame.stride);
                return false;
            }
        }

        if (!m_handle || !m_callbacks || !m_callbacks->on_frame_ready) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverFrame: dropping %ux%u frame (handle=%p callbacks=%p on_frame_ready=%d)\n",
                frame.width,
                frame.height,
                static_cast<const void*>(m_handle),
                static_cast<const void*>(m_callbacks),
                (m_callbacks && m_callbacks->on_frame_ready) ? 1 : 0);
            return false;
        }

        m_callbacks->on_frame_ready(m_handle, &frame, m_callbacks->user_data);
        return true;
    }

    // TODO(frame-producer): Wire software/SHM frame production from WebKit's
    // AcceleratedBackingStore / DrawingAreaProxyCoordinatedGraphics commit hook
    // (on didUpdate/frameComplete in AcceleratedBackingStoreSHM or coordinated
    // graphics scene commit) into deliverShmFrame().
    bool deliverShmFrame(
        uint32_t width,
        uint32_t height,
        uint32_t stride,
        uint32_t format,
        const uint8_t* pixels,
        size_t len)
    {
        if (width == 0 || height == 0 || stride == 0 || !pixels) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverShmFrame: invalid arguments width=%u height=%u stride=%u pixels=%p len=%zu\n",
                width, height, stride, static_cast<const void*>(pixels), len);
            return false;
        }

        const size_t minRequired = checkedRowTotal(stride, height);
        if (minRequired == 0 || len < minRequired) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverShmFrame: buffer too small (len=%zu required>=%zu for %ux%u stride=%u)\n",
                len, minRequired, width, height, stride);
            return false;
        }

        ZawraFrameReadyInfo info { };
        info.width = width;
        info.height = height;
        info.stride = stride;
        info.format = format;
        info.dmabuf_fd = -1;
        info.modifier = 0;
        info.shm_pixels = pixels;
        info.shm_len = len;
        return deliverFrame(info);
    }

    // TODO(frame-producer): Wire DMA-BUF frame production from WebKit's
    // AcceleratedBackingStore / DrawingAreaProxyCoordinatedGraphics buffer
    // export hook (AcceleratedBackingStoreDMABuf::didUpdate /
    // LayerTreeHost::flushLayers -> compositor DMA-BUF export) into
    // deliverDmaBufFrame().
    bool deliverDmaBufFrame(
        uint32_t width,
        uint32_t height,
        uint32_t stride,
        uint32_t format,
        int32_t dmabufFd,
        uint64_t modifier)
    {
        if (width == 0 || height == 0 || stride == 0 || dmabufFd < 0) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverDmaBufFrame: invalid arguments width=%u height=%u stride=%u dmabuf_fd=%d\n",
                width, height, stride, dmabufFd);
            return false;
        }

        ZawraFrameReadyInfo info { };
        info.width = width;
        info.height = height;
        info.stride = stride;
        info.format = format;
        info.dmabuf_fd = dmabufFd;
        info.modifier = modifier;
        info.shm_pixels = nullptr;
        info.shm_len = 0;
        return deliverFrame(info);
    }

    bool hasZawraFrameSink() const override { return true; }

    bool deliverZawraDmaBufFrame(
        uint32_t width,
        uint32_t height,
        uint32_t stride,
        uint32_t format,
        int32_t dmabufFd,
        uint64_t modifier) override
    {
        const bool delivered = deliverDmaBufFrame(width, height, stride, format, dmabufFd, modifier);
        if (delivered)
            flushPresentationUpdateCallbacks();
        return delivered;
    }

    static void closeUniquePlaneFds(const int32_t fds[4], uint32_t planeCount)
    {
        const uint32_t count = planeCount > 4 ? 4 : planeCount;
        for (uint32_t i = 0; i < count; ++i) {
            if (fds[i] < 0)
                continue;
            bool seen = false;
            for (uint32_t j = 0; j < i; ++j) {
                if (fds[j] == fds[i]) {
                    seen = true;
                    break;
                }
            }
            if (!seen)
                ::close(fds[i]);
        }
    }

    bool deliverDmaBufMultiPlaneFrame(
        uint32_t width,
        uint32_t height,
        uint32_t drmFormat,
        uint32_t planeCount,
        uint64_t drmModifier,
        uint32_t colorModel,
        uint32_t colorRange,
        const int32_t fds[4],
        const uint32_t offsets[4],
        const uint32_t strides[4],
        float destX,
        float destY,
        float destW,
        float destH)
    {
        if (!std::isfinite(destX) || !std::isfinite(destY) || !std::isfinite(destW) || !std::isfinite(destH) || destW < 0.0f || destH < 0.0f) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverDmaBufMultiPlaneFrame: invalid dest rect (%.2f, %.2f %.2fx%.2f)\n",
                destX, destY, destW, destH);
            closeUniquePlaneFds(fds, planeCount);
            return false;
        }
        if (width == 0 || height == 0 || planeCount == 0 || planeCount > 4) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverDmaBufMultiPlaneFrame: invalid arguments %ux%u planes=%u\n",
                width, height, planeCount);
            closeUniquePlaneFds(fds, planeCount);
            return false;
        }
        for (uint32_t i = 0; i < planeCount; ++i) {
            if (fds[i] < 0 || strides[i] == 0) {
                std::fprintf(stderr,
                    "[ZAWRA-PAGE-CLIENT] deliverDmaBufMultiPlaneFrame: invalid plane[%u] fd=%d stride=%u\n",
                    i, fds[i], strides[i]);
                closeUniquePlaneFds(fds, planeCount);
                return false;
            }
        }
        if (!m_handle || !m_callbacks || !m_callbacks->on_multiplane_frame_ready) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverDmaBufMultiPlaneFrame: dropping %ux%u multi-plane frame (no callback)\n",
                width, height);
            closeUniquePlaneFds(fds, planeCount);
            return false;
        }

        ZawraDmaBufMultiPlaneInfo info { };
        info.width = width;
        info.height = height;
        info.drm_format = drmFormat;
        info.plane_count = planeCount;
        info.drm_modifier = drmModifier;
        info.color_model = colorModel;
        info.color_range = colorRange;
        for (uint32_t i = 0; i < 4; ++i) {
            info.planes[i].fd = i < planeCount ? fds[i] : -1;
            info.planes[i].offset = i < planeCount ? offsets[i] : 0;
            info.planes[i].stride = i < planeCount ? strides[i] : 0;
            info.planes[i]._pad = 0;
        }
        info.dest_x = destX;
        info.dest_y = destY;
        info.dest_w = destW;
        info.dest_h = destH;
        m_callbacks->on_multiplane_frame_ready(m_handle, &info, m_callbacks->user_data);
        return true;
    }

    bool deliverZawraDmaBufMultiPlaneFrame(
        uint32_t width,
        uint32_t height,
        uint32_t drmFormat,
        uint32_t planeCount,
        uint64_t drmModifier,
        uint32_t colorModel,
        uint32_t colorRange,
        const int32_t fds[4],
        const uint32_t offsets[4],
        const uint32_t strides[4],
        float destX,
        float destY,
        float destW,
        float destH) override
    {
        const bool delivered = deliverDmaBufMultiPlaneFrame(
            width, height, drmFormat, planeCount, drmModifier, colorModel, colorRange, fds, offsets, strides,
            destX, destY, destW, destH);
        if (delivered)
            flushPresentationUpdateCallbacks();
        return delivered;
    }

    bool deliverZawraShmFrame(
        uint32_t width,
        uint32_t height,
        uint32_t stride,
        uint32_t format,
        const uint8_t* pixels,
        size_t len) override
    {
        const bool delivered = deliverShmFrame(width, height, stride, format, pixels, len);
        if (delivered)
            flushPresentationUpdateCallbacks();
        return delivered;
    }

    /* ========================================================================
     * Core WebKit::PageClient Overrides
     * ======================================================================== */

#if ENABLE(DRAG_SUPPORT)
    void startDrag(WebCore::SelectionData&&, OptionSet<WebCore::DragOperation>, RefPtr<WebCore::ShareableBitmap>&&, WebCore::IntPoint&&) override { }
#endif

#if USE(LIBWPE)
    struct wpe_view_backend* viewBackend() override { return nullptr; }
#endif

#if ENABLE(WPE_PLATFORM)
    WPEView* wpeView() const { return nullptr; }
#endif

#if USE(WPE_RENDERER)
    UnixFileDescriptor hostFileDescriptor() override
    {
#if OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)
        auto size = viewSize();
        if (!WebCore::ZawraGraphicsBridge::singleton().initialize(nullptr, size.width(), size.height())) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] hostFileDescriptor: ZawraGraphicsBridge::initialize failed (size=%dx%d handle=%p)\n",
                size.width(), size.height(), static_cast<void*>(m_handle));
            return { };
        }
        int fd = WebCore::ZawraGraphicsBridge::singleton().exportCompositorFD();
        if (fd < 0) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] hostFileDescriptor: failed to get a valid compositor FD (fd=%d size=%dx%d handle=%p)\n",
                fd, size.width(), size.height(), static_cast<void*>(m_handle));
            return { };
        }
        return UnixFileDescriptor { fd, UnixFileDescriptor::Adopt };
#else
        return { };
#endif
    }
#endif

    Ref<WebKit::DrawingAreaProxy> createDrawingAreaProxy(WebKit::WebProcessProxy& webProcessProxy) override
    {
#if USE(COORDINATED_GRAPHICS)
        if (!m_page) {
            m_pendingWebProcessProxy = &webProcessProxy;
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] createDrawingAreaProxy: m_page is not yet attached; deferring WebProcessProxy=%p until attachPage() (handle=%p)\n",
                static_cast<void*>(&webProcessProxy),
                static_cast<void*>(m_handle));
            std::abort();
        }
        m_pendingWebProcessProxy = nullptr;
        return WebKit::DrawingAreaProxyCoordinatedGraphics::create(*m_page, webProcessProxy);
#else
        UNUSED_PARAM(webProcessProxy);
        std::fprintf(stderr,
            "[ZAWRA-PAGE-CLIENT] createDrawingAreaProxy: USE(COORDINATED_GRAPHICS) is disabled (handle=%p)\n",
            static_cast<void*>(m_handle));
        std::abort();
#endif
    }

    void setViewNeedsDisplay(const WebCore::Region&) override { }
    void requestScroll(const WebCore::FloatPoint&, const WebCore::IntPoint&, WebCore::ScrollIsAnimated, WebCore::InterruptScrollAnimation) override { }
    WebCore::FloatPoint viewScrollPosition() override { return { }; }

    WebCore::IntSize viewSize() override { return m_size; }

    bool isViewWindowActive() override { return m_visible && m_focused; }
    bool isViewFocused() override { return m_focused; }
    bool isActiveViewVisible() override { return m_visible; }
    bool isViewInWindow() override { return m_visible; }

    void processDidExit() override
    {
        std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] processDidExit (handle=%p)\n", static_cast<void*>(m_handle));
        m_layerTreeContextID = 0;
        if (!m_presentationUpdateCallbacks.isEmpty()) {
            std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] processDidExit: flushing %zu pending presentation callback(s) (handle=%p)\n",
                m_presentationUpdateCallbacks.size(), static_cast<void*>(m_handle));
        }
        flushPresentationUpdateCallbacks();
    }

    void didRelaunchProcess() override
    {
        std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] didRelaunchProcess (handle=%p size=%dx%d visible=%d focused=%d)\n",
            static_cast<void*>(m_handle), m_size.width(), m_size.height(), m_visible ? 1 : 0, m_focused ? 1 : 0);
        if (!m_page)
            return;
        if (!m_size.isEmpty()) {
            if (auto* drawingArea = m_page->drawingArea())
                drawingArea->setSize(m_size);
        }
        OptionSet<WebCore::ActivityState> state;
        if (m_visible) {
            state.add(WebCore::ActivityState::IsVisible);
            state.add(WebCore::ActivityState::IsInWindow);
        }
        if (m_focused) {
            state.add(WebCore::ActivityState::IsFocused);
            state.add(WebCore::ActivityState::WindowIsActive);
        }
        m_page->activityStateDidChange(state);
    }
    void pageClosed() override
    {
        if (!m_presentationUpdateCallbacks.isEmpty()) {
            std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] pageClosed: flushing %zu pending presentation callback(s) (handle=%p)\n",
                m_presentationUpdateCallbacks.size(), static_cast<void*>(m_handle));
        }
        flushPresentationUpdateCallbacks();
        m_page = nullptr;
    }
    void preferencesDidChange() override { }
    void toolTipChanged(const WTF::String&, const WTF::String&) override { }
    void didCommitLoadForMainFrame(const WTF::String&, bool) override
    {
        if (!m_page || !m_page->websiteDataStore().isPersistent())
            return;

        WTF::String urlString = m_page->currentURL();
        if (!urlString.isEmpty() && !urlString.startsWith("about:"_s)) {
            URL pageURL({ }, urlString);
            WTF::String title = m_page->pageLoadState().title();
            WebCore::ZSB::recordHistory(pageURL, title);
        }
    }
    void didChangeContentSize(const WebCore::IntSize&) override { }
    void setCursor(const WebCore::Cursor&) override { }
    void setCursorHiddenUntilMouseMoves(bool) override { }

    void registerEditCommand(Ref<WebKit::WebEditCommandProxy>&&, WebKit::UndoOrRedo) override { }
    void clearAllEditCommands() override { }
    bool canUndoRedo(WebKit::UndoOrRedo) override { return false; }
    void executeUndoRedo(WebKit::UndoOrRedo) override { }

    WebCore::FloatRect convertToDeviceSpace(const WebCore::FloatRect& rect) override { return rect; }
    WebCore::FloatRect convertToUserSpace(const WebCore::FloatRect& rect) override { return rect; }
    WebCore::IntPoint screenToRootView(const WebCore::IntPoint& point) override
    {
        return WebCore::IntPoint(point.x() - m_subsurfaceX, point.y() - m_subsurfaceY);
    }
    WebCore::IntPoint rootViewToScreen(const WebCore::IntPoint& point) override
    {
        return WebCore::IntPoint(point.x() + m_subsurfaceX, point.y() + m_subsurfaceY);
    }
    WebCore::IntRect rootViewToScreen(const WebCore::IntRect& rect) override
    {
        auto moved = rect;
        moved.move(m_subsurfaceX, m_subsurfaceY);
        return moved;
    }
    WebCore::IntPoint accessibilityScreenToRootView(const WebCore::IntPoint& point) override { return screenToRootView(point); }
    WebCore::IntRect rootViewToAccessibilityScreen(const WebCore::IntRect& rect) override { return rootViewToScreen(rect); }

    void doneWithKeyEvent(const WebKit::NativeWebKeyboardEvent&, bool) override { }
#if ENABLE(TOUCH_EVENTS)
    void doneWithTouchEvent(const WebKit::WebTouchEvent&, bool) override { }
#endif
    void wheelEventWasNotHandledByWebCore(const WebKit::NativeWebWheelEvent&) override { }

    RefPtr<WebKit::WebPopupMenuProxy> createPopupMenuProxy(WebKit::WebPageProxy&) override { return nullptr; }
#if ENABLE(CONTEXT_MENUS)
    Ref<WebKit::WebContextMenuProxy> createContextMenuProxy(WebKit::WebPageProxy& page, WebKit::FrameInfoData&& frameInfo, WebKit::ContextMenuContextData&& context, const WebKit::UserData& userData) override
    {
        std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] createContextMenuProxy: using ZawraContextMenuProxy (handle=%p)\n", static_cast<void*>(m_handle));
        return ZawraContextMenuProxy::create(page, WTF::move(frameInfo), WTF::move(context), userData, m_handle, m_callbacks);
    }
#endif
    RefPtr<WebKit::WebColorPicker> createColorPicker(WebKit::WebPageProxy&, const WebCore::Color&, const WebCore::IntRect&, WebKit::ColorControlSupportsAlpha, Vector<WebCore::Color>&&, std::optional<WebCore::FrameIdentifier>) override { return nullptr; }
    RefPtr<WebKit::WebDataListSuggestionsDropdown> createDataListSuggestionsDropdown(WebKit::WebPageProxy&) override { return nullptr; }
    RefPtr<WebKit::WebDateTimePicker> createDateTimePicker(WebKit::WebPageProxy&) override { return nullptr; }

    void enterAcceleratedCompositingMode(const WebKit::LayerTreeContext& context) override
    {
        m_layerTreeContextID = context.contextID;
    }

    void exitAcceleratedCompositingMode() override
    {
        m_layerTreeContextID = 0;
    }

    void updateAcceleratedCompositingMode(const WebKit::LayerTreeContext& context) override
    {
        m_layerTreeContextID = context.contextID;
    }

    void didFinishLoadingDataForCustomContentProvider(const WTF::String&, std::span<const uint8_t>) override { }

    void navigationGestureDidBegin() override { }
    void navigationGestureWillEnd(bool, WebKit::WebBackForwardListItem&) override { }
    void navigationGestureDidEnd(bool, WebKit::WebBackForwardListItem&) override { }
    void navigationGestureDidEnd() override { }
    void willRecordNavigationSnapshot(WebKit::WebBackForwardListItem&) override { }
    void didRemoveNavigationGestureSnapshot() override { }

    void didStartProvisionalLoadForMainFrame() override { }
    void didFirstVisuallyNonEmptyLayoutForMainFrame() override { }
    void didFinishNavigation(API::Navigation*) override { }
    void didFailNavigation(API::Navigation*) override { }
    void didSameDocumentNavigationForMainFrame(WebKit::SameDocumentNavigationType) override { }
    void didChangeBackgroundColor() override { }
    void themeColorDidChange() override { }
    void refView() override { }
    void derefView() override { }
    void didRestoreScrollPosition() override { }
    void pageScaleFactorDidChange() override { }

    WebCore::UserInterfaceLayoutDirection userInterfaceLayoutDirection() override
    {
        return WebCore::UserInterfaceLayoutDirection::LTR;
    }

#if ENABLE(FULLSCREEN_API)
    WebKit::WebFullScreenManagerProxyClient& fullScreenManagerProxyClient() override
    {
        if (m_fullscreenClientForTesting)
            return *m_fullscreenClientForTesting;
        return *this;
    }

    void setFullScreenClientForTesting(std::unique_ptr<WebKit::WebFullScreenManagerProxyClient>&& client) override
    {
        m_fullscreenClientForTesting = WTF::move(client);
    }

    void closeFullScreenManager() override { m_isFullScreen = false; }
    bool isFullScreen() override { return m_isFullScreen; }

    void enterFullScreen(WebCore::FloatSize, WTF::CompletionHandler<void(bool)>&& completionHandler) override
    {
        m_isFullScreen = true;
        if (m_handle && m_callbacks && m_callbacks->on_fullscreen_changed)
            m_callbacks->on_fullscreen_changed(m_handle, true, m_callbacks->user_data);
        if (completionHandler)
            completionHandler(true);
    }

    void exitFullScreen(WTF::CompletionHandler<void()>&& completionHandler) override
    {
        m_isFullScreen = false;
        if (m_handle && m_callbacks && m_callbacks->on_fullscreen_changed)
            m_callbacks->on_fullscreen_changed(m_handle, false, m_callbacks->user_data);
        if (completionHandler)
            completionHandler();
    }

    void beganEnterFullScreen(const WebCore::IntRect&, const WebCore::IntRect&, WTF::CompletionHandler<void(bool)>&& completionHandler) override
    {
        if (completionHandler)
            completionHandler(true);
    }

    void beganExitFullScreen(const WebCore::IntRect&, const WebCore::IntRect&, WTF::CompletionHandler<void()>&& completionHandler) override
    {
        if (completionHandler)
            completionHandler();
    }
#endif

    void requestDOMPasteAccess(
        WebCore::DOMPasteAccessCategory,
        WebCore::DOMPasteRequiresInteraction,
        WebCore::FrameIdentifier,
        const WebCore::IntRect&,
        const WTF::String&,
        WTF::CompletionHandler<void(WebCore::DOMPasteAccessResponse)>&& completionHandler) override
    {
        completionHandler(WebCore::DOMPasteAccessResponse::DeniedForGesture);
    }

#if USE(ATK)
    AtkObject* accessible() { return nullptr; }
#endif

    bool effectiveAppearanceIsDark() const override
    {
        if (m_darkMode.has_value())
            return *m_darkMode;
        return WebCore::SystemSettings::singleton().darkMode().value_or(false);
    }
    void didChangeWebPageID() const override { }
    void sendMessageToWebView(WebKit::UserMessage&&, WTF::CompletionHandler<void(WebKit::UserMessage&&)>&&) { }
    void setInputMethodState(std::optional<WebKit::InputMethodState>&&) { }
    void selectionDidChange() override { }
    void isPlayingAudioWillChange() override { }
    void isPlayingAudioDidChange() override { }
    WebKit::WebKitWebResourceLoadManager* webResourceLoadManager() override { return nullptr; }
    void callAfterNextPresentationUpdate(WTF::CompletionHandler<void()>&& callback)
    {
        if (!callback)
            return;
        if (!hasZawraFrameSink() || !m_handle || !m_callbacks || !m_callbacks->on_frame_ready) {
            callback();
            return;
        }
        m_presentationUpdateCallbacks.append(WTF::move(callback));
    }
    RefPtr<WebKit::ViewSnapshot> takeViewSnapshot(std::optional<WebCore::IntRect>&&) override { return nullptr; }

private:
    void flushPresentationUpdateCallbacks()
    {
        auto callbacks = std::exchange(m_presentationUpdateCallbacks, { });
        for (auto& callback : callbacks) {
            if (callback)
                callback();
        }
    }

    static size_t checkedRowTotal(uint32_t stride, uint32_t height)
    {
        const size_t s = static_cast<size_t>(stride);
        const size_t h = static_cast<size_t>(height);
        if (s == 0 || h == 0 || s > std::numeric_limits<size_t>::max() / h)
            return 0;
        return s * h;
    }

    ZawraPageHandle* m_handle { nullptr };
    const ZawraPageCallbacks* m_callbacks { nullptr };
    WebKit::WebPageProxy* m_page { nullptr };
    RefPtr<WebKit::WebProcessProxy> m_pendingWebProcessProxy;
#if ENABLE(FULLSCREEN_API)
    std::unique_ptr<WebKit::WebFullScreenManagerProxyClient> m_fullscreenClientForTesting;
    bool m_isFullScreen { false };
#endif
    Vector<WTF::CompletionHandler<void()>> m_presentationUpdateCallbacks;
    WebCore::IntSize m_size;
    bool m_visible { true };
    bool m_focused { false };
    std::optional<bool> m_darkMode;
    double m_scaleFactor { 1.0 };
    int32_t m_subsurfaceX { 0 };
    int32_t m_subsurfaceY { 0 };
    uint64_t m_layerTreeContextID { 0 };
};

#endif /* ZAWRA_PAGE_CLIENT_H */
