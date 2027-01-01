/*
 * Zawra Browser — Flat C++ WebKit Bridge (zero legacy object/signal/event-loop deps)
 *
 * Implements the flat C-ABI contract declared in ZawraPageAPI.h directly over
 * WebKit::WebProcessPool, WebKit::WebsiteDataStore, WebKit::WebPageProxy,
 * API::NavigationClient, API::UIClient, and API::FindClient.
 *
 * Pure C++17 + WTF/WebKit internals only; no GLib/GTK object wrappers or signals.
 */

#include "config.h"
#include "ZawraPageAPI.h"
#include "NativeWebKeyboardEvent.h"
#include "NativeWebMouseEvent.h"
#include "NativeWebWheelEvent.h"
#include <JavaScriptCore/SourceTaintedOrigin.h>
#include "ZawraPageClient.h"

#include "APIClient.h"
#include "APIContentWorld.h"
#include "APIData.h"
#include "APIFindClient.h"
#include "APIIconLoadingClient.h"
#include <WebCore/BitmapImage.h>
#include <WebCore/GraphicsContext.h>
#include <WebCore/ImageBuffer.h>
#include <WebCore/PixelBuffer.h>
#include <WebCore/SharedBuffer.h>
#include "APINavigation.h"
#include "APINavigationAction.h"
#include "APINavigationClient.h"
#include "APINavigationResponse.h"
#include "APIOpenPanelParameters.h"
#include "APIPageConfiguration.h"
#include "APIProcessPoolConfiguration.h"
#include "APISecurityOrigin.h"
#include "APISerializedScriptValue.h"
#include "APIUIClient.h"
#include "APIUserScript.h"
#include "APIUserStyleSheet.h"
#include "AuthenticationChallengeProxy.h"
#include "AuthenticationDecisionListener.h"
#include "DownloadProxy.h"
#include "DrawingAreaProxy.h"
#include "FrameInfoData.h"
#include "GeolocationPermissionRequestProxy.h"
#include "JavaScriptEvaluationResult.h"
#include "PageLoadState.h"
#include "RunJavaScriptParameters.h"
#include "UserMediaPermissionRequestProxy.h"
#include "WebBackForwardList.h"
#include "WebEvent.h"
#include "WebEventModifier.h"
#include "WebFindOptions.h"
#include "WebFramePolicyListenerProxy.h"
#include "WebFrameProxy.h"
#include "WebHitTestResultData.h"
#include "WebInspectorUIProxy.h"
#include "WebPageInspectorController.h"
#include <JavaScriptCore/InspectorFrontendChannel.h>
#include "WebKeyboardEvent.h"
#include "WebMouseEvent.h"
#include "WebOpenPanelResultListenerProxy.h"
#include "WebPageProxy.h"
#include "WebPreferences.h"
#include "WebProcessPool.h"
#include "WebURLSchemeHandler.h"
#include "WebURLSchemeTask.h"
#include "WebUserContentControllerProxy.h"
#include "WebWheelEvent.h"
#include "WebsiteDataStore.h"
#include "WebsiteDataStoreConfiguration.h"
#include "CacheModel.h"
#include <WebCore/ActivityState.h>
#include <WebCore/CertificateInfo.h>
#include <WebCore/Credential.h>
#include <WebCore/ExceptionDetails.h>
#include <WebCore/FloatSize.h>
#include <WebCore/IntPoint.h>
#include <WebCore/IntSize.h>
#include <WebCore/MediaProducer.h>
#include <WebCore/ResourceError.h>
#include <WebCore/ResourceRequest.h>
#include <WebCore/ResourceResponse.h>
#include <WebCore/SharedBuffer.h>
#include <WebCore/UserContentTypes.h>
#include <WebCore/UserScriptTypes.h>
#include <WebCore/UserStyleSheetTypes.h>
#include <pal/SessionID.h>
#include <wtf/CompletionHandler.h>
#include <wtf/MemoryPressureHandler.h>
#include <wtf/MonotonicTime.h>
#include <wtf/Seconds.h>
#include <wtf/OptionSet.h>
#include <wtf/RefCounted.h>
#include <wtf/RefPtr.h>
#include <wtf/RunLoop.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/URL.h>
#include <wtf/Vector.h>
#include <wtf/text/CString.h>
#include <wtf/text/WTFString.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>
#include <cstdlib>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

extern "C" {
void zawra_wtf_run_loop_cycle_timeout(int32_t max_timeout_ms);
typedef void (*ZawraFdWatchCallback)(int32_t fd, uint32_t revents, void* userdata);
uint64_t zawra_wtf_run_loop_watch_fd(void* run_loop, int32_t fd, uint32_t events, ZawraFdWatchCallback callback, void* userdata);
bool zawra_wtf_run_loop_unwatch_fd(void* run_loop, uint64_t watch_id);
// Rust helpers from src/engine/page_registry.rs (also declared in include/zawra_ffi.h)
uint64_t Z_PageReg_AllocDownloadId(void);
int32_t Z_PageReg_RegisterDownload(uint64_t download_id, uint64_t page_key);
bool Z_PageReg_UnregisterDownload(uint64_t download_id);
size_t Z_PageReg_RemoveDownloadsForPage(uint64_t page_key);
int32_t Z_PageReg_RegisterPermission(uint64_t handle_key, uint64_t page_key);
bool Z_PageReg_TakePermission(uint64_t handle_key);
size_t Z_PageReg_RemovePermissionsForPage(uintptr_t page_key);
int32_t Z_PageReg_RegisterAuth(uint64_t handle_key, uint64_t page_key);
bool Z_PageReg_TakeAuth(uint64_t handle_key);
size_t Z_PageReg_RemoveAuthsForPage(uintptr_t page_key);
double Z_PageReg_NormalizeScaleFactor(double scale);
double Z_PageReg_NormalizeZoomLevel(double zoom);
bool Z_PageReg_ShouldUpdateScale(double new_scale, double current_scale);
uint32_t Z_PageReg_ComputeActivityStateMask(bool visible, bool focused);
uint32_t Z_PageReg_DiffActivityStateMask(bool prev_visible, bool prev_focused, bool new_visible, bool new_focused);
uint8_t Z_PageReg_MapMouseButton(uint32_t button);
uint16_t Z_PageReg_MapMouseButtons(uint32_t button, uint32_t kind);
int32_t Z_PageReg_MapKeyEventType(uint32_t state);
bool Z_PageReg_IsPrintableAsciiKey(uint32_t state, uint32_t keycode);
int32_t Z_PageReg_MapNavPolicyDecision(int32_t decision);
int32_t Z_PageReg_MapPermissionDecision(int32_t decision);
uint32_t Z_PageReg_AdjustFindOptions(uint32_t base_options, bool backwards);
uint16_t Z_PageReg_ClampPort(int32_t port);
}

namespace {

constexpr size_t kMaxJsDialogBufferBytes = 4096;

/* ============================================================================
 * Handle-Keyed Registries (Downloads, Permissions, HTTP Auth)
 * ID allocation and page-scoped membership tracking live in Rust page_registry.rs.
 * ============================================================================ */

struct DownloadEntry {
    RefPtr<WebKit::DownloadProxy> proxy;
    ZawraPageHandle* page { nullptr };
    std::string url;
};

struct PendingPermission {
    ZawraPageHandle* page { nullptr };
    WTF::CompletionHandler<void(bool)> resolve;
};

struct PendingAuth {
    ZawraPageHandle* page { nullptr };
    RefPtr<WebKit::AuthenticationChallengeProxy> challenge;
};

struct PendingCertificate {
    ZawraPageHandle* page { nullptr };
    std::unique_ptr<WebCore::CertificateInfo> info;
};

std::mutex g_registryMutex;
std::unordered_map<uint64_t, DownloadEntry> g_downloads;
std::unordered_map<void*, std::unique_ptr<PendingPermission>> g_pendingPermissions;
std::unordered_map<void*, std::unique_ptr<PendingAuth>> g_pendingAuths;
std::unordered_map<void*, PendingCertificate> g_pendingCertificates;

static std::string toStdString(const WTF::String& value)
{
    if (value.isNull())
        return {};
    auto utf8 = value.utf8();
    return std::string(utf8.data(), utf8.length());
}

static WTF::String fromCStr(const char* value)
{
    if (!value)
        return {};
    return WTF::String::fromUTF8(value);
}

static OptionSet<WebKit::FindOptions> toWebKitFindOptions(uint32_t options)
{
    OptionSet<WebKit::FindOptions> result;
    if (options & ZAWRA_FIND_CASE_INSENSITIVE)
        result.add(WebKit::FindOptions::CaseInsensitive);
    if (options & ZAWRA_FIND_AT_WORD_STARTS)
        result.add(WebKit::FindOptions::AtWordStarts);
    if (options & ZAWRA_FIND_TREAT_MEDIAL_CAPITAL_AS_WORD_START)
        result.add(WebKit::FindOptions::TreatMedialCapitalAsWordStart);
    if (options & ZAWRA_FIND_BACKWARDS)
        result.add(WebKit::FindOptions::Backwards);
    if (options & ZAWRA_FIND_WRAP_AROUND)
        result.add(WebKit::FindOptions::WrapAround);
    return result;
}

static OptionSet<WebKit::WebEventModifier> toWebEventModifiers(uint32_t modifiers)
{
    OptionSet<WebKit::WebEventModifier> result;
    if (modifiers & ZAWRA_MOD_SHIFT)
        result.add(WebKit::WebEventModifier::ShiftKey);
    if (modifiers & ZAWRA_MOD_ALT)
        result.add(WebKit::WebEventModifier::AltKey);
    if (modifiers & ZAWRA_MOD_CTRL)
        result.add(WebKit::WebEventModifier::ControlKey);
    if (modifiers & ZAWRA_MOD_META)
        result.add(WebKit::WebEventModifier::MetaKey);
    return result;
}

static WebKit::WebMouseEventButton toWebMouseEventButton(uint32_t button)
{
    switch (Z_PageReg_MapMouseButton(button)) {
    case 1: return WebKit::WebMouseEventButton::Left;
    case 2: return WebKit::WebMouseEventButton::Middle;
    case 3: return WebKit::WebMouseEventButton::Right;
    default: return WebKit::WebMouseEventButton::None;
    }
}

static unsigned short toWebMouseEventButtons(uint32_t button, ZawraPointerEventKind kind)
{
    return static_cast<unsigned short>(Z_PageReg_MapMouseButtons(button, static_cast<uint32_t>(kind)));
}

static OptionSet<WebCore::ActivityState> activityStateFromMask(uint32_t mask)
{
    OptionSet<WebCore::ActivityState> state;
    if (mask & (1u << 0)) state.add(WebCore::ActivityState::IsVisible);
    if (mask & (1u << 1)) state.add(WebCore::ActivityState::IsInWindow);
    if (mask & (1u << 2)) state.add(WebCore::ActivityState::IsFocused);
    if (mask & (1u << 3)) state.add(WebCore::ActivityState::WindowIsActive);
    return state;
}

static OptionSet<WebCore::ActivityState> computeActivityState(bool visible, bool focused)
{
    return activityStateFromMask(Z_PageReg_ComputeActivityStateMask(visible, focused));
}

static void* registerCertificate(ZawraPageHandle* page, const WebCore::CertificateInfo& certInfo)
{
    auto copy = std::make_unique<WebCore::CertificateInfo>(certInfo);
    void* handle = copy.get();
    std::lock_guard<std::mutex> lock(g_registryMutex);
    g_pendingCertificates.emplace(handle, PendingCertificate { page, std::move(copy) });
    return handle;
}

static void* registerPermission(ZawraPageHandle* page, WTF::CompletionHandler<void(bool)>&& resolver)
{
    auto entry = std::make_unique<PendingPermission>();
    entry->page = page;
    entry->resolve = std::move(resolver);
    void* handle = entry.get();
    std::lock_guard<std::mutex> lock(g_registryMutex);
    int32_t rc = Z_PageReg_RegisterPermission(reinterpret_cast<uint64_t>(handle), reinterpret_cast<uint64_t>(page));
    if (rc != 0)
        std::fprintf(stderr, "[ZAWRA-PAGE-API] Z_PageReg_RegisterPermission failed (handle=%p, page=%p, rc=%d)\n", handle, static_cast<void*>(page), rc);
    g_pendingPermissions.emplace(handle, std::move(entry));
    return handle;
}

static void* registerAuth(ZawraPageHandle* page, WebKit::AuthenticationChallengeProxy& challenge)
{
    auto entry = std::make_unique<PendingAuth>();
    entry->page = page;
    entry->challenge = &challenge;
    void* handle = entry.get();
    std::lock_guard<std::mutex> lock(g_registryMutex);
    int32_t rc = Z_PageReg_RegisterAuth(reinterpret_cast<uint64_t>(handle), reinterpret_cast<uint64_t>(page));
    if (rc != 0)
        std::fprintf(stderr, "[ZAWRA-PAGE-API] Z_PageReg_RegisterAuth failed (handle=%p, page=%p, rc=%d)\n", handle, static_cast<void*>(page), rc);
    g_pendingAuths.emplace(handle, std::move(entry));
    return handle;
}

static uint64_t registerDownload(WebKit::DownloadProxy& proxy, ZawraPageHandle* page, const std::string& url)
{
    uint64_t id = Z_PageReg_AllocDownloadId();
    std::lock_guard<std::mutex> lock(g_registryMutex);
    int32_t rc = Z_PageReg_RegisterDownload(id, reinterpret_cast<uint64_t>(page));
    if (rc != 0)
        std::fprintf(stderr, "[ZAWRA-PAGE-API] Z_PageReg_RegisterDownload failed (id=%llu, page=%p, rc=%d)\n", static_cast<unsigned long long>(id), static_cast<void*>(page), rc);
    DownloadEntry entry;
    entry.proxy = &proxy;
    entry.page = page;
    entry.url = url;
    g_downloads.emplace(id, std::move(entry));
    return id;
}

static void emitDownloadStarted(ZawraPageHandle* page, WebKit::DownloadProxy& proxy);

/* ============================================================================
 * Custom URI Scheme Handler Bridge
 * ============================================================================ */

class ZawraURISchemeHandler final : public WebKit::WebURLSchemeHandler {
public:
    static Ref<ZawraURISchemeHandler> create(
        ZawraEngineContext* engine,
        ZawraUriSchemeHandler handler,
        void* userData)
    {
        return adoptRef(*new ZawraURISchemeHandler(engine, handler, userData));
    }

private:
    ZawraURISchemeHandler(
        ZawraEngineContext* engine,
        ZawraUriSchemeHandler handler,
        void* userData)
        : m_engine(engine)
        , m_handler(handler)
        , m_userData(userData)
    {
    }

