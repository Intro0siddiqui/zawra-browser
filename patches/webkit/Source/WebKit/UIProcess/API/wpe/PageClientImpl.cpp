/*
 * Copyright (C) 2014 Igalia S.L.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. AND ITS CONTRIBUTORS ``AS IS''
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
 * THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"
#include "PageClientImpl.h"

#include "APIViewClient.h"
#include "DrawingAreaProxyCoordinatedGraphics.h"
#include "NativeWebKeyboardEvent.h"
#include "NativeWebMouseEvent.h"
#include "NativeWebTouchEvent.h"
#include "NativeWebWheelEvent.h"
#include "TouchGestureController.h"
#include "ViewSnapshotStore.h"
#include "WPEWebViewLegacy.h"
#include "WPEWebViewPlatform.h"
#include "WebColorPicker.h"
#include "WebContextMenuProxy.h"
#include "WebContextMenuProxyWPE.h"
#include "WebDataListSuggestionsDropdown.h"
#include "WebDateTimePicker.h"
#include "WebKitPopupMenu.h"
#include "PageLoadState.h"
#include "../../../../WebCore/platform/graphics/zawra/ZawraDisplayBackend.h"
#include "../../../../WebCore/platform/graphics/zawra/ZawraGraphicsBridge.h"
#include "../../../../WebCore/platform/network/zawra/ZawraStorageBridge.h"
#include <WebCore/ActivityState.h>
#include <WebCore/Cursor.h>
#include <WebCore/DOMPasteAccess.h>
#include <WebCore/NotImplemented.h>
#include <WebCore/PasteboardCustomData.h>
#include <WebCore/SharedBuffer.h>
#include <WebCore/SystemSettings.h>
#include <cstdio>
#include <utility>
#include <wtf/TZoneMallocInlines.h>

#if USE(ATK)
#include <atk/atk.h>
#endif

#if ENABLE(WPE_PLATFORM)
#include <wpe/wpe-platform.h>
#endif

#if USE(LIBWPE)
#include <wpe/wpe.h>
#endif

#define ZPAGECLIENT_LOG(level, msg, ...) do { \
    std::fprintf(stderr, "[ZAWRA-PAGECLIENT] [%s] " msg "\n", level, ##__VA_ARGS__); \
    std::fflush(stderr); \
} while (0)

namespace WebKit {

namespace {

struct DisplayQueryState {
    const char* backendName { "none" };
    bool isOpen { false };
    bool isHeadless { true };
    bool hasDisplay { false };
    WebCore::IntSize geometry;
    float deviceScaleFactor { 1.0f };
};

#if OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)
WebCore::ZawraDisplayBackend& zawraDisplayBackend()
{
    static NeverDestroyed<WebCore::ZawraDisplayBackend> backend;
    return backend.get();
}

const char* displayBackendKindName(WebCore::ZawraWindowBackendKind kind)
{
    switch (kind) {
    case WebCore::ZawraWindowBackendKind::None:
        return "none";
    case WebCore::ZawraWindowBackendKind::Wayland:
        return "wayland";
    case WebCore::ZawraWindowBackendKind::X11:
        return "x11";
    case WebCore::ZawraWindowBackendKind::Cocoa:
        return "cocoa";
    case WebCore::ZawraWindowBackendKind::Win32:
        return "win32";
    case WebCore::ZawraWindowBackendKind::Android:
        return "android";
    }
    return "unknown";
}

DisplayQueryState queryZawraDisplayState(const WKWPE::View& view)
{
    DisplayQueryState state;
    auto& backend = zawraDisplayBackend();
    state.isOpen = backend.isOpen();

    if (state.isOpen) {
        auto kind = backend.backendKind();
        state.backendName = displayBackendKindName(kind);
        state.hasDisplay = (backend.nativeDisplayHandle() != nullptr);
        state.isHeadless = (kind == WebCore::ZawraWindowBackendKind::None || !state.hasDisplay);
        if (backend.width() > 0 && backend.height() > 0)
            state.geometry = WebCore::IntSize(static_cast<int>(backend.width()), static_cast<int>(backend.height()));
    }

    if (state.geometry.isEmpty())
        state.geometry = view.size();

    float scale = view.page().deviceScaleFactor();
    if (scale > 0.0f)
        state.deviceScaleFactor = scale;
    else
        ZPAGECLIENT_LOG("WARN", "queryZawraDisplayState: invalid deviceScaleFactor=%f, defaulting to 1.0", scale);

    return state;
}

bool checkDisplayResizeIfOpen(WebCore::IntSize& outSize)
{
    auto& backend = zawraDisplayBackend();
    if (!backend.isOpen())
        return false;

    uint32_t newWidth = 0;
    uint32_t newHeight = 0;
    if (!backend.checkResize(newWidth, newHeight))
        return false;

    outSize = WebCore::IntSize(static_cast<int>(newWidth), static_cast<int>(newHeight));
    return true;
}
#else
DisplayQueryState queryZawraDisplayState(const WKWPE::View& view)
{
    DisplayQueryState state;
    state.geometry = view.size();
    float scale = view.page().deviceScaleFactor();
    if (scale > 0.0f)
        state.deviceScaleFactor = scale;
    return state;
}

bool checkDisplayResizeIfOpen(WebCore::IntSize&)
{
    return false;
}
#endif // OS(LINUX) || OS(MAC_OS_X) || OS(WINDOWS)

bool isHeadlessDisplayActive(const WKWPE::View& view)
{
    return queryZawraDisplayState(view).isHeadless;
}

} // namespace

WTF_MAKE_TZONE_ALLOCATED_IMPL(PageClientImpl);

PageClientImpl::PageClientImpl(WKWPE::View& view)
    : m_view(view)
{
}

PageClientImpl::~PageClientImpl() = default;

#if ENABLE(DRAG_SUPPORT)
void PageClientImpl::startDrag(WebCore::SelectionData&& selection, OptionSet<WebCore::DragOperation> dragOperationMask, RefPtr<WebCore::ShareableBitmap>&&, WebCore::IntPoint&&)
{
    m_view.setDragData(std::move(selection), dragOperationMask);
}
#endif

#if USE(LIBWPE)
struct wpe_view_backend* PageClientImpl::viewBackend()
{
    return m_view.backend();
}
#endif

#if ENABLE(WPE_PLATFORM)
WPEView* PageClientImpl::wpeView() const
{
    return m_view.wpeView();
}
#endif

#if USE(WPE_RENDERER)
UnixFileDescriptor PageClientImpl::hostFileDescriptor()
{
    auto displayState = queryZawraDisplayState(m_view);
    auto size = viewSize();
    if (!WebCore::ZawraGraphicsBridge::singleton().initialize(nullptr, size.width(), size.height())) {
        ZPAGECLIENT_LOG("ERROR", "hostFileDescriptor: ZawraGraphicsBridge::initialize failed (size=%dx%d backend=%s headless=%d)",
            size.width(), size.height(), displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
    int fd = WebCore::ZawraGraphicsBridge::singleton().exportCompositorFD();
    if (fd < 0) {
        ZPAGECLIENT_LOG("FATAL", "hostFileDescriptor failed to get a valid compositor FD (fd=%d size=%dx%d backend=%s headless=%d)",
            fd, size.width(), size.height(), displayState.backendName, displayState.isHeadless ? 1 : 0);
        RELEASE_ASSERT_NOT_REACHED();
    }
    return UnixFileDescriptor { fd, UnixFileDescriptor::Adopt };
}
#endif

Ref<DrawingAreaProxy> PageClientImpl::createDrawingAreaProxy(WebProcessProxy& webProcessProxy)
{
    return DrawingAreaProxyCoordinatedGraphics::create(m_view.page(), webProcessProxy);
}

void PageClientImpl::setViewNeedsDisplay(const WebCore::Region&)
{
}

void PageClientImpl::requestScroll(const WebCore::FloatPoint&, const WebCore::IntPoint&, WebCore::ScrollIsAnimated, WebCore::InterruptScrollAnimation)
{
}

WebCore::FloatPoint PageClientImpl::viewScrollPosition()
{
    return { };
}

WebCore::IntSize PageClientImpl::viewSize()
{
    WebCore::IntSize resized;
    if (checkDisplayResizeIfOpen(resized) && !resized.isEmpty())
        return resized;

    auto size = m_view.size();
    if (!size.isEmpty())
        return size;

    auto displayState = queryZawraDisplayState(m_view);
    if (!displayState.geometry.isEmpty()) {
        ZPAGECLIENT_LOG("INFO", "viewSize: using ZawraDisplayBackend geometry %dx%d (backend=%s headless=%d)",
            displayState.geometry.width(), displayState.geometry.height(), displayState.backendName, displayState.isHeadless ? 1 : 0);
        return displayState.geometry;
    }

    ZPAGECLIENT_LOG("WARN", "viewSize: empty view size (0x0) (backend=%s headless=%d hasDisplay=%d)",
        displayState.backendName, displayState.isHeadless ? 1 : 0, displayState.hasDisplay ? 1 : 0);
    return size;
}

bool PageClientImpl::isViewWindowActive()
{
    return m_view.viewState().contains(WebCore::ActivityState::WindowIsActive);
}

bool PageClientImpl::isViewFocused()
{
    return m_view.viewState().contains(WebCore::ActivityState::IsFocused);
}

bool PageClientImpl::isActiveViewVisible()
{
    return m_view.viewState().contains(WebCore::ActivityState::IsVisible);
}

bool PageClientImpl::isViewInWindow()
{
    return m_view.viewState().contains(WebCore::ActivityState::IsInWindow);
}

void PageClientImpl::processDidExit()
{
}

void PageClientImpl::didRelaunchProcess()
{
}

void PageClientImpl::pageClosed()
{
}

void PageClientImpl::preferencesDidChange()
{
}

void PageClientImpl::toolTipChanged(const String&, const String&)
{
}

void PageClientImpl::didCommitLoadForMainFrame(const String& mimeType, bool frameHasCustomContentProvider)
{
    auto& page = m_view.page();
    String urlString = page.currentURL();
    if (!urlString.isEmpty() && !urlString.startsWith("about:"_s)) {
        URL pageURL({ }, urlString);
        String title = page.pageLoadState().title();
        WebCore::ZSB::recordHistory(pageURL, title);
    }
}

void PageClientImpl::didChangeContentSize(const WebCore::IntSize&)
{
}

void PageClientImpl::setCursor(const WebCore::Cursor& cursor)
{
#if ENABLE(WPE_PLATFORM)
    if (!m_view.wpeView() && !isHeadlessDisplayActive(m_view)) {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "setCursor: null WPEView on non-headless backend=%s", displayState.backendName);
    }
#endif
    m_view.setCursor(cursor);
}

void PageClientImpl::setCursorHiddenUntilMouseMoves(bool hiddenUntilMouseMoves)
{
    if (hiddenUntilMouseMoves)
        setCursor(WebCore::noneCursor());
}

void PageClientImpl::registerEditCommand(Ref<WebEditCommandProxy>&& command, UndoOrRedo undoOrRedo)
{
    m_undoController.registerEditCommand(std::move(command), undoOrRedo);
}

void PageClientImpl::clearAllEditCommands()
{
    m_undoController.clearAllEditCommands();
}

bool PageClientImpl::canUndoRedo(UndoOrRedo undoOrRedo)
{
    return m_undoController.canUndoRedo(undoOrRedo);
}

void PageClientImpl::executeUndoRedo(UndoOrRedo undoOrRedo)
{
    m_undoController.executeUndoRedo(undoOrRedo);
}

WebCore::FloatRect PageClientImpl::convertToDeviceSpace(const WebCore::FloatRect& rect)
{
    return rect;
}

WebCore::FloatRect PageClientImpl::convertToUserSpace(const WebCore::FloatRect& rect)
{
    return rect;
}

WebCore::IntPoint PageClientImpl::screenToRootView(const WebCore::IntPoint& point)
{
    return point;
}

WebCore::IntPoint PageClientImpl::rootViewToScreen(const WebCore::IntPoint& point)
{
    return point;
}

WebCore::IntRect PageClientImpl::rootViewToScreen(const WebCore::IntRect& rect)
{
    return rect;
}

WebCore::IntPoint PageClientImpl::accessibilityScreenToRootView(const WebCore::IntPoint& point)
{
    return screenToRootView(point);
}

WebCore::IntRect PageClientImpl::rootViewToAccessibilityScreen(const WebCore::IntRect& rect)
{
    return rootViewToScreen(rect);    
}

void PageClientImpl::doneWithKeyEvent(const NativeWebKeyboardEvent& event, bool)
{
    // Ctrl+D: Bookmark current page
    if (event.controlKey() && (event.key() == "d"_s || event.key() == "D"_s) && !event.shiftKey()) {
        auto& page = m_view.page();
        String urlString = page.currentURL();
        if (!urlString.isEmpty() && !urlString.startsWith("about:"_s)) {
            URL pageURL({ }, urlString);
            String title = page.pageLoadState().title();
            WebCore::ZSB::addBookmark(pageURL, title, "Default"_s);
        }
        return;
    }
    // Ctrl+Shift+D: Remove bookmark for current page
    if (event.controlKey() && event.shiftKey() && (event.key() == "d"_s || event.key() == "D"_s)) {
        auto& page = m_view.page();
        String urlString = page.currentURL();
        if (!urlString.isEmpty() && !urlString.startsWith("about:"_s)) {
            URL pageURL({ }, urlString);
            WebCore::ZSB::removeBookmark(pageURL);
        }
        return;
    }
    // Ctrl+B: Dump bookmarks to debug log
    if (event.controlKey() && (event.key() == "b"_s || event.key() == "B"_s)) {
        WebCore::ZSB::getBookmarks();
        return;
    }
}

#if ENABLE(TOUCH_EVENTS)
void PageClientImpl::doneWithTouchEvent(const WebTouchEvent& touchEvent, bool wasEventHandled)
{
    if (wasEventHandled) {
#if ENABLE(WPE_PLATFORM)
        auto* view = m_view.wpeView();
        if (!view) {
            auto displayState = queryZawraDisplayState(m_view);
            ZPAGECLIENT_LOG("WARN", "doneWithTouchEvent: null WPEView while event was handled (backend=%s headless=%d)",
                displayState.backendName, displayState.isHeadless ? 1 : 0);
            return;
        }
        if (auto* gestureController = wpe_view_get_gesture_controller(view)) {
            // A prevented touchmove must stop scrolling, but not a single-finger tap while
            // the touch is still within the tap threshold. Feed the move to the detector
            // (without acting on it) so it can still notice the threshold being exceeded.
            if (touchEvent.type() == WebEventType::TouchMove
                && touchEvent.isNativeWebTouchEvent()
                && touchEvent.touchPoints().size() == 1
                && wpe_gesture_controller_get_gesture(gestureController) == WPE_GESTURE_TAP) {
                wpe_gesture_controller_handle_event(gestureController, static_cast<const NativeWebTouchEvent&>(touchEvent).nativeEvent());
                if (wpe_gesture_controller_get_gesture(gestureController) == WPE_GESTURE_TAP)
                    return;
            }

            // Otherwise interrupt any ongoing gesture detection so that gestures are not
            // detected by the engine itself.
            wpe_gesture_controller_cancel(gestureController);
        } else {
            ZPAGECLIENT_LOG("WARN", "doneWithTouchEvent: wpe_view_get_gesture_controller returned null (view=%p)", view);
        }
#endif
        return;
    }

#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView()) {
        if (touchEvent.isNativeWebTouchEvent())
            static_cast<WKWPE::ViewPlatform&>(m_view).handleGesture(static_cast<const NativeWebTouchEvent&>(touchEvent).nativeEvent());
        else
            ZPAGECLIENT_LOG("WARN", "doneWithTouchEvent: unhandled touch event is not a NativeWebTouchEvent (type=%u)", static_cast<unsigned>(touchEvent.type()));
        return;
    }
#if !USE(LIBWPE)
    {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "doneWithTouchEvent: unhandled touch event dropped with null WPEView (backend=%s headless=%d)",
            displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#endif
#endif

#if USE(LIBWPE)
    const struct wpe_input_touch_event_raw* touchPoint = touchEvent.isNativeWebTouchEvent() ? static_cast<const NativeWebTouchEvent&>(touchEvent).nativeFallbackTouchPoint() : nullptr;
    if (!touchPoint || touchPoint->type == wpe_input_touch_event_type_null)
        return;

    auto& page = m_view.page();
    auto& touchGestureController = static_cast<WKWPE::ViewLegacy&>(m_view).touchGestureController();

    auto generatedEvent = touchGestureController.handleEvent(touchPoint);
    WTF::switchOn(generatedEvent,
        [](TouchGestureController::NoEvent&) { },
        [&](TouchGestureController::ClickEvent& clickEvent)
        {
            auto* event = &clickEvent.event;

            // Mouse motion towards the point of the click.
            event->type = wpe_input_pointer_event_type_motion;
            page.handleMouseEvent(NativeWebMouseEvent(event, page.deviceScaleFactor(), WebMouseEventSyntheticClickType::OneFingerTap));

            event->type = wpe_input_pointer_event_type_button;
            event->button = 1;

            // Mouse down on the point of the click.
            event->state = 1;
            event->modifiers |= wpe_input_pointer_modifier_button1;
            page.handleMouseEvent(NativeWebMouseEvent(event, page.deviceScaleFactor(), WebMouseEventSyntheticClickType::OneFingerTap));

            // Mouse up on the same location.
            event->state = 0;
            event->modifiers &= ~wpe_input_pointer_modifier_button1;
            page.handleMouseEvent(NativeWebMouseEvent(event, page.deviceScaleFactor(), WebMouseEventSyntheticClickType::OneFingerTap));
        },
        [&](TouchGestureController::ContextMenuEvent&) {
            // FIXME: Generate contextmenuevent without accidentally generating mouseup/mousedown events
        },
        [](TouchGestureController::AxisEvent&) { });
#endif
}
#endif

void PageClientImpl::wheelEventWasNotHandledByWebCore(const NativeWebWheelEvent&)
{
}

RefPtr<WebPopupMenuProxy> PageClientImpl::createPopupMenuProxy(WebPageProxy& page)
{
    if (!m_view.client().isGLibBasedAPI())
        return nullptr;
    return WebKitPopupMenu::create(m_view, page.popupMenuClient());
}

#if ENABLE(CONTEXT_MENUS)
Ref<WebContextMenuProxy> PageClientImpl::createContextMenuProxy(WebPageProxy& page, FrameInfoData&& frameInfo, ContextMenuContextData&& context, const UserData& userData)
{
    return WebContextMenuProxyWPE::create(page, std::move(frameInfo), std::move(context), userData);
}
#endif

RefPtr<WebColorPicker> PageClientImpl::createColorPicker(WebPageProxy&, const WebCore::Color& intialColor, const WebCore::IntRect&, ColorControlSupportsAlpha supportsAlpha, Vector<WebCore::Color>&&, std::optional<WebCore::FrameIdentifier>)
{
    return nullptr;
}

RefPtr<WebDataListSuggestionsDropdown> PageClientImpl::createDataListSuggestionsDropdown(WebPageProxy&)
{
    return nullptr;
}

RefPtr<WebDateTimePicker> PageClientImpl::createDateTimePicker(WebPageProxy& page)
{
    return nullptr;
}

void PageClientImpl::enterAcceleratedCompositingMode(const LayerTreeContext& context)
{
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView())
        static_cast<WKWPE::ViewPlatform&>(m_view).updateAcceleratedSurface(context.contextID);
    else {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "enterAcceleratedCompositingMode: null WPEView for contextID=%llu (backend=%s headless=%d)",
            static_cast<unsigned long long>(context.contextID), displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#else
    UNUSED_PARAM(context);
#endif
}

void PageClientImpl::exitAcceleratedCompositingMode()
{
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView())
        static_cast<WKWPE::ViewPlatform&>(m_view).updateAcceleratedSurface(0);
    else {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "exitAcceleratedCompositingMode: null WPEView (backend=%s headless=%d)",
            displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#endif
}

void PageClientImpl::updateAcceleratedCompositingMode(const LayerTreeContext& context)
{
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView())
        static_cast<WKWPE::ViewPlatform&>(m_view).updateAcceleratedSurface(context.contextID);
    else {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "updateAcceleratedCompositingMode: null WPEView for contextID=%llu (backend=%s headless=%d)",
            static_cast<unsigned long long>(context.contextID), displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#endif
}

void PageClientImpl::didFinishLoadingDataForCustomContentProvider(const String&, std::span<const uint8_t>)
{
}

void PageClientImpl::navigationGestureDidBegin()
{
}

void PageClientImpl::navigationGestureWillEnd(bool, WebBackForwardListItem&)
{
}

void PageClientImpl::navigationGestureDidEnd(bool, WebBackForwardListItem&)
{
}

void PageClientImpl::navigationGestureDidEnd()
{
}

void PageClientImpl::willRecordNavigationSnapshot(WebBackForwardListItem&)
{
}

void PageClientImpl::didRemoveNavigationGestureSnapshot()
{
}

void PageClientImpl::didStartProvisionalLoadForMainFrame()
{
    m_view.willStartLoad();
}

void PageClientImpl::didFirstVisuallyNonEmptyLayoutForMainFrame()
{
}

void PageClientImpl::didFinishNavigation(API::Navigation*)
{
}

void PageClientImpl::didFailNavigation(API::Navigation*)
{
}

void PageClientImpl::didSameDocumentNavigationForMainFrame(SameDocumentNavigationType)
{
}

void PageClientImpl::didChangeBackgroundColor()
{
}

void PageClientImpl::themeColorDidChange()
{
    m_view.themeColorDidChange();
}

void PageClientImpl::refView()
{
}

void PageClientImpl::derefView()
{
}

void PageClientImpl::didRestoreScrollPosition()
{
}

void PageClientImpl::pageScaleFactorDidChange()
{
    m_view.pageScaleFactorDidChange();
}

WebCore::UserInterfaceLayoutDirection PageClientImpl::userInterfaceLayoutDirection()
{
    return WebCore::UserInterfaceLayoutDirection::LTR;
}

#if ENABLE(FULLSCREEN_API)
WebFullScreenManagerProxyClient& PageClientImpl::fullScreenManagerProxyClient()
{
    if (m_fullscreenClientForTesting)
        return *m_fullscreenClientForTesting;

    return *this;
}

void PageClientImpl::setFullScreenClientForTesting(std::unique_ptr<WebFullScreenManagerProxyClient>&& client)
{
    m_fullscreenClientForTesting = std::move(client);
}

void PageClientImpl::closeFullScreenManager()
{
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView()) {
        static_cast<WKWPE::ViewPlatform&>(m_view).closeFullScreen();
        return;
    }
    auto displayState = queryZawraDisplayState(m_view);
    ZPAGECLIENT_LOG("WARN", "closeFullScreenManager: null WPEView (backend=%s headless=%d)",
        displayState.backendName, displayState.isHeadless ? 1 : 0);
#endif

    notImplemented();
}

bool PageClientImpl::isFullScreen()
{
    return m_view.isFullScreen();
}

void PageClientImpl::enterFullScreen(WebCore::FloatSize, CompletionHandler<void(bool)>&& completionHandler)
{
    if (isFullScreen())
        return completionHandler(false);

    m_view.willEnterFullScreen(std::move(completionHandler));
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView()) {
        static_cast<WKWPE::ViewPlatform&>(m_view).enterFullScreen();
        return;
    }
#if !USE(LIBWPE)
    {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "enterFullScreen: null WPEView with no LIBWPE fallback (backend=%s headless=%d)",
            displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#endif
#endif

#if USE(LIBWPE)
    WebFullScreenManagerProxy* fullScreenManagerProxy = m_view.page().fullScreenManager();
    if (fullScreenManagerProxy) {
        if (!static_cast<WKWPE::ViewLegacy&>(m_view).setFullScreen(true)) {
            ZPAGECLIENT_LOG("ERROR", "enterFullScreen: ViewLegacy::setFullScreen(true) failed, requesting exit");
            fullScreenManagerProxy->requestExitFullScreen();
        }
    } else {
        ZPAGECLIENT_LOG("WARN", "enterFullScreen: null fullScreenManagerProxy");
    }
#endif
}

void PageClientImpl::exitFullScreen(CompletionHandler<void()>&& completionHandler)
{
    if (!isFullScreen())
        return completionHandler();

    m_view.willExitFullScreen(std::move(completionHandler));
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView()) {
        static_cast<WKWPE::ViewPlatform&>(m_view).exitFullScreen();
        return;
    }
#if !USE(LIBWPE)
    {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "exitFullScreen: null WPEView with no LIBWPE fallback (backend=%s headless=%d)",
            displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#endif
#endif

#if USE(LIBWPE)
    if (m_view.page().fullScreenManager()) {
        bool success = static_cast<WKWPE::ViewLegacy&>(m_view).setFullScreen(false);
        if (!success)
            ZPAGECLIENT_LOG("ERROR", "exitFullScreen: ViewLegacy::setFullScreen(false) failed");
        ASSERT_UNUSED(success, success);
    } else {
        ZPAGECLIENT_LOG("WARN", "exitFullScreen: null fullScreenManagerProxy");
    }
#endif
}

void PageClientImpl::beganEnterFullScreen(const WebCore::IntRect& /* initialFrame */, const WebCore::IntRect& /* finalFrame */, CompletionHandler<void(bool)>&& completionHandler)
{
    notImplemented();
    completionHandler(true);
}

