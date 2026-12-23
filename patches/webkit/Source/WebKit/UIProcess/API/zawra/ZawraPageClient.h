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
#include "WebColorPicker.h"
#include "WebContextMenuProxy.h"
#include "WebDataListSuggestionsDropdown.h"
#include "WebDateTimePicker.h"
#include "WebEditCommandProxy.h"
#include "WebPageProxy.h"
#include "WebPopupMenuProxy.h"
#include "WebProcessProxy.h"
#include <WebCore/Cursor.h>
#include <WebCore/DOMPasteAccess.h>
#include <WebCore/FloatPoint.h>
#include <WebCore/FloatRect.h>
#include <WebCore/IntPoint.h>
#include <WebCore/IntRect.h>
#include <WebCore/IntSize.h>
#include <WebCore/Region.h>
#include <WebCore/UserInterfaceLayoutDirection.h>
#include <wtf/CompletionHandler.h>
#include <wtf/Ref.h>
#include <wtf/RefPtr.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/text/WTFString.h>

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <optional>
#include <span>

namespace WebKit {
class DownloadProxy;
class ViewSnapshot;
class WebBackForwardListItem;
struct InputMethodState;
struct UserMessage;
} // namespace WebKit

namespace API {
class Navigation;
} // namespace API

class ZawraPageClient final : public WebKit::PageClient {
    WTF_MAKE_TZONE_ALLOCATED_INLINE(ZawraPageClient);
public:
    explicit ZawraPageClient(ZawraPageHandle* handle, const ZawraPageCallbacks* callbacks = nullptr)
        : m_handle(handle)
        , m_callbacks(callbacks)
    {
    }

    ~ZawraPageClient() override = default;

    void attachPage(WebKit::WebPageProxy* page) { m_page = page; }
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

    void deliverFrame(const ZawraFrameReadyInfo& frame)
    {
        if (frame.width == 0 || frame.height == 0 || frame.stride == 0) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverFrame: invalid dimensions width=%u height=%u stride=%u\n",
                frame.width, frame.height, frame.stride);
            return;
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
            return;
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
                return;
            }
        }

        if (!m_handle || !m_callbacks || !m_callbacks->on_frame_ready)
            return;

        m_callbacks->on_frame_ready(m_handle, &frame, m_callbacks->user_data);
    }

    void deliverShmFrame(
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
            return;
        }

        const size_t minRequired = checkedRowTotal(stride, height);
        if (minRequired == 0 || len < minRequired) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] deliverShmFrame: buffer too small (len=%zu required>=%zu for %ux%u stride=%u)\n",
                len, minRequired, width, height, stride);
            return;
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
        deliverFrame(info);
    }

    void deliverDmaBufFrame(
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
            return;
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
        deliverFrame(info);
    }

    /* ========================================================================
     * Core WebKit::PageClient Overrides
     * ======================================================================== */

    Ref<WebKit::DrawingAreaProxy> createDrawingAreaProxy(WebKit::WebProcessProxy& webProcessProxy) override
    {
#if USE(COORDINATED_GRAPHICS)
        if (!m_page) {
            std::fprintf(stderr,
                "[ZAWRA-PAGE-CLIENT] createDrawingAreaProxy: m_page is null before DrawingAreaProxyCoordinatedGraphics::create\n");
            RELEASE_ASSERT_NOT_REACHED();
        }
        return WebKit::DrawingAreaProxyCoordinatedGraphics::create(*m_page, webProcessProxy);
#else
        UNUSED_PARAM(webProcessProxy);
        std::fprintf(stderr,
            "[ZAWRA-PAGE-CLIENT] createDrawingAreaProxy: USE(COORDINATED_GRAPHICS) is disabled\n");
        RELEASE_ASSERT_NOT_REACHED();
#endif
    }

    void setViewNeedsDisplay(const WebCore::Region&) override { }
    void requestScroll(const WebCore::FloatPoint&, const WebCore::IntPoint&, WebCore::ScrollIsAnimated, WebCore::InterruptScrollAnimation) override { }
    WebCore::FloatPoint viewScrollPosition() override { return { }; }

    WebCore::IntSize viewSize() override { return m_size; }

    bool isViewWindowActive() override { return m_visible && m_focused; }
    bool isViewFocused() override { return m_focused; }
    bool isViewVisible() { return m_visible; }
    bool isActiveViewVisible() override { return m_visible; }
    bool isViewInWindow() override { return m_visible; }

    void processDidExit() override
    {
        std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] processDidExit (handle=%p)\n", static_cast<void*>(m_handle));
    }

    void didRelaunchProcess() override { }
    void pageClosed() override { m_page = nullptr; }
    void preferencesDidChange() override { }
    void toolTipChanged(const WTF::String&, const WTF::String&) override { }
    void didCommitLoadForMainFrame(const WTF::String&, bool) override { }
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
    void wheelEventWasNotHandledByWebCore(const WebKit::NativeWebWheelEvent&) override { }

    void handleDownloadRequest(WebKit::DownloadProxy&) { }

    RefPtr<WebKit::WebPopupMenuProxy> createPopupMenuProxy(WebKit::WebPageProxy&) override { return nullptr; }
#if ENABLE(CONTEXT_MENUS)
    Ref<WebKit::WebContextMenuProxy> createContextMenuProxy(WebKit::WebPageProxy&, WebKit::FrameInfoData&&, WebKit::ContextMenuContextData&&, const WebKit::UserData&) override
    {
        std::fprintf(stderr, "[ZAWRA-PAGE-CLIENT] createContextMenuProxy: context menus handled via C-ABI callbacks\n");
        RELEASE_ASSERT_NOT_REACHED();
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

    bool effectiveAppearanceIsDark() const override { return false; }
    void didChangeWebPageID() const override { }
    void sendMessageToWebView(WebKit::UserMessage&&, WTF::CompletionHandler<void(WebKit::UserMessage&&)>&&) override { }
    void setInputMethodState(std::optional<WebKit::InputMethodState>&&) override { }
    void selectionDidChange() override { }
    void callAfterNextPresentationUpdate(WTF::CompletionHandler<void()>&& callback) override
    {
        if (callback)
            callback();
    }
    RefPtr<WebKit::ViewSnapshot> takeViewSnapshot(std::optional<WebCore::IntRect>&&) override { return nullptr; }

private:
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
    WebCore::IntSize m_size;
    bool m_visible { true };
    bool m_focused { false };
    double m_scaleFactor { 1.0 };
    int32_t m_subsurfaceX { 0 };
    int32_t m_subsurfaceY { 0 };
    uint64_t m_layerTreeContextID { 0 };
};

#endif /* ZAWRA_PAGE_CLIENT_H */