    void platformStartTask(WebKit::WebPageProxy&, WebKit::WebURLSchemeTask& task) override
    {
        if (!m_handler) {
            task.didComplete(WebCore::ResourceError(
                WTF::String::fromLatin1("zawra"),
                ZAWRA_ERROR_FAILURE,
                task.request().url(),
                WTF::String::fromLatin1("URI scheme handler is null")));
            return;
        }

        auto uriUtf8 = task.request().url().string().utf8();
        const uint8_t* body = nullptr;
        size_t bodyLen = 0;
        const char* contentType = nullptr;
        int32_t status = m_handler(m_engine, uriUtf8.data(), &body, &bodyLen, &contentType, m_userData);
        if (status != ZAWRA_OK) {
            std::fprintf(stderr, "[ZAWRA-PAGE-API] URI scheme handler failed for %s (status=%d)\n",
                uriUtf8.data(), status);
            task.didComplete(WebCore::ResourceError(
                WTF::String::fromLatin1("zawra"),
                status,
                task.request().url(),
                WTF::String::fromLatin1("URI scheme handler returned error")));
            return;
        }

        WTF::String mime = contentType ? WTF::String::fromUTF8(contentType) : WTF::String::fromLatin1("application/octet-stream");
        WebCore::ResourceResponse response;
        response.setURL(URL(task.request().url()));
        response.setMimeType(WTF::String(mime));
        response.setExpectedContentLength(static_cast<long long>(bodyLen));
        response.setTextEncodingName(WTF::String::fromLatin1("UTF-8"));
        task.didReceiveResponse(std::move(response));
        if (body && bodyLen > 0)
            task.didReceiveData(WebCore::SharedBuffer::create(std::span<const uint8_t>(body, bodyLen)));
        task.didComplete({ });
    }

    void platformStopTask(WebKit::WebPageProxy&, WebKit::WebURLSchemeTask&) override { }

    ZawraEngineContext* m_engine { nullptr };
    ZawraUriSchemeHandler m_handler { nullptr };
    void* m_userData { nullptr };
};

} // namespace

/* ============================================================================
 * Opaque Engine & Page Struct Definitions
 * ============================================================================ */

struct ZawraEngineContext {
    RefPtr<WebKit::WebProcessPool> processPool;
    RefPtr<WebKit::WebsiteDataStore> dataStore;
    ZawraEngineConfig config { };
    std::string profileDir;
    std::string cacheDir;
    std::string defaultUserAgent;
    bool darkMode { false };
    std::unordered_map<std::string, RefPtr<ZawraURISchemeHandler>> schemeHandlers;
    std::unordered_map<int32_t, uint64_t> watchedFds;
    std::vector<ZawraPageHandle*> pages;
};

namespace {

class ZawraPageLoadStateObserver;
class ZawraNavigationClient;
class ZawraUIClient;
class ZawraFindClient;

} // namespace

namespace {
thread_local std::string g_lastError;

inline void clearLastError() { g_lastError.clear(); }
inline void setLastError(const char* msg) { g_lastError = msg ? msg : "Unknown error"; }
inline void setLastError(const std::string& msg) { g_lastError = msg; }

class ZawraInspectorFrontendChannel;
} // namespace

struct ZawraPageHandle {
    ZawraEngineContext* engine { nullptr };
    std::shared_ptr<std::atomic<bool>> alive { std::make_shared<std::atomic<bool>>(true) };
    std::unique_ptr<ZawraPageClient> pageClient;
    RefPtr<WebKit::WebPageProxy> page;
    RefPtr<WebKit::WebUserContentControllerProxy> userContentController;
    RefPtr<ZawraPageLoadStateObserver> loadObserver;
    ZawraPageConfig config { };
    std::string userAgent;
    ZawraPageCallbacks callbacks { };
    mutable std::string cachedUri;
    mutable std::string cachedTitle;
    std::string activeFindQuery;
    uint32_t activeFindOptions { ZAWRA_FIND_NONE };
    uint32_t activeFindMaxMatches { 0 };
    uint32_t width { 0 };
    uint32_t height { 0 };
    double scaleFactor { 1.0 };
    uint32_t viewportWidth { 0 };
    uint32_t viewportHeight { 0 };
    int32_t subsurfaceX { 0 };
    int32_t subsurfaceY { 0 };
    bool visible { true };
    bool focused { false };
    std::unique_ptr<ZawraInspectorFrontendChannel> inspectorChannel;
    bool inspectorConnected { false };
};

namespace {

/* ============================================================================
 * In-Process Inspector FrontendChannel Bridge
 * ============================================================================ */

class ZawraInspectorFrontendChannel final : public Inspector::FrontendChannel {
public:
    explicit ZawraInspectorFrontendChannel(ZawraPageHandle* handle)
        : m_handle(handle)
    {
    }

    void detach() { m_handle = nullptr; }

    ConnectionType connectionType() const final
    {
        return ConnectionType::Remote;
    }

    void sendMessageToFrontend(const WTF::String& message) final
    {
        if (!m_handle || !m_handle->callbacks.on_inspector_message)
            return;
        if (m_handle->alive && !m_handle->alive->load())
            return;
        try {
            WTF::CString utf8 = message.utf8();
            m_handle->callbacks.on_inspector_message(
                m_handle,
                utf8.data(),
                utf8.length(),
                m_handle->callbacks.user_data);
        } catch (const std::exception& e) {
            setLastError(e.what());
        } catch (...) {
            setLastError("Unknown C++ exception in on_inspector_message");
        }
    }

private:
    ZawraPageHandle* m_handle { nullptr };
};

/* ============================================================================
 * PageLoadState Observer
 * ============================================================================ */

class ZawraPageLoadStateObserver final
    : public WTF::RefCounted<ZawraPageLoadStateObserver>
    , public WebKit::PageLoadState::Observer {
    WTF_MAKE_TZONE_ALLOCATED_INLINE(ZawraPageLoadStateObserver);
public:
    static Ref<ZawraPageLoadStateObserver> create(ZawraPageHandle* handle)
    {
        return adoptRef(*new ZawraPageLoadStateObserver(handle));
    }

    void ref() const final { RefCounted::ref(); }
    void deref() const final { RefCounted::deref(); }

    void detach() { m_handle = nullptr; }

private:
    explicit ZawraPageLoadStateObserver(ZawraPageHandle* handle)
        : m_handle(handle)
    {
    }

    void willChangeIsLoading() override { }
    void didChangeIsLoading() override { }

    void willChangeTitle() override { }
    void didChangeTitle() override
    {
        if (!m_handle || !m_handle->page)
            return;
        m_handle->cachedTitle = toStdString(m_handle->page->pageLoadState().title());
        if (m_handle->callbacks.on_title_changed) {
            m_handle->callbacks.on_title_changed(
                m_handle,
                m_handle->cachedTitle.c_str(),
                m_handle->callbacks.user_data);
        }
    }

    void willChangeActiveURL() override { }
    void didChangeActiveURL() override
    {
        if (!m_handle || !m_handle->page)
            return;
        std::string nextUri = toStdString(m_handle->page->pageLoadState().activeURL().string());
        if (nextUri == "about:blank" && (m_handle->cachedUri.rfind("https://", 0) == 0 || m_handle->cachedUri.rfind("http://", 0) == 0)) {
            std::fprintf(stderr, "[ZAWRA-PAGE-API] WARNING: unexpected about:blank after '%s' (not auto-reloading)\n", m_handle->cachedUri.c_str());
        }
        m_handle->cachedUri = std::move(nextUri);
        if (m_handle->callbacks.on_uri_changed) {
            m_handle->callbacks.on_uri_changed(
                m_handle,
                m_handle->cachedUri.c_str(),
                m_handle->callbacks.user_data);
        }
    }

    void willChangeHasOnlySecureContent() override { }
    void didChangeHasOnlySecureContent() override { }

    void willChangeEstimatedProgress() override { }
    void didChangeEstimatedProgress() override
    {
        if (!m_handle || !m_handle->page)
            return;
        if (m_handle->callbacks.on_progress_changed) {
            m_handle->callbacks.on_progress_changed(
                m_handle,
                m_handle->page->pageLoadState().estimatedProgress(),
                m_handle->callbacks.user_data);
        }
    }

    void willChangeCanGoBack() override { }
    void didChangeCanGoBack() override { }
    void willChangeCanGoForward() override { }
    void didChangeCanGoForward() override { }
    void willChangeNetworkRequestsInProgress() override { }
    void didChangeNetworkRequestsInProgress() override { }
    void willChangeCertificateInfo() override { }
    void didChangeCertificateInfo() override { }
    void willChangeWebProcessIsResponsive() override { }
    void didChangeWebProcessIsResponsive() override { }
    void didSwapWebProcesses() override
    {
        if (!m_handle || !m_handle->page)
            return;
        std::fprintf(stderr, "[ZAWRA-PAGE-API] didSwapWebProcesses (page=%p size=%ux%u visible=%d focused=%d cachedUri='%s' activeURL='%s' url='%s' isLoading=%d)\n",
            static_cast<void*>(m_handle),
            m_handle->width,
            m_handle->height,
            m_handle->visible ? 1 : 0,
            m_handle->focused ? 1 : 0,
            m_handle->cachedUri.c_str(),
            m_handle->page->pageLoadState().activeURL().string().utf8().data(),
            m_handle->page->pageLoadState().url().string().utf8().data(),
            m_handle->page->pageLoadState().isLoading() ? 1 : 0);
        if (auto* drawingArea = m_handle->page->drawingArea(); drawingArea && m_handle->width > 0 && m_handle->height > 0)
            drawingArea->setSize(WebCore::IntSize(static_cast<int>(m_handle->width), static_cast<int>(m_handle->height)));
        m_handle->page->activityStateDidChange(computeActivityState(m_handle->visible, m_handle->focused));
    }

    ZawraPageHandle* m_handle { nullptr };
};

/* ============================================================================
 * API::NavigationClient Subclass
 * ============================================================================ */

class ZawraNavigationClient final : public API::NavigationClient {
public:
    explicit ZawraNavigationClient(ZawraPageHandle* handle)
        : m_handle(handle)
        , m_alive(handle ? handle->alive : nullptr)
    {
    }

private:
    ZawraPageHandle* liveHandle() const
    {
        return (m_handle && m_alive && m_alive->load()) ? m_handle : nullptr;
    }

    void notifyLoad(ZawraLoadEvent event, const char* failingUri, int32_t errorCode, const char* errorMessage)
    {
        if (auto* h = liveHandle(); h && h->callbacks.on_load_changed) {
            h->callbacks.on_load_changed(
                h,
                event,
                failingUri,
                errorCode,
                errorMessage,
                h->callbacks.user_data);
        }
    }

    void didStartProvisionalNavigation(WebKit::WebPageProxy&, const WebCore::ResourceRequest&, API::Navigation*, API::Object*) override
    {
        notifyLoad(ZAWRA_LOAD_STARTED, nullptr, ZAWRA_OK, nullptr);
    }

    void didReceiveServerRedirectForProvisionalNavigation(WebKit::WebPageProxy&, API::Navigation*, API::Object*) override
    {
        notifyLoad(ZAWRA_LOAD_REDIRECTED, nullptr, ZAWRA_OK, nullptr);
    }

    void didFailProvisionalNavigationWithError(WebKit::WebPageProxy&, WebKit::FrameInfoData&& frameInfo, API::Navigation*, const URL&, const WebCore::ResourceError& resourceError, API::Object*) override
    {
        auto* h = liveHandle();
        if (!frameInfo.isMainFrame || !h)
            return;

        auto failingUri = toStdString(resourceError.failingURL().string());
        auto errorMsg = toStdString(resourceError.localizedDescription());

        if (resourceError.tlsErrors() && h->callbacks.on_tls_info) {
            auto host = toStdString(resourceError.failingURL().host().toString());
            ZawraTlsInfo tlsInfo { };
            tlsInfo.host = host.c_str();
            tlsInfo.uri = failingUri.c_str();
            tlsInfo.tls_errors = static_cast<uint32_t>(resourceError.tlsErrors());
            tlsInfo.certificate_der = nullptr;
            tlsInfo.certificate_der_len = 0;
            tlsInfo.certificate_handle = registerCertificate(h, WebCore::CertificateInfo(WebCore::ZawraCertificateInfo(resourceError.certificate()), static_cast<uint32_t>(resourceError.tlsErrors())));
            h->callbacks.on_tls_info(h, &tlsInfo, true, h->callbacks.user_data);
        }

        notifyLoad(
            ZAWRA_LOAD_FAILED,
            failingUri.c_str(),
            static_cast<int32_t>(resourceError.errorCode()),
            errorMsg.c_str());
    }

    void didCommitNavigation(WebKit::WebPageProxy&, API::Navigation*, API::Object*) override
    {
        notifyLoad(ZAWRA_LOAD_COMMITTED, nullptr, ZAWRA_OK, nullptr);
    }