void PageClientImpl::beganExitFullScreen(const WebCore::IntRect& /* initialFrame */, const WebCore::IntRect& /* finalFrame */, CompletionHandler<void()>&& completionHandler)
{
    completionHandler();
}

#endif // ENABLE(FULLSCREEN_API)

void PageClientImpl::requestDOMPasteAccess(WebCore::DOMPasteAccessCategory, WebCore::DOMPasteRequiresInteraction requiresInteraction, WebCore::FrameIdentifier, const WebCore::IntRect&, const String& originIdentifier, CompletionHandler<void(WebCore::DOMPasteAccessResponse)>&& completionHandler)
{
#if ENABLE(WPE_PLATFORM)
    if (auto* view = m_view.wpeView()) {
        if (requiresInteraction == WebCore::DOMPasteRequiresInteraction::No) {
            auto* display = wpe_view_get_display(view);
            if (!display) {
                ZPAGECLIENT_LOG("WARN", "requestDOMPasteAccess: wpe_view_get_display(view=%p) returned null (origin=%s)",
                    view, originIdentifier.utf8().data());
            } else {
                auto* clipboard = wpe_display_get_clipboard(display);
                if (!clipboard) {
                    ZPAGECLIENT_LOG("WARN", "requestDOMPasteAccess: wpe_display_get_clipboard(display=%p) returned null (origin=%s)",
                        display, originIdentifier.utf8().data());
                } else if (GRefPtr<GBytes> bytes = adoptGRef(wpe_clipboard_read_bytes(clipboard, WebCore::PasteboardCustomData::wpeType().characters()))) {
                    Ref buffer = WebCore::SharedBuffer::create(bytes.get());
                    if (WebCore::PasteboardCustomData::fromSharedBuffer(buffer.get()).origin() == originIdentifier) {
                        completionHandler(WebCore::DOMPasteAccessResponse::GrantedForGesture);
                        return;
                    }
                }
            }
        }
        // FIXME: add WebKitClipboardPermissionRequest support.
    } else if (requiresInteraction == WebCore::DOMPasteRequiresInteraction::No) {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "requestDOMPasteAccess: null WPEView for non-interactive paste (origin=%s backend=%s headless=%d)",
            originIdentifier.utf8().data(), displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#endif
    completionHandler(WebCore::DOMPasteAccessResponse::DeniedForGesture);
}

#if USE(ATK)
AtkObject* PageClientImpl::accessible()
{
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView())
        return nullptr;
#endif

#if USE(LIBWPE)
    return ATK_OBJECT(static_cast<WKWPE::ViewLegacy&>(m_view).accessible());
#endif

    return nullptr;
}
#endif