    void didFinishNavigation(WebKit::WebPageProxy&, API::Navigation*, API::Object*) override
    {
        notifyLoad(ZAWRA_LOAD_FINISHED, nullptr, ZAWRA_OK, nullptr);
    }

    void didFailNavigationWithError(WebKit::WebPageProxy&, const WebKit::FrameInfoData& frameInfo, API::Navigation*, const URL&, const WebCore::ResourceError& resourceError, API::Object*) override
    {
        if (!frameInfo.isMainFrame || !liveHandle())
            return;

        auto failingUri = toStdString(resourceError.failingURL().string());
        auto errorMsg = toStdString(resourceError.localizedDescription());
        notifyLoad(
            ZAWRA_LOAD_FAILED,
            failingUri.c_str(),
            static_cast<int32_t>(resourceError.errorCode()),
            errorMsg.c_str());
    }

    void didReceiveAuthenticationChallenge(WebKit::WebPageProxy&, WebKit::AuthenticationChallengeProxy& authenticationChallenge) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_auth_challenge) {
            authenticationChallenge.listener().completeChallenge(WebKit::AuthenticationChallengeDisposition::Cancel, { });
            return;
        }

        const auto& space = authenticationChallenge.core().protectionSpace();
        auto host = toStdString(space.host());
        auto realm = toStdString(space.realm());
        void* handle = registerAuth(h, authenticationChallenge);

        ZawraAuthChallenge info { };
        info.host = host.c_str();
        info.realm = realm.c_str();
        info.port = Z_PageReg_ClampPort(space.port());
        info.is_proxy = space.isProxy();
        info.request_handle = handle;

        bool handled = h->callbacks.on_auth_challenge(h, &info, h->callbacks.user_data);
        if (!handled)
            zawra_auth_cancel(handle);
    }

    bool processDidTerminate(WebKit::WebPageProxy&, WebKit::ProcessTerminationReason reason) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_process_terminated) {
            std::fprintf(stderr, "[ZAWRA-PAGE-API] processDidTerminate(reason=%d): no live handle or on_process_terminated callback\n",
                static_cast<int>(reason));
            return false;
        }

        ZawraProcessTerminationReason mapped = ZAWRA_PROCESS_CRASHED;
        const char* reasonName = "Crash";
        switch (reason) {
        case WebKit::ProcessTerminationReason::Crash:
            mapped = ZAWRA_PROCESS_CRASHED;
            reasonName = "Crash";
            break;
        case WebKit::ProcessTerminationReason::NonMainFrameWebContentProcessCrash:
            mapped = ZAWRA_PROCESS_CRASHED;
            reasonName = "NonMainFrameWebContentProcessCrash";
            break;
        case WebKit::ProcessTerminationReason::ExceededMemoryLimit:
            mapped = ZAWRA_PROCESS_EXCEEDED_MEMORY_LIMIT;
            reasonName = "ExceededMemoryLimit";
            break;
        case WebKit::ProcessTerminationReason::RequestedByClient:
            mapped = ZAWRA_PROCESS_TERMINATED_BY_API;
            reasonName = "RequestedByClient";
            break;
        default:
            std::fprintf(stderr, "[ZAWRA-PAGE-API] processDidTerminate: unhandled ProcessTerminationReason=%d\n",
                static_cast<int>(reason));
            return false;
        }

        std::fprintf(stderr, "[ZAWRA-PAGE-API] WPEWebProcess terminated: reason=%s (%d) mapped=%d\n",
            reasonName, static_cast<int>(reason), static_cast<int>(mapped));
        h->callbacks.on_process_terminated(h, mapped, 0, h->callbacks.user_data);
        return true;
    }

    static void applyNavPolicyDecision(WebKit::WebFramePolicyListenerProxy& listener, ZawraNavigationPolicyDecision decision, const char* context)
    {
        switch (Z_PageReg_MapNavPolicyDecision(static_cast<int32_t>(decision))) {
        case 0: listener.use(); break;
        case 1: listener.ignore(); break;
        case 2: listener.download(); break;
        default:
            std::fprintf(stderr, "[ZAWRA-PAGE-API] Invalid %s policy decision %d; ignoring\n", context, static_cast<int>(decision));
            listener.ignore();
            break;
        }
    }

    void decidePolicyForNavigationAction(
        WebKit::WebPageProxy&,
        Ref<API::NavigationAction>&& navigationAction,
        Ref<WebKit::WebFramePolicyListenerProxy>&& listener) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_navigation_policy) {
            listener->use();
            return;
        }

        auto uri = toStdString(navigationAction->request().url().string());
        bool isNewWindow = !navigationAction->targetFrame();
        ZawraNavigationPolicyDecision decision = h->callbacks.on_navigation_policy(
            h, uri.c_str(), nullptr, false, isNewWindow, false, h->callbacks.user_data);
        applyNavPolicyDecision(listener.get(), decision, "navigation");
    }

    void decidePolicyForNavigationResponse(
        WebKit::WebPageProxy&,
        Ref<API::NavigationResponse>&& navigationResponse,
        Ref<WebKit::WebFramePolicyListenerProxy>&& listener) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_navigation_policy) {
            listener->use();
            return;
        }

        auto uri = toStdString(navigationResponse->response().url().string());
        auto mimeType = toStdString(navigationResponse->response().mimeType());
        bool isAttachment = !navigationResponse->canShowMIMEType();
        ZawraNavigationPolicyDecision decision = h->callbacks.on_navigation_policy(
            h, uri.c_str(), mimeType.c_str(), true, false, isAttachment, h->callbacks.user_data);
        applyNavPolicyDecision(listener.get(), decision, "response");
    }

    void navigationActionDidBecomeDownload(WebKit::WebPageProxy&, API::NavigationAction&, WebKit::DownloadProxy& downloadProxy) override
    {
        if (auto* h = liveHandle())
            emitDownloadStarted(h, downloadProxy);
    }

    void navigationResponseDidBecomeDownload(WebKit::WebPageProxy&, API::NavigationResponse&, WebKit::DownloadProxy& downloadProxy) override
    {
        if (auto* h = liveHandle())
            emitDownloadStarted(h, downloadProxy);
    }

    void contextMenuDidCreateDownload(WebKit::WebPageProxy&, WebKit::DownloadProxy& downloadProxy) override
    {
        if (auto* h = liveHandle())
            emitDownloadStarted(h, downloadProxy);
    }

    ZawraPageHandle* m_handle { nullptr };
    std::shared_ptr<std::atomic<bool>> m_alive;
};

/* ============================================================================
 * API::UIClient Subclass
 * ============================================================================ */

struct ZawraFileChooserRequest {
    std::atomic<uint32_t> refCount { 1 };
    Ref<WebKit::WebOpenPanelResultListenerProxy> listener;
    bool allowsMultipleFiles { false };

    ZawraFileChooserRequest(Ref<WebKit::WebOpenPanelResultListenerProxy>&& l, bool multiple)
        : listener(std::move(l))
        , allowsMultipleFiles(multiple)
    {
    }
};

class ZawraUIClient final : public API::UIClient {
public:
    explicit ZawraUIClient(ZawraPageHandle* handle)
        : m_handle(handle)
        , m_alive(handle ? handle->alive : nullptr)
    {
    }

private:
    ZawraPageHandle* liveHandle() const
    {
        return (m_handle && m_alive && m_alive->load()) ? m_handle : nullptr;
    }

    void createNewPage(
        WebKit::WebPageProxy&,
        Ref<API::PageConfiguration>&&,
        Ref<API::NavigationAction>&& navigationAction,
        CompletionHandler<void(RefPtr<WebKit::WebPageProxy>&&)>&& completionHandler) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_create_new_page) {
            completionHandler(nullptr);
            return;
        }

        auto uri = toStdString(navigationAction->request().url().string());
        ZawraPageHandle* newHandle = h->callbacks.on_create_new_page(
            h,
            uri.c_str(),
            h->config.is_private,
            h->callbacks.user_data);
        completionHandler(newHandle ? newHandle->page : nullptr);
    }

    void runJavaScriptAlert(
        WebKit::WebPageProxy&,
        const WTF::String& message,
        WebKit::WebFrameProxy*,
        WebKit::FrameInfoData&&,
        Function<void()>&& completionHandler) override
    {
        if (auto* h = liveHandle(); h && h->callbacks.on_js_dialog) {
            auto msg = toStdString(message);
            h->callbacks.on_js_dialog(
                h,
                ZAWRA_JS_DIALOG_ALERT,
                msg.c_str(),
                nullptr,
                nullptr,
                0,
                h->callbacks.user_data);
        }
        completionHandler();
    }

    void runJavaScriptConfirm(
        WebKit::WebPageProxy&,
        const WTF::String& message,
        WebKit::WebFrameProxy*,
        WebKit::FrameInfoData&&,
        Function<void(bool)>&& completionHandler)
    {
        bool accepted = false;
        if (auto* h = liveHandle(); h && h->callbacks.on_js_dialog) {
            auto msg = toStdString(message);
            accepted = h->callbacks.on_js_dialog(
                h,
                ZAWRA_JS_DIALOG_CONFIRM,
                msg.c_str(),
                nullptr,
                nullptr,
                0,
                h->callbacks.user_data);
        }
        completionHandler(accepted);
    }

    void runJavaScriptPrompt(
        WebKit::WebPageProxy&,
        const WTF::String& message,
        const WTF::String& defaultValue,
        WebKit::WebFrameProxy*,
        WebKit::FrameInfoData&&,
        Function<void(const WTF::String&)>&& completionHandler) override
    {
        if (auto* h = liveHandle(); h && h->callbacks.on_js_dialog) {
            auto msg = toStdString(message);
            auto def = toStdString(defaultValue);
            char buffer[kMaxJsDialogBufferBytes];
            buffer[0] = '\0';
            bool accepted = h->callbacks.on_js_dialog(
                h,
                ZAWRA_JS_DIALOG_PROMPT,
                msg.c_str(),
                def.c_str(),
                buffer,
                sizeof(buffer),
                h->callbacks.user_data);
            if (accepted) {
                completionHandler(WTF::String::fromUTF8(buffer));
                return;
            }
        }
        completionHandler(WTF::String());
    }

    void decidePolicyForGeolocationPermissionRequest(
        WebKit::WebPageProxy&,
        WebKit::WebFrameProxy&,
        const WebKit::FrameInfoData& frameInfo,
        Function<void(bool)>&& completionHandler)
    {
        dispatchPermissionRequest(
            ZAWRA_PERMISSION_GEOLOCATION,
            toStdString(frameInfo.securityOrigin.toString()),
            std::move(completionHandler));
    }

    void decidePolicyForUserMediaPermissionRequest(
        WebKit::WebPageProxy&,
        WebKit::WebFrameProxy&,
        API::SecurityOrigin& userMediaDocumentOrigin,
        API::SecurityOrigin&,
        WebKit::UserMediaPermissionRequestProxy& request) override
    {
        ZawraPermissionKind kind = request.requiresAudioCapture()
            ? ZAWRA_PERMISSION_MICROPHONE
            : ZAWRA_PERMISSION_CAMERA;
        auto origin = toStdString(userMediaDocumentOrigin.securityOrigin().toString());
        Ref<WebKit::UserMediaPermissionRequestProxy> protectedRequest(request);
        dispatchPermissionRequest(kind, origin, [protectedRequest = std::move(protectedRequest)](bool allow) mutable {
            if (allow)
                protectedRequest->allow();
            else
                protectedRequest->deny();
        });
    }

    void decidePolicyForNotificationPermissionRequest(
        WebKit::WebPageProxy&,
        API::SecurityOrigin& origin,
        CompletionHandler<void(bool)>&& completionHandler) override
    {
        dispatchPermissionRequest(
            ZAWRA_PERMISSION_NOTIFICATIONS,
            toStdString(origin.securityOrigin().toString()),
            std::move(completionHandler));
    }

    void addMessageToConsoleForTesting(WebKit::WebPageProxy&, WTF::String&& rawMessage) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_console_message)
            return;

        auto utf8 = toStdString(rawMessage);
        uint8_t level = 0;
        uint32_t line = 0;
        std::string source;
        std::string msg;

        // Parse structured packet: \x1fZC\x1f<level>\x1f<line>\x1f<source>\x1f<message>
        if (utf8.size() >= 4 && utf8[0] == '\x1f' && utf8[1] == 'Z' && utf8[2] == 'C' && utf8[3] == '\x1f') {
            const size_t p1 = utf8.find('\x1f', 4);
            const size_t p2 = (p1 != std::string::npos) ? utf8.find('\x1f', p1 + 1) : std::string::npos;
            const size_t p3 = (p2 != std::string::npos) ? utf8.find('\x1f', p2 + 1) : std::string::npos;
            if (p1 != std::string::npos && p2 != std::string::npos && p3 != std::string::npos) {
                level = static_cast<uint8_t>(std::strtoul(utf8.substr(4, p1 - 4).c_str(), nullptr, 10));
                line = static_cast<uint32_t>(std::strtoul(utf8.substr(p1 + 1, p2 - (p1 + 1)).c_str(), nullptr, 10));
                source = utf8.substr(p2 + 1, p3 - (p2 + 1));
                msg = utf8.substr(p3 + 1);
            } else {
                msg = utf8;
            }
        } else {
            msg = utf8;
        }

        h->callbacks.on_console_message(
            h,
            level,
            source.c_str(),
            line,
            msg.c_str(),
            h->callbacks.user_data);
    }

    void mouseDidMoveOverElement(
        WebKit::WebPageProxy&,
        const WebKit::WebHitTestResultData& hitTestResultData,
        OptionSet<WebKit::WebEventModifier>,
        API::Object*)
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_hover_uri_changed)
            return;
        if (hitTestResultData.absoluteLinkURL.isEmpty()) {
            h->callbacks.on_hover_uri_changed(h, nullptr, h->callbacks.user_data);
            return;
        }
        auto uri = toStdString(hitTestResultData.absoluteLinkURL);
        h->callbacks.on_hover_uri_changed(h, uri.c_str(), h->callbacks.user_data);
    }

    bool runOpenPanel(
        WebKit::WebPageProxy&,
        WebKit::WebFrameProxy*,
        WebKit::FrameInfoData&&,
        API::OpenPanelParameters* parameters,
        WebKit::WebOpenPanelResultListenerProxy* listener) override
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_run_file_chooser || !listener) {
            std::fprintf(stderr, "[ZAWRA-PAGE-API] runOpenPanel: missing handle=%d callback=%d listener=%d\n",
                h ? 1 : 0, (h && h->callbacks.on_run_file_chooser) ? 1 : 0, listener ? 1 : 0);
            return false;
        }

        bool multiple = parameters ? parameters->allowMultipleFiles() : false;
        auto* req = new ZawraFileChooserRequest(Ref(*listener), multiple);
        bool handled = h->callbacks.on_run_file_chooser(h, req, h->callbacks.user_data);
        zawra_file_chooser_unref(req);
        return handled;
    }

    void dispatchPermissionRequest(
        ZawraPermissionKind kind,
        const std::string& origin,
        WTF::CompletionHandler<void(bool)>&& completion)
    {
        auto* h = liveHandle();
        if (!h || !h->callbacks.on_permission_request) {
            completion(false);
            return;
        }

        void* requestHandle = registerPermission(h, std::move(completion));
        ZawraPermissionDecision decision = h->callbacks.on_permission_request(
            h,
            kind,
            origin.c_str(),
            requestHandle,
            h->callbacks.user_data);

        int32_t mapped = Z_PageReg_MapPermissionDecision(static_cast<int32_t>(decision));
        if (mapped == 1)
            zawra_permission_resolve(requestHandle, true);
        else if (mapped == 2)
            zawra_permission_resolve(requestHandle, false);
        else if (mapped < 0) {
            std::fprintf(stderr, "[ZAWRA-PAGE-API] Invalid permission decision %d; denying\n", static_cast<int>(decision));
            zawra_permission_resolve(requestHandle, false);
        }
        /* mapped == 0 (ZAWRA_PERMISSION_PROMPT) leaves requestHandle registered for async zawra_permission_resolve(). */
    }

    ZawraPageHandle* m_handle { nullptr };
    std::shared_ptr<std::atomic<bool>> m_alive;
};

/* ============================================================================
 * API::FindClient Subclass
 * ============================================================================ */

class ZawraIconLoadingClient final : public API::IconLoadingClient {
public:
    explicit ZawraIconLoadingClient(ZawraPageHandle* handle)
        : m_handle(handle)
        , m_alive(handle ? handle->alive : nullptr)
    {
    }

private:
    ZawraPageHandle* liveHandle() const
    {
        return (m_handle && m_alive && m_alive->load()) ? m_handle : nullptr;
    }

    void getLoadDecisionForIcons(const HashMap<WebKit::CallbackID, WebCore::LinkIcon>& icons, CompletionHandler<void(HashSet<WebKit::CallbackID>&&)>&& completionHandler) override
    {
        auto* handle = liveHandle();
        if (!handle || !handle->config.enable_favicons || !handle->callbacks.on_favicon_changed) {
            completionHandler({ });
            return;
        }
        HashSet<WebKit::CallbackID> accepted;
        for (const auto& [callbackID, icon] : icons) {
            if (icon.type == WebCore::LinkIconType::Favicon)
                accepted.add(callbackID);
        }
        completionHandler(std::move(accepted));
    }

    void iconLoaded(const WebKit::CallbackID&, const WebCore::LinkIcon& icon, API::Data* data) override
    {
        auto* handle = liveHandle();
        if (!handle || !handle->config.enable_favicons || !handle->callbacks.on_favicon_changed || !data)
            return;
        auto span = data->span();
        if (span.empty())
            return;

        auto buffer = WebCore::SharedBuffer::create(span);
        auto image = WebCore::BitmapImage::create();
        auto encodedStatus = image->setData(buffer.copyRef(), true);
        if (encodedStatus != WebCore::EncodedDataStatus::Complete) {
            std::fprintf(stderr, "[ZAWRA-FAVICON] decode incomplete for %s (bytes=%zu)\n", icon.url.string().utf8().data(), span.size());
            return;
        }

        constexpr int kSize = 32;
        auto imageBuffer = WebCore::ImageBuffer::create(WebCore::FloatSize(kSize, kSize), WebCore::RenderingMode::Unaccelerated, WebCore::RenderingPurpose::Unspecified, 1.0f, WebCore::DestinationColorSpace::SRGB(), WebCore::ImageBufferFormat { WebCore::PixelFormat::BGRA8 });
        if (!imageBuffer) {
            std::fprintf(stderr, "[ZAWRA-FAVICON] ImageBuffer::create failed for %s\n", icon.url.string().utf8().data());
            return;
        }
        auto& ctx = imageBuffer->context();
        ctx.clearRect(WebCore::FloatRect(0, 0, kSize, kSize));
        ctx.drawImage(image.get(), WebCore::FloatRect(0, 0, kSize, kSize));

        WebCore::PixelBufferFormat format { WebCore::AlphaPremultiplication::Unpremultiplied, WebCore::PixelFormat::RGBA8, WebCore::DestinationColorSpace::SRGB() };
        auto pixelBuffer = imageBuffer->getPixelBuffer(format, WebCore::IntRect(0, 0, kSize, kSize));
        if (!pixelBuffer) {
            std::fprintf(stderr, "[ZAWRA-FAVICON] getPixelBuffer failed for %s\n", icon.url.string().utf8().data());
            return;
        }
        auto pixels = pixelBuffer->bytes();
        if (pixels.size() != kSize * kSize * 4)
            return;

        std::string pageUri = handle->page ? handle->page->pageLoadState().activeURL().string().utf8().data() : "";
        std::fprintf(stderr, "[ZAWRA-FAVICON] loaded %s for page %s (%dx%d)\n", icon.url.string().utf8().data(), pageUri.c_str(), kSize, kSize);
        handle->callbacks.on_favicon_changed(handle, pageUri.c_str(), pixels.data(), kSize, kSize, handle->callbacks.user_data);
    }

    ZawraPageHandle* m_handle { nullptr };
    std::shared_ptr<std::atomic<bool>> m_alive;
};

class ZawraFindClient final : public API::FindClient {
public:
    explicit ZawraFindClient(ZawraPageHandle* handle)
        : m_handle(handle)
        , m_alive(handle ? handle->alive : nullptr)
    {
    }

private:
    ZawraPageHandle* liveHandle() const
    {
        return (m_handle && m_alive && m_alive->load()) ? m_handle : nullptr;
    }

    void didCountStringMatches(WebKit::WebPageProxy*, const WTF::String&, uint32_t matchCount) override
    {
        if (auto* h = liveHandle(); h && h->callbacks.on_find_result)
            h->callbacks.on_find_result(h, matchCount, false, h->callbacks.user_data);
    }

    void didFindString(WebKit::WebPageProxy*, const WTF::String&, const Vector<WebCore::IntRect>&, uint32_t matchCount, int32_t, bool) override
    {
        if (auto* h = liveHandle(); h && h->callbacks.on_find_result)
            h->callbacks.on_find_result(h, matchCount, false, h->callbacks.user_data);
    }

    void didFailToFindString(WebKit::WebPageProxy*, const WTF::String&) override
    {
        if (auto* h = liveHandle(); h && h->callbacks.on_find_result)
            h->callbacks.on_find_result(h, 0, true, h->callbacks.user_data);
    }

    ZawraPageHandle* m_handle { nullptr };
    std::shared_ptr<std::atomic<bool>> m_alive;
};

static void emitDownloadStarted(ZawraPageHandle* page, WebKit::DownloadProxy& proxy)
{
    auto url = toStdString(proxy.request().url().string());
    uint64_t id = registerDownload(proxy, page, url);
    if (page && page->callbacks.on_download) {
        ZawraDownloadEvent ev { };
        ev.id = id;
        ev.kind = ZAWRA_DOWNLOAD_STARTED;
        ev.url = url.c_str();
        ev.filename = nullptr;
        ev.dest_path = nullptr;
        ev.received_bytes = 0;
        ev.progress = 0.0;
        ev.error_message = nullptr;
        page->callbacks.on_download(page, &ev, page->callbacks.user_data);
    }
}

} // namespace

/* ============================================================================
 * Engine Context Lifecycle
 * ============================================================================ */

extern "C" {

ZAWRA_API ZawraEngineContext* zawra_engine_create(const ZawraEngineConfig* config)
{
    auto engine = std::make_unique<ZawraEngineContext>();
    if (config) {
        engine->config = *config;
        engine->darkMode = config->dark_mode;
        if (config->profile_dir)
            engine->profileDir = config->profile_dir;
        if (config->cache_dir)
            engine->cacheDir = config->cache_dir;
        if (config->default_user_agent)
            engine->defaultUserAgent = config->default_user_agent;
    }

    auto poolConfig = API::ProcessPoolConfiguration::create();
#if PLATFORM(GTK) || PLATFORM(WPE)
    std::optional<WTF::MemoryPressureHandler::Configuration> memPressureConfig;
    if (engine->config.memory_limit_mb > 0) {
        WTF::MemoryPressureHandler::Configuration memCfg;
        memCfg.baseThreshold = static_cast<uint64_t>(engine->config.memory_limit_mb) * 1024ULL * 1024ULL;
        if (std::isfinite(engine->config.conservative_memory_threshold) && engine->config.conservative_memory_threshold > 0.0)
            memCfg.conservativeThresholdFraction = engine->config.conservative_memory_threshold;
        if (std::isfinite(engine->config.strict_memory_threshold) && engine->config.strict_memory_threshold > 0.0)
            memCfg.strictThresholdFraction = engine->config.strict_memory_threshold;
        if (std::isfinite(engine->config.kill_memory_threshold) && engine->config.kill_memory_threshold > 0.0)
            memCfg.killThresholdFraction = engine->config.kill_memory_threshold;
        if (!std::isfinite(memCfg.conservativeThresholdFraction) || memCfg.conservativeThresholdFraction <= 0.0)
            memCfg.conservativeThresholdFraction = WTF::MemoryPressureHandler::Configuration {}.conservativeThresholdFraction;
        if (!std::isfinite(memCfg.strictThresholdFraction) || memCfg.strictThresholdFraction < memCfg.conservativeThresholdFraction)
            memCfg.strictThresholdFraction = memCfg.conservativeThresholdFraction;
        if (memCfg.killThresholdFraction) {
            if (!std::isfinite(*memCfg.killThresholdFraction))
                memCfg.killThresholdFraction = std::nullopt;
            else if (*memCfg.killThresholdFraction < memCfg.strictThresholdFraction)
                memCfg.killThresholdFraction = memCfg.strictThresholdFraction;
        }
        if (std::isfinite(engine->config.memory_poll_interval_sec) && engine->config.memory_poll_interval_sec > 0.0)
            memCfg.pollInterval = WTF::Seconds(std::max(1.0, engine->config.memory_poll_interval_sec));
        else if (!std::isfinite(memCfg.pollInterval.value()) || memCfg.pollInterval.value() < 1.0)
            memCfg.pollInterval = WTF::Seconds(1.0);
        poolConfig->setMemoryPressureHandlerConfiguration(memCfg);
        memPressureConfig = memCfg;
    }
#endif
#if USE(SOUP) && (PLATFORM(GTK) || PLATFORM(WPE))
    WebKit::WebProcessPool::setNetworkProcessMemoryPressureHandlerConfiguration(memPressureConfig);
#endif
    engine->processPool = WebKit::WebProcessPool::create(poolConfig.get());
    if (engine->processPool) {
        const auto cacheModel = (engine->config.memory_limit_mb > 0)
            ? WebKit::CacheModel::DocumentBrowser
            : WebKit::CacheModel::PrimaryWebBrowser;
        engine->processPool->setCacheModel(cacheModel);
    }

    if (engine->config.ephemeral) {
        engine->dataStore = WebKit::WebsiteDataStore::createNonPersistent();
    } else {
        WTF::String baseCache = engine->cacheDir.empty()
            ? WebKit::WebsiteDataStore::defaultBaseCacheDirectory()
            : WTF::String::fromUTF8(engine->cacheDir.c_str());
        WTF::String baseData = engine->profileDir.empty()
            ? WebKit::WebsiteDataStore::defaultBaseDataDirectory()
            : WTF::String::fromUTF8(engine->profileDir.c_str());
        auto storeConfig = WebKit::WebsiteDataStoreConfiguration::createWithBaseDirectories(baseCache, baseData);
        engine->dataStore = WebKit::WebsiteDataStore::create(
            std::move(storeConfig),
            PAL::SessionID::generatePersistentSessionID());
    }

    if (!engine->processPool || !engine->dataStore) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] Failed to initialize WebProcessPool or WebsiteDataStore\n");
        return nullptr;
    }

    return engine.release();
}

ZAWRA_API void zawra_engine_destroy(ZawraEngineContext* engine)
{
    if (!engine)
        return;

    while (!engine->pages.empty()) {
        ZawraPageHandle* page = engine->pages.back();
        engine->pages.pop_back();
        if (page)
            page->engine = nullptr;
    }

    for (auto& [fd, watchId] : engine->watchedFds) {
        (void)fd;
        if (watchId)
            zawra_wtf_run_loop_unwatch_fd(nullptr, watchId);
    }
    engine->watchedFds.clear();
    engine->schemeHandlers.clear();
    engine->dataStore = nullptr;
    engine->processPool = nullptr;
    delete engine;
}