bool PageClientImpl::effectiveAppearanceIsDark() const
{
    return WebCore::SystemSettings::singleton().darkMode().value_or(false);
}

void PageClientImpl::didChangeWebPageID() const
{
    m_view.didChangePageID();
}

void PageClientImpl::sendMessageToWebView(UserMessage&& message, CompletionHandler<void(UserMessage&&)>&& completionHandler)
{
    m_view.didReceiveUserMessage(std::move(message), std::move(completionHandler));
}

void PageClientImpl::setInputMethodState(std::optional<InputMethodState>&& state)
{
#if ENABLE(WPE_PLATFORM)
    if (!m_view.wpeView() && !isHeadlessDisplayActive(m_view)) {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "setInputMethodState: null WPEView on non-headless backend=%s (hasState=%d)",
            displayState.backendName, state.has_value() ? 1 : 0);
    }
#endif
    m_view.setInputMethodState(std::move(state));
}

void PageClientImpl::selectionDidChange()
{
    m_view.selectionDidChange();
}

WebKitWebResourceLoadManager* PageClientImpl::webResourceLoadManager()
{
    return m_view.webResourceLoadManager();
}

void PageClientImpl::callAfterNextPresentationUpdate(CompletionHandler<void()>&& callback)
{
    m_view.callAfterNextPresentationUpdate(std::move(callback));
}

RefPtr<ViewSnapshot> PageClientImpl::takeViewSnapshot(std::optional<WebCore::IntRect>&& clipRect)
{
#if ENABLE(WPE_PLATFORM)
    if (m_view.wpeView()) {
        auto snapshot = static_cast<WKWPE::ViewPlatform&>(m_view).takeViewSnapshot(std::move(clipRect));
        // FIXME Forward the Expected in https://webkit.org/b/300271
        if (snapshot)
            return std::move(snapshot.value());
        ZPAGECLIENT_LOG("ERROR", "takeViewSnapshot: ViewPlatform::takeViewSnapshot failed");
    } else {
        auto displayState = queryZawraDisplayState(m_view);
        ZPAGECLIENT_LOG("WARN", "takeViewSnapshot: null WPEView (backend=%s headless=%d)",
            displayState.backendName, displayState.isHeadless ? 1 : 0);
    }
#else
    UNUSED_PARAM(clipRect);
#endif
    return nullptr;
}

} // namespace WebKit