ZAWRA_API int32_t zawra_engine_pump_events(ZawraEngineContext* engine, bool may_block)
{
    if (!engine) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_pump_events called with null engine\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    zawra_wtf_run_loop_cycle_timeout(may_block ? -1 : 0);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_pump_events_timeout(ZawraEngineContext* engine, int32_t timeout_ms)
{
    if (!engine) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_pump_events_timeout called with null engine\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    zawra_wtf_run_loop_cycle_timeout(timeout_ms);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_watch_fd(ZawraEngineContext* engine, int32_t fd)
{
    if (!engine || fd < 0) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_watch_fd invalid arguments (engine=%p, fd=%d)\n",
            static_cast<void*>(engine), fd);
        return ZAWRA_ERROR_INVALID_ARG;
    }
    if (engine->watchedFds.find(fd) != engine->watchedFds.end())
        return ZAWRA_OK;

    constexpr uint32_t kZrEventReadable = 1u;
    // RunLoopGLib::addFdWatch strictly rejects null callbacks; supply an explicit
    // wake-only callback that also auto-unwatches hung-up/errored FDs so a dead
    // level-triggered FD cannot spin epoll_wait at 300k+ loop/s forever.
    static const ZawraFdWatchCallback wakeOnlyCallback = [](int32_t watchedFd, uint32_t revents, void* userdata) {
        constexpr uint32_t kZrEventError = 4u;
        constexpr uint32_t kZrEventHangup = 8u;
        if ((revents & (kZrEventError | kZrEventHangup)) == 0)
            return;
        auto* eng = static_cast<ZawraEngineContext*>(userdata);
        if (!eng)
            return;
        auto it = eng->watchedFds.find(watchedFd);
        if (it == eng->watchedFds.end())
            return;
        const uint64_t id = it->second;
        eng->watchedFds.erase(it);
        std::fprintf(stderr,
            "[ZAWRA-PAGE-API] WARN: watched fd=%d (watchId=0x%llx) reported revents=0x%x (HUP/ERR); auto-unwatching to prevent epoll spin\n",
            watchedFd, static_cast<unsigned long long>(id), revents);
        if (id)
            zawra_wtf_run_loop_unwatch_fd(nullptr, id);
    };
    uint64_t watchId = zawra_wtf_run_loop_watch_fd(nullptr, fd, kZrEventReadable, wakeOnlyCallback, engine);
    if (!watchId) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_watch_fd: zawra_wtf_run_loop_watch_fd failed for fd=%d\n", fd);
        return ZAWRA_ERROR_FAILURE;
    }
    engine->watchedFds.emplace(fd, watchId);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_unwatch_fd(ZawraEngineContext* engine, int32_t fd)
{
    if (!engine || fd < 0) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_unwatch_fd invalid arguments (engine=%p, fd=%d)\n",
            static_cast<void*>(engine), fd);
        return ZAWRA_ERROR_INVALID_ARG;
    }
    auto it = engine->watchedFds.find(fd);
    if (it != engine->watchedFds.end()) {
        if (it->second)
            zawra_wtf_run_loop_unwatch_fd(nullptr, it->second);
        engine->watchedFds.erase(it);
    }
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_wake(ZawraEngineContext* engine)
{
    if (!engine) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_wake called with null engine\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    WTF::RunLoop::currentSingleton().wakeUp();
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_set_dark_mode(ZawraEngineContext* engine, bool enabled)
{
    if (!engine) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_set_dark_mode called with null engine\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    engine->darkMode = enabled;
    engine->config.dark_mode = enabled;
    for (auto* pageHandle : engine->pages) {
        if (!pageHandle)
            continue;
        pageHandle->config.dark_mode = enabled;
        if (pageHandle->pageClient)
            pageHandle->pageClient->setDarkMode(enabled);
        if (pageHandle->page) {
            pageHandle->page->setUseColorAppearance(enabled, false);
            pageHandle->page->effectiveAppearanceDidChange();
        }
    }
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_send_memory_pressure(ZawraEngineContext* engine, int32_t is_critical)
{
    clearLastError();
    try {
        if (!engine || !engine->processPool) {
            setLastError("zawra_engine_send_memory_pressure called with null engine or processPool");
            return ZAWRA_ERROR_INVALID_ARG;
        }
#if OS(LINUX) && !OS(ANDROID)
        engine->processPool->sendMemoryPressureEvent(is_critical != 0);
        return ZAWRA_OK;
#else
        (void)is_critical;
        return ZAWRA_OK;
#endif
    } catch (const std::exception& e) {
        setLastError(e.what());
        return ZAWRA_ERROR_FAILURE;
    } catch (...) {
        setLastError("Unknown C++ exception in zawra_engine_send_memory_pressure");
        return ZAWRA_ERROR_FAILURE;
    }
}

ZAWRA_API int32_t zawra_engine_register_uri_scheme(
    ZawraEngineContext* engine,
    const char* scheme,
    bool /*is_secure*/,
    bool /*is_cors_enabled*/,
    ZawraUriSchemeHandler handler,
    void* user_data)
{
    if (!engine || !scheme || scheme[0] == '\0' || !handler) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_register_uri_scheme invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    auto bridge = ZawraURISchemeHandler::create(engine, handler, user_data);
    std::string schemeKey(scheme);
    engine->schemeHandlers[schemeKey] = bridge.ptr();

    for (auto* pageHandle : engine->pages) {
        if (pageHandle && pageHandle->page)
            pageHandle->page->setURLSchemeHandlerForScheme(bridge.get(), WTF::String::fromUTF8(scheme));
    }

    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_engine_allow_tls_certificate_for_host(
    ZawraEngineContext* engine,
    const char* host,
    void* certificate_handle)
{
    if (!engine || !engine->dataStore || !host || host[0] == '\0' || !certificate_handle) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_allow_tls_certificate_for_host invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    WebCore::CertificateInfo certCopy;
    {
        std::lock_guard<std::mutex> lock(g_registryMutex);
        auto it = g_pendingCertificates.find(certificate_handle);
        if (it == g_pendingCertificates.end() || !it->second.info) {
            std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_engine_allow_tls_certificate_for_host unknown certificate_handle=%p\n", certificate_handle);
            return ZAWRA_ERROR_INVALID_ARG;
        }
        certCopy = *it->second.info;
    }
    engine->dataStore->allowSpecificHTTPSCertificateForHost(certCopy, fromCStr(host));
    return ZAWRA_OK;
}

/* ============================================================================
 * Page Lifecycle & Viewport
 * ============================================================================ */

ZAWRA_API ZawraPageHandle* zawra_page_create(
    ZawraEngineContext* engine,
    const ZawraPageConfig* config,
    const ZawraPageCallbacks* callbacks)
{
    if (!engine || !engine->processPool || !engine->dataStore) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_create called with null/uninitialized engine\n");
        return nullptr;
    }

    auto handle = std::make_unique<ZawraPageHandle>();
    handle->engine = engine;
    if (config) {
        handle->config = *config;
        handle->width = config->width;
        handle->height = config->height;
        handle->viewportWidth = config->width;
        handle->viewportHeight = config->height;
        handle->scaleFactor = Z_PageReg_NormalizeScaleFactor(config->device_scale_factor);
        if (config->user_agent)
            handle->userAgent = config->user_agent;
    } else {
        handle->config.dark_mode = engine->darkMode;
        handle->config.enable_developer_extras = engine->config.enable_developer_extras;
        handle->config.enable_console_to_stdout = engine->config.enable_console_to_stdout;
    }
    if (handle->userAgent.empty() && !engine->defaultUserAgent.empty())
        handle->userAgent = engine->defaultUserAgent;
    if (callbacks)
        handle->callbacks = *callbacks;

    auto pageConfig = API::PageConfiguration::create();
    pageConfig->setShouldSendConsoleLogsToUIProcessForTesting(true);
    pageConfig->setProcessPool(engine->processPool.get());
    pageConfig->setWebsiteDataStore(
        handle->config.is_private
            ? WebKit::WebsiteDataStore::createNonPersistent().ptr()
            : engine->dataStore.get());

    auto preferences = WebKit::WebPreferences::create(WTF::String(), "WebKit2."_s, "WebKit2."_s);
    preferences->setDeveloperExtrasEnabled(handle->config.enable_developer_extras);
    preferences->setLogsPageMessagesToSystemConsoleEnabled(handle->config.enable_console_to_stdout);
    pageConfig->setPreferences(preferences.ptr());

    handle->userContentController = WebKit::WebUserContentControllerProxy::create();
    pageConfig->setUserContentController(handle->userContentController.get());

    handle->pageClient = std::make_unique<ZawraPageClient>(handle.get(), &handle->callbacks);
    handle->pageClient->setSize(handle->width, handle->height);
    handle->pageClient->setScaleFactor(handle->scaleFactor);
    handle->pageClient->setVisible(handle->visible);
    handle->pageClient->setFocused(handle->focused);

    handle->page = engine->processPool->createWebPage(*handle->pageClient, std::move(pageConfig));
    if (!handle->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] Failed to create WebPageProxy\n");
        return nullptr;
    }
    handle->pageClient->attachPage(handle->page.get());
    if (handle->config.dark_mode || engine->darkMode) {
        handle->config.dark_mode = true;
        handle->pageClient->setDarkMode(true);
        handle->page->setUseColorAppearance(true, false);
        handle->page->effectiveAppearanceDidChange();
    }

    handle->page->setNavigationClient(makeUniqueRef<ZawraNavigationClient>(handle.get()));
    handle->page->setUIClient(makeUnique<ZawraUIClient>(handle.get()));
    handle->page->setFindClient(makeUnique<ZawraFindClient>(handle.get()));
    handle->page->setIconLoadingClient(makeUnique<ZawraIconLoadingClient>(handle.get()));

    handle->loadObserver = ZawraPageLoadStateObserver::create(handle.get());
    handle->page->pageLoadState().addObserver(*handle->loadObserver);

    if (!handle->userAgent.empty())
        handle->page->setCustomUserAgent(WTF::String::fromUTF8(handle->userAgent.c_str()));

    double initialZoom = Z_PageReg_NormalizeZoomLevel(handle->config.initial_zoom_level);
    if (initialZoom > 0.0)
        handle->page->setPageZoomFactor(initialZoom);

    if (handle->scaleFactor > 0.0)
        handle->page->setIntrinsicDeviceScaleFactor(static_cast<float>(handle->scaleFactor));

    if (auto* drawingArea = handle->page->drawingArea(); drawingArea && handle->width > 0 && handle->height > 0)
        drawingArea->setSize(WebCore::IntSize(static_cast<int>(handle->width), static_cast<int>(handle->height)));
    handle->page->activityStateDidChange(computeActivityState(handle->visible, handle->focused));
    handle->page->launchInitialProcessIfNecessary();

    for (const auto& [scheme, handler] : engine->schemeHandlers) {
        if (handler)
            handle->page->setURLSchemeHandlerForScheme(*handler, WTF::String::fromUTF8(scheme.c_str()));
    }

    ZawraPageHandle* raw = handle.release();
    engine->pages.push_back(raw);
    return raw;
}

ZAWRA_API void zawra_page_destroy(ZawraPageHandle* page)
{
    if (!page)
        return;

    if (page->alive)
        page->alive->store(false);

    if (page->loadObserver) {
        if (page->page)
            page->page->pageLoadState().removeObserver(*page->loadObserver);
        page->loadObserver->detach();
        page->loadObserver = nullptr;
    }

    std::vector<std::unique_ptr<PendingPermission>> permissionsToDeny;
    std::vector<std::unique_ptr<PendingAuth>> authsToCancel;
    {
        std::lock_guard<std::mutex> lock(g_registryMutex);
        Z_PageReg_RemoveDownloadsForPage(reinterpret_cast<uint64_t>(page));
        Z_PageReg_RemovePermissionsForPage(reinterpret_cast<uintptr_t>(page));
        Z_PageReg_RemoveAuthsForPage(reinterpret_cast<uintptr_t>(page));

        for (auto it = g_downloads.begin(); it != g_downloads.end();) {
            if (it->second.page == page)
                it = g_downloads.erase(it);
            else
                ++it;
        }
        for (auto it = g_pendingPermissions.begin(); it != g_pendingPermissions.end();) {
            if (it->second && it->second->page == page) {
                permissionsToDeny.push_back(std::move(it->second));
                it = g_pendingPermissions.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = g_pendingAuths.begin(); it != g_pendingAuths.end();) {
            if (it->second && it->second->page == page) {
                authsToCancel.push_back(std::move(it->second));
                it = g_pendingAuths.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = g_pendingCertificates.begin(); it != g_pendingCertificates.end();) {
            if (it->second.page == page)
                it = g_pendingCertificates.erase(it);
            else
                ++it;
        }
    }

    for (auto& pending : permissionsToDeny) {
        if (pending && pending->resolve)
            pending->resolve(false);
    }
    for (auto& pending : authsToCancel) {
        if (pending && pending->challenge)
            pending->challenge->listener().completeChallenge(WebKit::AuthenticationChallengeDisposition::Cancel, { });
    }

    if (page->engine) {
        auto& pages = page->engine->pages;
        pages.erase(std::remove(pages.begin(), pages.end(), page), pages.end());
        page->engine = nullptr;
    }

    if (page->inspectorChannel) {
        if (page->inspectorConnected && page->page)
            page->page->inspectorController().disconnectFrontend(*page->inspectorChannel);
        page->inspectorChannel->detach();
        page->inspectorChannel = nullptr;
        page->inspectorConnected = false;
    }

    if (page->pageClient)
        page->pageClient->attachPage(nullptr);
    if (page->page) {
        page->page->close();
        page->page = nullptr;
    }
    page->pageClient = nullptr;
    page->userContentController = nullptr;
    delete page;
}

ZAWRA_API int32_t zawra_page_set_callbacks(
    ZawraPageHandle* page,
    const ZawraPageCallbacks* callbacks)
{
    if (!page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_set_callbacks called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    if (callbacks)
        page->callbacks = *callbacks;
    else
        page->callbacks = ZawraPageCallbacks { };
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_resize(ZawraPageHandle* page, uint32_t width, uint32_t height)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_resize called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    page->width = width;
    page->height = height;
    page->viewportWidth = width;
    page->viewportHeight = height;
    page->config.width = width;
    page->config.height = height;

    if (page->pageClient)
        page->pageClient->setSize(width, height);

    if (Z_PageReg_ShouldUpdateScale(page->config.device_scale_factor, page->scaleFactor)) {
        page->scaleFactor = page->config.device_scale_factor;
        if (page->pageClient)
            page->pageClient->setScaleFactor(page->scaleFactor);
        page->page->setIntrinsicDeviceScaleFactor(static_cast<float>(page->scaleFactor));
    }

    if (auto* drawingArea = page->page->drawingArea())
        drawingArea->setSize(WebCore::IntSize(static_cast<int>(width), static_cast<int>(height)));
    page->page->activityStateDidChange(computeActivityState(page->visible, page->focused));
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_set_visible(ZawraPageHandle* page, bool visible)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_set_visible called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    const bool wasVisible = page->visible;
    uint32_t diffMask = Z_PageReg_DiffActivityStateMask(page->visible, page->focused, visible, page->focused);
    page->visible = visible;
    if (page->pageClient)
        page->pageClient->setVisible(visible);
    if (diffMask) {
        auto changedState = activityStateFromMask(diffMask);
        page->page->activityStateDidChange(changedState);
    }
    if (wasVisible != visible) {
        if (!visible) {
            if (!page->page->isPlayingAudio())
                page->page->suspendAllMediaPlayback([] { });
        } else {
            page->page->resumeAllMediaPlayback([] { });
        }
    }
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_set_focus(ZawraPageHandle* page, bool focused)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_set_focus called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    uint32_t diffMask = Z_PageReg_DiffActivityStateMask(page->visible, page->focused, page->visible, focused);
    page->focused = focused;
    if (page->pageClient)
        page->pageClient->setFocused(focused);
    if (diffMask) {
        auto changedState = activityStateFromMask(diffMask);
        page->page->activityStateDidChange(changedState);
    }
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_set_subsurface_position(ZawraPageHandle* page, int32_t x, int32_t y)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_set_subsurface_position called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->subsurfaceX = x;
    page->subsurfaceY = y;
    if (page->pageClient)
        page->pageClient->setPosition(x, y);
    if (auto* drawingArea = page->page->drawingArea())
        drawingArea->setSize(WebCore::IntSize(static_cast<int>(page->width), static_cast<int>(page->height)));
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_set_zoom(ZawraPageHandle* page, double zoom_level)
{
    double normalized = Z_PageReg_NormalizeZoomLevel(zoom_level);
    if (!page || !page->page || normalized <= 0.0) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_set_zoom invalid arguments (zoom=%f)\n", zoom_level);
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->setPageZoomFactor(normalized);
    return ZAWRA_OK;
}

ZAWRA_API double zawra_page_get_zoom(const ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_get_zoom called with null page\n");
        return 1.0;
    }
    return page->page->pageZoomFactor();
}

/* ============================================================================
 * Navigation & Metadata
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_load_uri(ZawraPageHandle* page, const char* uri)
{
    if (!page || !page->page || !uri || uri[0] == '\0') {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_load_uri invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    URL targetUrl({ }, fromCStr(uri));
    if (!targetUrl.isValid()) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_load_uri invalid URL: %s\n", uri);
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->loadRequest(std::move(targetUrl));
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_load_html(
    ZawraPageHandle* page,
    const char* html,
    const char* base_uri)
{
    if (!page || !page->page || !html) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_load_html invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    auto htmlLen = std::strlen(html);
    auto buffer = WebCore::SharedBuffer::create(
        std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(html), htmlLen));
    WTF::String base = base_uri ? fromCStr(base_uri) : WTF::String::fromLatin1("about:blank");
    page->page->loadData(std::move(buffer), "text/html"_s, "UTF-8"_s, base);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_reload(ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_reload called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->reload({ });
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_reload_bypass_cache(ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_reload_bypass_cache called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->reload(WebCore::ReloadOption::FromOrigin);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_stop(ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_stop called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->stopLoading();
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_go_back(ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_go_back called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->goBack();
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_go_forward(ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_go_forward called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->goForward();
    return ZAWRA_OK;
}

ZAWRA_API bool zawra_page_can_go_back(const ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_can_go_back called with null page handle\n");
        return false;
    }
    return page->page->backForwardList().backItem() != nullptr;
}

ZAWRA_API bool zawra_page_can_go_forward(const ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_can_go_forward called with null page handle\n");
        return false;
    }
    return page->page->backForwardList().forwardItem() != nullptr;
}

ZAWRA_API const char* zawra_page_get_uri(const ZawraPageHandle* page)
{
    if (!page || !page->page)
        return "";
    page->cachedUri = toStdString(page->page->pageLoadState().activeURL().string());
    return page->cachedUri.c_str();
}

ZAWRA_API const char* zawra_page_get_title(const ZawraPageHandle* page)
{
    if (!page || !page->page)
        return "";
    page->cachedTitle = toStdString(page->page->pageLoadState().title());
    return page->cachedTitle.c_str();
}

ZAWRA_API double zawra_page_get_estimated_progress(const ZawraPageHandle* page)
{
    if (!page || !page->page)
        return 0.0;
    return page->page->pageLoadState().estimatedProgress();
}

/* ============================================================================
 * Find in Page
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_find_in_page(
    ZawraPageHandle* page,
    const char* query,
    uint32_t options,
    uint32_t max_match_count)
{
    if (!page || !page->page || !query) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_find_in_page invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->activeFindQuery = query;
    page->activeFindOptions = options;
    page->activeFindMaxMatches = max_match_count;
    page->page->findString(fromCStr(query), toWebKitFindOptions(options), max_match_count);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_find_next(ZawraPageHandle* page)
{
    if (!page || !page->page || page->activeFindQuery.empty()) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_find_next called without active query\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    uint32_t opts = Z_PageReg_AdjustFindOptions(page->activeFindOptions, false);
    page->page->findString(fromCStr(page->activeFindQuery.c_str()), toWebKitFindOptions(opts), page->activeFindMaxMatches);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_find_prev(ZawraPageHandle* page)
{
    if (!page || !page->page || page->activeFindQuery.empty()) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_find_prev called without active query\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    uint32_t opts = Z_PageReg_AdjustFindOptions(page->activeFindOptions, true);
    page->page->findString(fromCStr(page->activeFindQuery.c_str()), toWebKitFindOptions(opts), page->activeFindMaxMatches);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_find_finish(ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_find_finish called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->activeFindQuery.clear();
    page->page->hideFindUI();
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_find_count_matches(
    ZawraPageHandle* page,
    const char* query,
    uint32_t options,
    uint32_t max_match_count)
{
    if (!page || !page->page || !query) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_find_count_matches invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->countStringMatches(fromCStr(query), toWebKitFindOptions(options), max_match_count);
    return ZAWRA_OK;
}

/* ============================================================================
 * JavaScript, Printing, Editing & DevTools
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_run_javascript(
    ZawraPageHandle* page,
    const char* script,
    int64_t script_len,
    ZawraJsEvalCallback callback,
    void* user_data)
{
    if (!page || !page->page || !script) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_run_javascript invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    WTF::String source = (script_len >= 0)
        ? WTF::String::fromUTF8(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(script), static_cast<size_t>(script_len)))
        : fromCStr(script);

    auto transferSource = IPC::TransferString::create(source);
    if (!transferSource) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_run_javascript: IPC::TransferString::create failed\n");
        return ZAWRA_ERROR_FAILURE;
    }

    WebKit::RunJavaScriptParameters params {
        std::move(*transferSource),
        JSC::SourceTaintedOrigin::Untainted,
        URL(),
        static_cast<WebCore::RunAsAsyncFunction>(false),
        std::nullopt,
        static_cast<WebCore::ForceUserGesture>(false),
        static_cast<WebCore::RemoveTransientActivation>(false)
    };

    auto& world = API::ContentWorld::pageContentWorldSingleton();
    bool wantsResult = callback != nullptr;
    auto alive = page->alive;
    page->page->runJavaScriptInFrameInScriptWorld(
        std::move(params),
        std::nullopt,
        world,
        wantsResult,
        [alive, page, callback, user_data](Expected<WebKit::JavaScriptEvaluationResult, std::optional<WebCore::ExceptionDetails>>&& result) {
            if (!alive || !alive->load() || !callback)
                return;
            if (result) {
                auto text = toStdString(result.value().toString());
                callback(page, text.c_str(), nullptr, user_data);
            } else {
                std::string errMsg = result.error()
                    ? toStdString(result.error()->message)
                    : std::string("JavaScript evaluation failed");
                callback(page, nullptr, errMsg.c_str(), user_data);
            }
        });

    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_print_to_pdf(
    ZawraPageHandle* page,
    const char* output_path,
    ZawraPrintCallback callback,
    void* user_data)
{
    if (!page || !page->page || !output_path || output_path[0] == '\0') {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_print_to_pdf invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_print_to_pdf not yet wired for headless WPE target (%s)\n", output_path);
    if (callback)
        callback(page, ZAWRA_ERROR_FAILURE, output_path, "PDF printing not implemented in flat WPE bridge", user_data);
    return ZAWRA_ERROR_FAILURE;
}

ZAWRA_API int32_t zawra_page_execute_editing_command(
    ZawraPageHandle* page,
    const char* command)
{
    if (!page || !page->page || !command || command[0] == '\0') {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_execute_editing_command invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->page->executeEditCommand(fromCStr(command));
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_abi_verify(uint32_t abi_version, size_t callbacks_size)
{
    clearLastError();
    try {
        if (abi_version != ZAWRA_PAGE_API_VERSION) {
            setLastError("ABI version mismatch");
            return ZAWRA_ERROR_INVALID_ARG;
        }
        if (callbacks_size != sizeof(ZawraPageCallbacks)) {
            setLastError("ZawraPageCallbacks size mismatch");
            return ZAWRA_ERROR_INVALID_ARG;
        }
        return ZAWRA_OK;
    } catch (const std::exception& e) {
        setLastError(e.what());
        return ZAWRA_ERROR_FAILURE;
    } catch (...) {
        setLastError("Unknown C++ exception in zawra_page_abi_verify");
        return ZAWRA_ERROR_FAILURE;
    }
}

ZAWRA_API const char* zawra_page_last_error(void)
{
    return g_lastError.c_str();
}

ZAWRA_API int32_t zawra_page_open_inspector(ZawraPageHandle* page)
{
    clearLastError();
    try {
        if (!page || !page->page) {
            setLastError("zawra_page_open_inspector called with null page");
            std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_open_inspector called with null page\n");
            return ZAWRA_ERROR_INVALID_ARG;
        }
        if (!page->page->inspector()) {
            setLastError("WebInspectorUIProxy unavailable for page");
            std::fprintf(stderr, "[ZAWRA-PAGE-API] WebInspectorUIProxy unavailable for page\n");
            return ZAWRA_ERROR_FAILURE;
        }
        page->page->inspector()->show();
        return ZAWRA_OK;
    } catch (const std::exception& e) {
        setLastError(e.what());
        return ZAWRA_ERROR_FAILURE;
    } catch (...) {
        setLastError("Unknown C++ exception in zawra_page_open_inspector");
        return ZAWRA_ERROR_FAILURE;
    }
}

ZAWRA_API int32_t zawra_page_inspector_connect(ZawraPageHandle* page)
{
    clearLastError();
    try {
        if (!page || !page->page) {
            setLastError("zawra_page_inspector_connect called with null page");
            return ZAWRA_ERROR_INVALID_ARG;
        }
        if (page->inspectorConnected && page->inspectorChannel)
            return ZAWRA_OK;
        page->inspectorChannel = std::make_unique<ZawraInspectorFrontendChannel>(page);
        page->inspectorConnected = true;
        page->page->inspectorController().connectFrontend(*page->inspectorChannel);
        return ZAWRA_OK;
    } catch (const std::exception& e) {
        if (page && page->inspectorChannel) {
            if (page->inspectorConnected && page->page)
                page->page->inspectorController().disconnectFrontend(*page->inspectorChannel);
            page->inspectorChannel->detach();
            page->inspectorChannel = nullptr;
        }
        if (page)
            page->inspectorConnected = false;
        setLastError(e.what());
        return ZAWRA_ERROR_FAILURE;
    } catch (...) {
        if (page && page->inspectorChannel) {
            if (page->inspectorConnected && page->page)
                page->page->inspectorController().disconnectFrontend(*page->inspectorChannel);
            page->inspectorChannel->detach();
            page->inspectorChannel = nullptr;
        }
        if (page)
            page->inspectorConnected = false;
        setLastError("Unknown C++ exception in zawra_page_inspector_connect");
        return ZAWRA_ERROR_FAILURE;
    }
}

ZAWRA_API int32_t zawra_page_inspector_disconnect(ZawraPageHandle* page)
{
    clearLastError();
    try {
        if (!page) {
            setLastError("zawra_page_inspector_disconnect called with null page");
            return ZAWRA_ERROR_INVALID_ARG;
        }
        if (!page->inspectorChannel) {
            page->inspectorConnected = false;
            return ZAWRA_OK;
        }
        if (page->inspectorConnected && page->page)
            page->page->inspectorController().disconnectFrontend(*page->inspectorChannel);
        page->inspectorChannel->detach();
        page->inspectorChannel = nullptr;
        page->inspectorConnected = false;
        return ZAWRA_OK;
    } catch (const std::exception& e) {
        setLastError(e.what());
        return ZAWRA_ERROR_FAILURE;
    } catch (...) {
        setLastError("Unknown C++ exception in zawra_page_inspector_disconnect");
        return ZAWRA_ERROR_FAILURE;
    }
}

ZAWRA_API int32_t zawra_page_inspector_send_message(
    ZawraPageHandle* page,
    const char* json,
    size_t len)
{
    clearLastError();
    try {
        if (!page || !page->page || !json || len == 0) {
            setLastError("zawra_page_inspector_send_message invalid arguments");
            return ZAWRA_ERROR_INVALID_ARG;
        }
        if (!page->inspectorConnected || !page->inspectorChannel) {
            setLastError("Inspector frontend channel not connected");
            return ZAWRA_ERROR_FAILURE;
        }
        page->page->inspectorController().dispatchMessageFromFrontend(
            WTF::String::fromUTF8(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(json), len)));
        return ZAWRA_OK;
    } catch (const std::exception& e) {
        setLastError(e.what());
        return ZAWRA_ERROR_FAILURE;
    } catch (...) {
        setLastError("Unknown C++ exception in zawra_page_inspector_send_message");
        return ZAWRA_ERROR_FAILURE;
    }
}

/* ============================================================================
 * Input Forwarding
 * ============================================================================ */

struct MappedWebKey {
    WTF::String text;
    WTF::String unmodifiedText;
    WTF::String key;
    WTF::String code;
    WTF::String keyIdentifier;
    int windowsVirtualKeyCode { 0 };
};

static MappedWebKey mapXkbKeysymToWebKey(uint32_t keysym, bool isKeyDown)
{
    auto makeSpecial = [](const char* textOnDown, const char* key, const char* code, const char* keyId, int vk, bool down) -> MappedWebKey {
        WTF::String text = down && textOnDown && textOnDown[0] ? WTF::String::fromLatin1(textOnDown) : WTF::String();
        return {
            text,
            text,
            WTF::String::fromLatin1(key),
            WTF::String::fromLatin1(code),
            WTF::String::fromLatin1(keyId),
            vk
        };
    };

    switch (keysym) {
    case 0xff08: return makeSpecial("", "Backspace", "Backspace", "U+0008", 0x08, isKeyDown);
    case 0xff0d:
    case 0xff0a: return makeSpecial("\r", "Enter", "Enter", "Enter", 0x0D, isKeyDown);
    case 0xff8d: return makeSpecial("\r", "Enter", "NumpadEnter", "Enter", 0x0D, isKeyDown);
    case 0xff09:
    case 0xfe20: return makeSpecial("", "Tab", "Tab", "U+0009", 0x09, isKeyDown);
    case 0xff1b: return makeSpecial("", "Escape", "Escape", "U+001B", 0x1B, isKeyDown);
    case 0xffff: return makeSpecial("", "Delete", "Delete", "U+007F", 0x2E, isKeyDown);
    case 0xff63: return makeSpecial("", "Insert", "Insert", "Insert", 0x2D, isKeyDown);
    case 0xff51: return makeSpecial("", "ArrowLeft", "ArrowLeft", "Left", 0x25, isKeyDown);
    case 0xff52: return makeSpecial("", "ArrowUp", "ArrowUp", "Up", 0x26, isKeyDown);
    case 0xff53: return makeSpecial("", "ArrowRight", "ArrowRight", "Right", 0x27, isKeyDown);
    case 0xff54: return makeSpecial("", "ArrowDown", "ArrowDown", "Down", 0x28, isKeyDown);
    case 0xff50: return makeSpecial("", "Home", "Home", "Home", 0x24, isKeyDown);
    case 0xff57: return makeSpecial("", "End", "End", "End", 0x23, isKeyDown);
    case 0xff55: return makeSpecial("", "PageUp", "PageUp", "PageUp", 0x21, isKeyDown);
    case 0xff56: return makeSpecial("", "PageDown", "PageDown", "PageDown", 0x22, isKeyDown);
    case 0xffe1: return makeSpecial("", "Shift", "ShiftLeft", "Shift", 0x10, isKeyDown);
    case 0xffe2: return makeSpecial("", "Shift", "ShiftRight", "Shift", 0x10, isKeyDown);
    case 0xffe3: return makeSpecial("", "Control", "ControlLeft", "Control", 0x11, isKeyDown);
    case 0xffe4: return makeSpecial("", "Control", "ControlRight", "Control", 0x11, isKeyDown);
    case 0xffe9: return makeSpecial("", "Alt", "AltLeft", "Alt", 0x12, isKeyDown);
    case 0xffea: return makeSpecial("", "Alt", "AltRight", "Alt", 0x12, isKeyDown);
    case 0xffeb: return makeSpecial("", "Meta", "MetaLeft", "Meta", 0x5B, isKeyDown);
    case 0xffec: return makeSpecial("", "Meta", "MetaRight", "Meta", 0x5C, isKeyDown);
    case 0xffe5: return makeSpecial("", "CapsLock", "CapsLock", "CapsLock", 0x14, isKeyDown);
    default:
        break;
    }

    if (keysym >= 0xffbe && keysym <= 0xffc9) {
        char fBuf[4];
        std::snprintf(fBuf, sizeof(fBuf), "F%u", keysym - 0xffbe + 1);
        WTF::String fStr = WTF::String::fromLatin1(fBuf);
        return { WTF::String(), WTF::String(), fStr, fStr, fStr, static_cast<int>(0x70 + (keysym - 0xffbe)) };
    }

    if (keysym >= 0x20 && keysym <= 0x7E) {
        char ch = static_cast<char>(keysym);
        char asciiBuf[2] = { ch, '\0' };
        WTF::String key = WTF::String::fromLatin1(asciiBuf);
        WTF::String text = isKeyDown ? key : WTF::String();

        char idBuf[8];
        std::snprintf(idBuf, sizeof(idBuf), "U+%04X", keysym);
        WTF::String keyId = WTF::String::fromLatin1(idBuf);

        WTF::String code;
        int vk = 0;
        if (ch == ' ') {
            code = WTF::String::fromLatin1("Space");
            vk = 0x20;
        } else if (ch >= 'a' && ch <= 'z') {
            char upper = static_cast<char>(ch - 'a' + 'A');
            char codeBuf[5] = { 'K', 'e', 'y', upper, '\0' };
            code = WTF::String::fromLatin1(codeBuf);
            vk = static_cast<int>(upper);
        } else if (ch >= 'A' && ch <= 'Z') {
            char codeBuf[5] = { 'K', 'e', 'y', ch, '\0' };
            code = WTF::String::fromLatin1(codeBuf);
            vk = static_cast<int>(ch);
        } else if (ch >= '0' && ch <= '9') {
            char codeBuf[7] = { 'D', 'i', 'g', 'i', 't', ch, '\0' };
            code = WTF::String::fromLatin1(codeBuf);
            vk = static_cast<int>(ch);
        } else {
            switch (ch) {
            case '!': code = WTF::String::fromLatin1("Digit1"); vk = '1'; break;
            case '@': code = WTF::String::fromLatin1("Digit2"); vk = '2'; break;
            case '#': code = WTF::String::fromLatin1("Digit3"); vk = '3'; break;
            case '$': code = WTF::String::fromLatin1("Digit4"); vk = '4'; break;
            case '%': code = WTF::String::fromLatin1("Digit5"); vk = '5'; break;
            case '^': code = WTF::String::fromLatin1("Digit6"); vk = '6'; break;
            case '&': code = WTF::String::fromLatin1("Digit7"); vk = '7'; break;
            case '*': code = WTF::String::fromLatin1("Digit8"); vk = '8'; break;
            case '(': code = WTF::String::fromLatin1("Digit9"); vk = '9'; break;
            case ')': code = WTF::String::fromLatin1("Digit0"); vk = '0'; break;
            case '-': case '_': code = WTF::String::fromLatin1("Minus"); vk = 0xBD; break;
            case '=': case '+': code = WTF::String::fromLatin1("Equal"); vk = 0xBB; break;
            case '[': case '{': code = WTF::String::fromLatin1("BracketLeft"); vk = 0xDB; break;
            case ']': case '}': code = WTF::String::fromLatin1("BracketRight"); vk = 0xDD; break;
            case '\\': case '|': code = WTF::String::fromLatin1("Backslash"); vk = 0xDC; break;
            case ';': case ':': code = WTF::String::fromLatin1("Semicolon"); vk = 0xBA; break;
            case '\'': case '"': code = WTF::String::fromLatin1("Quote"); vk = 0xDE; break;
            case '`': case '~': code = WTF::String::fromLatin1("Backquote"); vk = 0xC0; break;
            case ',': case '<': code = WTF::String::fromLatin1("Comma"); vk = 0xBC; break;
            case '.': case '>': code = WTF::String::fromLatin1("Period"); vk = 0xBE; break;
            case '/': case '?': code = WTF::String::fromLatin1("Slash"); vk = 0xBF; break;
            default: code = keyId; vk = static_cast<int>(keysym); break;
            }
        }
        return { text, text, key, code, keyId, vk };
    }

    WTF::String fallback = WTF::String::number(keysym);
    return { WTF::String(), WTF::String(), fallback, fallback, fallback, static_cast<int>(keysym) };
}

static const char* editCommandForCtrlShortcut(uint32_t keysym, uint32_t modifiers, bool isKeyDown)
{
    if (!isKeyDown)
        return nullptr;
    if ((modifiers & ZAWRA_MOD_CTRL) == 0 || (modifiers & (ZAWRA_MOD_ALT | ZAWRA_MOD_META)) != 0)
        return nullptr;

    const bool shift = (modifiers & ZAWRA_MOD_SHIFT) != 0;
    uint32_t lower = keysym;
    if (lower >= 'A' && lower <= 'Z')
        lower = lower - 'A' + 'a';

    switch (lower) {
    case 'v': return shift ? nullptr : "Paste";
    case 'c': return shift ? nullptr : "Copy";
    case 'x': return shift ? nullptr : "Cut";
    case 'a': return shift ? nullptr : "SelectAll";
    case 'z': return shift ? "Redo" : "Undo";
    case 'y': return shift ? nullptr : "Redo";
    default: return nullptr;
    }
}

ZAWRA_API int32_t zawra_page_send_key_event(
    ZawraPageHandle* page,
    uint32_t keycode,
    ZawraKeyEventState state,
    uint32_t modifiers,
    uint32_t time_ms)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_send_key_event called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    int32_t mappedState = Z_PageReg_MapKeyEventType(static_cast<uint32_t>(state));
    if (mappedState < 0) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_send_key_event invalid state=%d\n", static_cast<int>(state));
        return ZAWRA_ERROR_INVALID_ARG;
    }
    bool isKeyDown = (mappedState == 1);
    WebKit::WebEventType eventType = isKeyDown
        ? WebKit::WebEventType::KeyDown
        : WebKit::WebEventType::KeyUp;

    MappedWebKey mapped = mapXkbKeysymToWebKey(keycode, isKeyDown);
    if ((modifiers & (ZAWRA_MOD_CTRL | ZAWRA_MOD_ALT | ZAWRA_MOD_META)) != 0) {
        mapped.text = WTF::String();
        mapped.unmodifiedText = WTF::String();
    }
    auto timestamp = MonotonicTime::fromRawSeconds(static_cast<double>(time_ms) / 1000.0);

#if USE(LIBWPE) || ENABLE(WPE_PLATFORM)
    WebKit::WebKeyboardEvent webEvent(
        WebKit::WebEvent(eventType, toWebEventModifiers(modifiers), timestamp),
        mapped.text,
        mapped.key,
        mapped.code,
        mapped.keyIdentifier,
        mapped.windowsVirtualKeyCode,
        static_cast<int>(keycode),
        false /* handledByInputMethod */,
        std::nullopt /* preeditUnderlines */,
        std::nullopt /* preeditSelectionRange */,
        false /* isAutoRepeat */,
        false /* isKeypad */);
#else
    WebKit::WebKeyboardEvent webEvent(
        WebKit::WebEvent(eventType, toWebEventModifiers(modifiers), timestamp),
        mapped.text,
        mapped.unmodifiedText,
        mapped.key,
        mapped.code,
        mapped.keyIdentifier,
        mapped.windowsVirtualKeyCode,
        static_cast<int>(keycode),
        static_cast<int>(keycode),
        false /* isAutoRepeat */,
        false /* isKeypad */,
        false /* isSystemKey */);
#endif
    WebKit::NativeWebKeyboardEvent nativeEvent(WTF::move(webEvent));
    page->page->handleKeyboardEvent(nativeEvent);

    if (const char* editCommand = editCommandForCtrlShortcut(keycode, modifiers, isKeyDown))
        page->page->executeEditCommand(fromCStr(editCommand));

    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_send_pointer_event(
    ZawraPageHandle* page,
    ZawraPointerEventKind kind,
    double x,
    double y,
    uint32_t button,
    uint32_t modifiers,
    uint32_t time_ms)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_send_pointer_event called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    struct PointerState {
        unsigned short pressedButtons { 0 };
        uint32_t lastClickTimeMs { 0 };
        uint32_t lastClickButton { 0 };
        double lastClickX { 0.0 };
        double lastClickY { 0.0 };
        int clickCount { 0 };
    };
    static std::unordered_map<ZawraPageHandle*, PointerState> s_pointerStates;
    PointerState& pstate = s_pointerStates[page];

    WebKit::WebEventType eventType = WebKit::WebEventType::MouseMove;
    WebKit::WebMouseEventButton eventButton = toWebMouseEventButton(button);
    unsigned short eventButtons = 0;
    int clickCount = 0;
    switch (kind) {
    case ZAWRA_POINTER_MOVE:
        eventType = WebKit::WebEventType::MouseMove;
        eventButtons = pstate.pressedButtons;
        if (eventButtons & 1)
            eventButton = WebKit::WebMouseEventButton::Left;
        else if (eventButtons & 2)
            eventButton = WebKit::WebMouseEventButton::Right;
        else if (eventButtons & 4)
            eventButton = WebKit::WebMouseEventButton::Middle;
        break;
    case ZAWRA_POINTER_BUTTON_DOWN: {
        eventType = WebKit::WebEventType::MouseDown;
        pstate.pressedButtons |= toWebMouseEventButtons(button, kind);
        eventButtons = pstate.pressedButtons;
        const bool withinTime = (time_ms >= pstate.lastClickTimeMs) && ((time_ms - pstate.lastClickTimeMs) <= 400);
        const bool withinDist = std::abs(x - pstate.lastClickX) <= 4.0 && std::abs(y - pstate.lastClickY) <= 4.0;
        if (button == pstate.lastClickButton && withinTime && withinDist && pstate.clickCount < 3)
            pstate.clickCount += 1;
        else
            pstate.clickCount = 1;
        pstate.lastClickTimeMs = time_ms;
        pstate.lastClickButton = button;
        pstate.lastClickX = x;
        pstate.lastClickY = y;
        clickCount = pstate.clickCount;
        break;
    }
    case ZAWRA_POINTER_BUTTON_UP:
        eventType = WebKit::WebEventType::MouseUp;
        pstate.pressedButtons &= ~toWebMouseEventButtons(button, ZAWRA_POINTER_BUTTON_DOWN);
        eventButtons = pstate.pressedButtons;
        clickCount = pstate.clickCount > 0 ? pstate.clickCount : 1;
        break;
    case ZAWRA_POINTER_SCROLL:
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_send_pointer_event received ZAWRA_POINTER_SCROLL; use zawra_page_send_scroll_event\n");
        return ZAWRA_ERROR_INVALID_ARG;
    default:
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_send_pointer_event invalid kind=%d\n", static_cast<int>(kind));
        return ZAWRA_ERROR_INVALID_ARG;
    }

    WebCore::DoublePoint position(x, y);
    auto timestamp = MonotonicTime::fromRawSeconds(static_cast<double>(time_ms) / 1000.0);

    WebKit::WebMouseEvent webEvent(
        WebKit::WebEvent(eventType, toWebEventModifiers(modifiers), timestamp),
        eventButton,
        eventButtons,
        position,
        position,
        0.0f /* deltaX */,
        0.0f /* deltaY */,
        0.0f /* deltaZ */,
        clickCount,
        0.0 /* force */,
        WebKit::WebEventInputSource::UserDriven);
    WebKit::NativeWebMouseEvent nativeEvent(WTF::move(webEvent));
    page->page->handleMouseEvent(nativeEvent);
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_send_scroll_event(
    ZawraPageHandle* page,
    double x,
    double y,
    double delta_x,
    double delta_y,
    uint32_t /*source*/,
    uint32_t time_ms,
    bool is_stop)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_send_scroll_event called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    WebCore::IntPoint position(static_cast<int>(x), static_cast<int>(y));
    WebCore::FloatSize delta(static_cast<float>(delta_x), static_cast<float>(delta_y));
    WebCore::FloatSize wheelTicks(delta.width() / 120.0f, delta.height() / 120.0f);
    auto timestamp = MonotonicTime::fromRawSeconds(static_cast<double>(time_ms) / 1000.0);
    auto phase = is_stop
        ? WebKit::WebWheelEvent::Phase::Ended
        : WebKit::WebWheelEvent::Phase::Changed;

#if PLATFORM(GTK) || USE(LIBWPE) || ENABLE(WPE_PLATFORM)
    WebKit::WebWheelEvent webEvent(
        WebKit::WebEvent(WebKit::WebEventType::Wheel, { }, timestamp),
        position,
        position,
        delta,
        wheelTicks,
        WebKit::WebWheelEvent::Granularity::ScrollByPixelWheelEvent,
        phase,
        WebKit::WebWheelEvent::Phase::None,
        true /* hasPreciseScrollingDeltas */);
#else
    WebKit::WebWheelEvent webEvent(
        WebKit::WebEvent(WebKit::WebEventType::Wheel, { }, timestamp),
        position,
        position,
        delta,
        wheelTicks,
        WebKit::WebWheelEvent::Granularity::ScrollByPixelWheelEvent);
#endif
    WebKit::NativeWebWheelEvent nativeEvent(WTF::move(webEvent));
    page->page->handleNativeWheelEvent(nativeEvent);
    return ZAWRA_OK;
}

/* ============================================================================
 * Audio Control
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_set_muted(ZawraPageHandle* page, bool muted)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_set_muted called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    WebCore::MediaProducer::MutedStateFlags flags;
    if (muted)
        flags.add(WebCore::MediaProducer::MutedState::AudioIsMuted);
    page->page->setMuted(flags);
    return ZAWRA_OK;
}

ZAWRA_API bool zawra_page_get_muted(const ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_get_muted called with null page\n");
        return false;
    }
    return page->page->isAudioMuted();
}

ZAWRA_API bool zawra_page_is_playing_audio(const ZawraPageHandle* page)
{
    if (!page || !page->page) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_is_playing_audio called with null page\n");
        return false;
    }
    return page->page->isPlayingAudio();
}

/* ============================================================================
 * Userscripts & Userstyles
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_add_userscript(
    ZawraPageHandle* page,
    const ZawraUserScriptSpec* spec)
{
    if (!page || !page->userContentController || !spec || !spec->source) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_add_userscript invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }

    WTF::String source = (spec->source_len > 0)
        ? WTF::String::fromUTF8(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(spec->source), spec->source_len))
        : fromCStr(spec->source);

    Vector<WTF::String> allowList;
    if (spec->allow_patterns) {
        for (size_t i = 0; i < spec->allow_pattern_count; ++i) {
            if (spec->allow_patterns[i])
                allowList.append(fromCStr(spec->allow_patterns[i]));
        }
    }

    Vector<WTF::String> excludeList;
    if (spec->exclude_patterns) {
        for (size_t i = 0; i < spec->exclude_pattern_count; ++i) {
            if (spec->exclude_patterns[i])
                excludeList.append(fromCStr(spec->exclude_patterns[i]));
        }
    }

    auto frames = spec->top_frame_only
        ? WebCore::UserContentInjectedFrames::InjectInTopFrameOnly
        : WebCore::UserContentInjectedFrames::InjectInAllFrames;

    auto& world = API::ContentWorld::pageContentWorldSingleton();

    if (spec->kind == ZAWRA_USER_SCRIPT_JS) {
        auto injectionTime = (spec->injection_time == ZAWRA_USER_SCRIPT_DOCUMENT_END)
            ? WebCore::UserScriptInjectionTime::DocumentEnd
            : WebCore::UserScriptInjectionTime::DocumentStart;
        auto userScript = WebCore::UserScript(
            std::move(source),
            URL(),
            std::move(allowList),
            std::move(excludeList),
            injectionTime,
            frames,
            WebCore::UserContentMatchParentFrame::Never);
        page->userContentController->addUserScript(API::UserScript::create(std::move(userScript), world), static_cast<WebKit::InjectUserScriptImmediately>(false));
    } else if (spec->kind == ZAWRA_USER_SCRIPT_CSS) {
        auto userStyleSheet = WebCore::UserStyleSheet(
            std::move(source),
            URL(),
            std::move(allowList),
            std::move(excludeList),
            frames,
            WebCore::UserContentMatchParentFrame::Never,
            WebCore::UserStyleLevel::User);
        page->userContentController->addUserStyleSheet(API::UserStyleSheet::create(std::move(userStyleSheet), world));
    } else {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] Unknown ZawraUserScriptKind %d\n", static_cast<int>(spec->kind));
        return ZAWRA_ERROR_INVALID_ARG;
    }

    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_page_clear_userscripts(ZawraPageHandle* page)
{
    if (!page || !page->userContentController) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_clear_userscripts called with null page\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    page->userContentController->removeAllUserScripts();
    page->userContentController->removeAllUserStyleSheets();
    return ZAWRA_OK;
}

/* ============================================================================
 * Downloads, Permissions & Authentication Helpers
 * ============================================================================ */

ZAWRA_API int32_t zawra_page_download_uri(ZawraPageHandle* page, const char* uri)
{
    if (!page || !page->page || !page->engine || !page->engine->dataStore || !uri || uri[0] == '\0') {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_download_uri invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    URL targetUrl({ }, fromCStr(uri));
    if (!targetUrl.isValid()) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_page_download_uri invalid URL: %s\n", uri);
        return ZAWRA_ERROR_INVALID_ARG;
    }
    auto alive = page->alive;
    page->page->downloadRequest(
        WebCore::ResourceRequest(std::move(targetUrl)),
        [alive, page](WebKit::DownloadProxy* download) {
            if (!alive || !alive->load() || !download)
                return;
            emitDownloadStarted(page, *download);
        });
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_download_cancel(uint64_t download_id)
{
    if (!Z_PageReg_UnregisterDownload(download_id)) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_download_cancel unknown download_id=%llu\n",
            static_cast<unsigned long long>(download_id));
        return ZAWRA_ERROR_INVALID_ARG;
    }
    RefPtr<WebKit::DownloadProxy> proxy;
    {
        std::lock_guard<std::mutex> lock(g_registryMutex);
        auto it = g_downloads.find(download_id);
        if (it != g_downloads.end()) {
            proxy = it->second.proxy;
            g_downloads.erase(it);
        }
    }
    if (!proxy) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_download_cancel: registry/map mismatch for download_id=%llu\n",
            static_cast<unsigned long long>(download_id));
        return ZAWRA_ERROR_FAILURE;
    }
    proxy->cancel([download_id](auto&&) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_download_cancel completed for download_id=%llu\n",
            static_cast<unsigned long long>(download_id));
    });
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_permission_resolve(void* request_handle, bool allow)
{
    if (!request_handle) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_permission_resolve called with null handle\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    if (!Z_PageReg_TakePermission(reinterpret_cast<uint64_t>(request_handle))) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_permission_resolve unknown handle %p\n", request_handle);
        return ZAWRA_ERROR_INVALID_ARG;
    }
    std::unique_ptr<PendingPermission> pending;
    {
        std::lock_guard<std::mutex> lock(g_registryMutex);
        auto it = g_pendingPermissions.find(request_handle);
        if (it != g_pendingPermissions.end()) {
            pending = std::move(it->second);
            g_pendingPermissions.erase(it);
        }
    }
    if (!pending || !pending->resolve) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_permission_resolve: registry/map mismatch for handle %p\n", request_handle);
        return ZAWRA_ERROR_FAILURE;
    }
    pending->resolve(allow);
    return ZAWRA_OK;
}

static std::unique_ptr<PendingAuth> takePendingAuth(void* request_handle, const char* caller)
{
    if (!Z_PageReg_TakeAuth(reinterpret_cast<uint64_t>(request_handle))) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] %s unknown handle %p\n", caller, request_handle);
        return nullptr;
    }
    std::lock_guard<std::mutex> lock(g_registryMutex);
    auto it = g_pendingAuths.find(request_handle);
    if (it == g_pendingAuths.end()) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] %s: registry/map mismatch for handle %p\n", caller, request_handle);
        return nullptr;
    }
    auto pending = std::move(it->second);
    g_pendingAuths.erase(it);
    return pending;
}

ZAWRA_API int32_t zawra_auth_authenticate(
    void* request_handle,
    const char* username,
    const char* password)
{
    if (!request_handle || !username || !password) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_auth_authenticate invalid arguments\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    auto pending = takePendingAuth(request_handle, "zawra_auth_authenticate");
    if (!pending)
        return ZAWRA_ERROR_INVALID_ARG;
    if (pending->challenge) {
        WebCore::Credential credential(
            fromCStr(username),
            fromCStr(password),
            WebCore::CredentialPersistence::ForSession);
        pending->challenge->listener().completeChallenge(WebKit::AuthenticationChallengeDisposition::UseCredential, credential);
    }
    return ZAWRA_OK;
}

ZAWRA_API int32_t zawra_auth_cancel(void* request_handle)
{
    if (!request_handle) {
        std::fprintf(stderr, "[ZAWRA-PAGE-API] zawra_auth_cancel called with null handle\n");
        return ZAWRA_ERROR_INVALID_ARG;
    }
    auto pending = takePendingAuth(request_handle, "zawra_auth_cancel");
    if (!pending)
        return ZAWRA_ERROR_INVALID_ARG;
    if (pending->challenge)
        pending->challenge->listener().completeChallenge(WebKit::AuthenticationChallengeDisposition::Cancel, { });
    return ZAWRA_OK;
}

ZAWRA_API void* zawra_file_chooser_ref(void* request)
{
    if (!request)
        return nullptr;
    auto* req = static_cast<ZawraFileChooserRequest*>(request);
    req->refCount.fetch_add(1, std::memory_order_relaxed);
    return request;
}

ZAWRA_API void zawra_file_chooser_unref(void* request)
{
    if (!request)
        return;
    auto* req = static_cast<ZawraFileChooserRequest*>(request);
    if (req->refCount.fetch_sub(1, std::memory_order_acq_rel) == 1)
        delete req;
}

ZAWRA_API int32_t zawra_file_chooser_get_multiple(void* request)
{
    if (!request)
        return 0;
    auto* req = static_cast<ZawraFileChooserRequest*>(request);
    return req->allowsMultipleFiles ? 1 : 0;
}

ZAWRA_API void zawra_file_chooser_select_files(void* request, const char* const* files)
{
    if (!request)
        return;
    auto* req = static_cast<ZawraFileChooserRequest*>(request);
    Vector<WTF::String> paths;
    if (files) {
        for (size_t i = 0; files[i]; ++i)
            paths.append(WTF::String::fromUTF8(files[i]));
    }
    if (paths.isEmpty())
        req->listener->cancel();
    else
        req->listener->chooseFiles(paths);
}

ZAWRA_API void zawra_file_chooser_cancel(void* request)
{
    if (!request)
        return;
    auto* req = static_cast<ZawraFileChooserRequest*>(request);
    req->listener->cancel();
}

} /* extern "C" */
