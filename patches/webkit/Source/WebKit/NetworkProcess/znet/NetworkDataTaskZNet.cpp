#include "config.h"
#include "NetworkDataTaskZNet.h"

#include "AuthenticationManager.h"
#include "Download.h"
#include "NetworkLoadParameters.h"
#include "NetworkProcess.h"
#include "NetworkSession.h"
#include "AuthenticationChallengeDisposition.h"
#include "NetworkSessionZawra.h"
#include "WebErrors.h"
#include <WebCore/AuthenticationChallenge.h>
#include <WebCore/Cookie.h>
#include <WebCore/CookieJar.h>
#include <WebCore/CredentialStorage.h>
#include <WebCore/HTTPStatusCodes.h>
#include <WebCore/ProtectionSpace.h>
#include <WebCore/ZawraNetworkSession.h>
#include "../../../WebCore/platform/network/zawra/ZawraUrlSanitizer.h"
#include <pal/text/TextEncoding.h>
#include <wtf/HexNumber.h>
#include <WebCore/FormData.h>
#include <WebCore/HTTPHeaderNames.h>
#include <WebCore/HTTPParsers.h>
#include <WebCore/MIMETypeRegistry.h>
#include <WebCore/NetworkStorageSession.h>
#include <WebCore/ResourceError.h>
#include <WebCore/ResourceRequest.h>
#include <WebCore/ResourceResponse.h>
#include <WebCore/SameSiteInfo.h>
#include <WebCore/SecurityOrigin.h>
#include <WebCore/SharedBuffer.h>
#include <WebCore/ShouldRelaxThirdPartyCookieBlocking.h>
#include "z_runtime.h"
#include <atomic>
#include <condition_variable>
#include <queue>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <span>
#include <wtf/ASCIICType.h>
#include <wtf/FileSystem.h>
#include <wtf/URL.h>
#include <wtf/text/ASCIILiteral.h>
#include <wtf/text/AtomString.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>
#include <wtf/threads/BinarySemaphore.h>

extern "C" {
typedef void* NetEngineHandle;
typedef void* ConnectionHandle;

NetEngineHandle net_engine_create();
void net_engine_destroy(NetEngineHandle handle);
int32_t net_session_set_proxy(NetEngineHandle handle, uint64_t session_id, int32_t mode, const char* http_proxy, const char* https_proxy, const char* no_proxy, const char* pac_script);
int32_t net_session_clear_proxy(NetEngineHandle handle, uint64_t session_id);
void net_engine_set_manage_cookies(NetEngineHandle handle, bool enable);

struct ZNetHttpStreamCallbacks {
    void* user_data;
    void (*on_headers)(uint16_t status, const char* reason, size_t header_count, const char* const* header_names, const char* const* header_values, void* user_data);
    void (*on_data)(const uint8_t* chunk, size_t chunk_len, void* user_data);
    void (*on_complete)(bool keep_alive, void* user_data);
    bool (*is_cancelled)(void* user_data);
};

int32_t net_http_execute_streaming(
    NetEngineHandle engine_handle,
    uint64_t session_id,
    const char* method,
    const char* url,
    const char* const* header_names,
    const char* const* header_values,
    size_t header_count,
    const uint8_t* body,
    size_t body_len,
    uint64_t body_ring_id,
    const ZNetHttpStreamCallbacks* callbacks
);

int32_t net_cookie_jar_store(NetEngineHandle engine, uint64_t session_id, const char* url, const char* set_cookie_str);
int32_t net_cookie_jar_get_header(NetEngineHandle engine, uint64_t session_id, const char* url, char* out_buf, size_t max_len);
void net_cookie_jar_clear(NetEngineHandle engine, uint64_t session_id);

// Zawra Sieve native adblock check (linked via libzawra_browser.a in PlatformWPE.cmake).
// Returns: 0 = Allow, 1 = Block, 2 = Redirect.
int32_t Zawra_Sieve_CheckRequest(
    const char* url,
    const char* source_url,
    const char* request_type,
    const char* http_method
);
char* Zawra_Sieve_GetRedirectPayload(
    const char* url,
    const char* source_url,
    const char* request_type,
    const char* http_method
);
void Zawra_Sieve_FreeString(char* ptr);

// Safe-Rust HTTP auth & Sieve request-type helpers (src/engine/http_auth.rs).
#define Z_AUTH_SCHEME_NONE 0u
#define Z_AUTH_SCHEME_BASIC 1u
#define Z_AUTH_SCHEME_DIGEST 2u

struct ZHttpAuthChallenge {
    uint8_t* buf_ptr;
    size_t buf_len;
    uint32_t scheme;
    uint8_t has_qop;
    uint8_t is_md5_sess;
    size_t realm_offset;
    size_t realm_len;
    size_t nonce_offset;
    size_t nonce_len;
    size_t opaque_offset;
    size_t opaque_len;
    size_t algorithm_offset;
    size_t algorithm_len;
};

const char* Z_HttpAuth_InferSieveRequestType(
    const char* sec_fetch_dest_ptr,
    size_t sec_fetch_dest_len,
    const char* accept_ptr,
    size_t accept_len,
    const char* path_ptr,
    size_t path_len
);
int32_t Z_HttpAuth_Md5Hex(
    const uint8_t* input_ptr,
    size_t input_len,
    uint8_t* out_buf,
    size_t out_cap
);
bool Z_HttpAuth_SelectChallenge(
    const char* header_ptr,
    size_t header_len,
    struct ZHttpAuthChallenge* out_challenge
);
int32_t Z_HttpAuth_BuildBasicHeader(
    const char* user_ptr,
    size_t user_len,
    const char* pass_ptr,
    size_t pass_len,
    uint8_t** out_ptr,
    size_t* out_len
);
int32_t Z_HttpAuth_BuildDigestHeader(
    const char* user_ptr,
    size_t user_len,
    const char* pass_ptr,
    size_t pass_len,
    const char* method_ptr,
    size_t method_len,
    const char* uri_ptr,
    size_t uri_len,
    const char* realm_ptr,
    size_t realm_len,
    const char* nonce_ptr,
    size_t nonce_len,
    const char* opaque_ptr,
    size_t opaque_len,
    const char* algorithm_ptr,
    size_t algorithm_len,
    const char* cnonce_ptr,
    size_t cnonce_len,
    bool has_qop,
    uint8_t** out_ptr,
    size_t* out_len
);
void Z_HttpAuth_FreeBuffer(uint8_t* ptr, size_t len);
}

namespace WebKit {
using namespace WebCore;

static bool znetDebugEnabled()
{
    static const bool enabled = [] {
        char buf[64];
        size_t len = 0;
        const int32_t rcNet = zrt_env_get_non_empty("ZAWRA_NET_DEBUG", sizeof("ZAWRA_NET_DEBUG") - 1, buf, sizeof(buf), &len);
        if (rcNet == ZRT_ERR_BUFFER_TOO_SMALL || (rcNet == ZRT_OK && std::strcmp(buf, "0") != 0))
            return true;
        const int32_t rcLogs = zrt_env_get_non_empty("ZAWRA_DEBUG_LOGS", sizeof("ZAWRA_DEBUG_LOGS") - 1, buf, sizeof(buf), &len);
        if (rcLogs == ZRT_OK && len > 0) {
            const char* p = buf;
            const char* bufEnd = buf + len;
            while (p < bufEnd && *p != '\0') {
                while (p < bufEnd && (*p == ' ' || *p == '\t' || *p == ','))
                    ++p;
                const char* start = p;
                while (p < bufEnd && *p != '\0' && *p != ',')
                    ++p;
                const char* end = p;
                while (end > start && (end[-1] == ' ' || end[-1] == '\t'))
                    --end;
                const size_t tokLen = static_cast<size_t>(end - start);
                if ((tokLen == 3 && std::memcmp(start, "net", 3) == 0)
                    || (tokLen == 3 && std::memcmp(start, "all", 3) == 0)
                    || (tokLen == 1 && start[0] == '1'))
                    return true;
            }
        }
        const int32_t rc = zrt_env_get_non_empty("ZAWRA_DEBUG", sizeof("ZAWRA_DEBUG") - 1, buf, sizeof(buf), &len);
        return rc == ZRT_ERR_BUFFER_TOO_SMALL || (rc == ZRT_OK && std::strcmp(buf, "0") != 0);
    }();
    return enabled;
}

struct StreamContext : std::enable_shared_from_this<StreamContext> {
    explicit StreamContext(Ref<NetworkDataTaskZNet>&& task)
        : task(WTF::move(task))
    {
    }

    Ref<NetworkDataTaskZNet> task;
    std::atomic<bool> cancelled { false };
    bool responseDispatched { false };
    std::atomic<bool> completedDispatched { false };
    WTF::BinarySemaphore policySemaphore;
    std::atomic<WebCore::PolicyAction> policyAction { WebCore::PolicyAction::Ignore };
    std::atomic<bool> policyDispatched { false };

    // Redirection tracking
    std::atomic<bool> isRedirected { false };
    ResourceRequest redirectRequest;
    std::atomic<bool> redirectRejected { false };

    // Authentication retry tracking
    std::atomic<bool> isAuthRetry { false };
    std::atomic<bool> authRejected { false };
    ResourceRequest authRetryRequest;
    int authStatusCode { 0 };
    String authReasonPhrase;

    // Download tracking: set on the main thread when the response policy is
    // Download, read by the fetch thread after the policy semaphore.
    std::atomic<bool> downloadStarted { false };
    std::atomic<bool> downloadFailed { false };

    // Streaming body coalescing: batch small wire chunks into a single in-flight
    // main-thread dispatch per stream instead of waking WPENetworkProcess main
    // thread and sending a separate Hajr IPC message for every 1-8 KB packet.
    std::mutex pendingDataMutex;
    Vector<uint8_t> pendingData;
    std::atomic<bool> drainScheduled { false };
};

struct ZHttpAuthBufferGuard {
    uint8_t* ptr { nullptr };
    size_t len { 0 };
    ZHttpAuthBufferGuard() = default;
    ZHttpAuthBufferGuard(uint8_t* p, size_t l)
        : ptr(p)
        , len(l)
    {
    }
    ZHttpAuthBufferGuard(const ZHttpAuthBufferGuard&) = delete;
    ZHttpAuthBufferGuard& operator=(const ZHttpAuthBufferGuard&) = delete;
    ~ZHttpAuthBufferGuard()
    {
        if (ptr)
            Z_HttpAuth_FreeBuffer(ptr, len);
    }
};

static const char* inferSieveRequestType(const ResourceRequest& request)
{
    String secFetchDest;
    String acceptHeader;
    for (auto& header : request.httpHeaderFields()) {
        if (equalLettersIgnoringASCIICase(header.key, "sec-fetch-dest"_s))
            secFetchDest = header.value;
        else if (equalLettersIgnoringASCIICase(header.key, "accept"_s))
            acceptHeader = header.value;
    }
    CString destUtf8 = secFetchDest.utf8();
    CString acceptUtf8 = acceptHeader.utf8();
    CString pathUtf8 = request.url().path().utf8();
    return Z_HttpAuth_InferSieveRequestType(
        destUtf8.data(), destUtf8.length(),
        acceptUtf8.data(), acceptUtf8.length(),
        pathUtf8.data(), pathUtf8.length()
    );
}

static NetEngineHandle sharedNetEngine()
{
    static NetEngineHandle s_engine = nullptr;
    static std::once_flag s_once;
    std::call_once(s_once, [] {
        s_engine = net_engine_create();
        if (s_engine)
            net_engine_set_manage_cookies(s_engine, false);
    });
    return s_engine;
}

void applyZNetSessionProxySettings(uint64_t sessionId, const WebCore::ZawraNetworkProxySettings& settings)
{
    auto engine = sharedNetEngine();
    if (!engine)
        return;

    using Mode = WebCore::ZawraNetworkProxySettings::Mode;
    switch (settings.mode) {
    case Mode::Default: {
        int32_t rc = net_session_clear_proxy(engine, sessionId);
        if (rc != 0)
            WTFLogAlways("NetworkDataTaskZNet: net_session_clear_proxy failed (sessionId=%llu, rc=%d)", static_cast<unsigned long long>(sessionId), rc);
        return;
    }
    case Mode::NoProxy: {
        int32_t rc = net_session_set_proxy(engine, sessionId, 1, nullptr, nullptr, nullptr, nullptr);
        if (rc != 0)
            WTFLogAlways("NetworkDataTaskZNet: net_session_set_proxy(NoProxy) failed (sessionId=%llu, rc=%d)", static_cast<unsigned long long>(sessionId), rc);
        return;
    }
    case Mode::Custom:
    case Mode::Auto: {
        CString httpProxy = settings.proxyMap.get("http"_s);
        CString httpsProxy = settings.proxyMap.get("https"_s);
        if (httpProxy.isNull() || httpProxy.isEmpty())
            httpProxy = settings.defaultProxyURL;
        if (httpsProxy.isNull() || httpsProxy.isEmpty())
            httpsProxy = settings.defaultProxyURL;

        StringBuilder ignoreBuilder;
        for (size_t i = 0; i < settings.ignoreHosts.size(); ++i) {
            if (i)
                ignoreBuilder.append(',');
            ignoreBuilder.append(String::fromUTF8(settings.ignoreHosts[i].span()));
        }
        CString noProxy = ignoreBuilder.toString().utf8();
        int32_t modeInt = (settings.mode == Mode::Auto) ? 3 : 2;
        int32_t rc = net_session_set_proxy(
            engine,
            sessionId,
            modeInt,
            httpProxy.isEmpty() ? nullptr : httpProxy.data(),
            httpsProxy.isEmpty() ? nullptr : httpsProxy.data(),
            noProxy.isEmpty() ? nullptr : noProxy.data(),
            nullptr
        );
        if (rc != 0)
            WTFLogAlways("NetworkDataTaskZNet: net_session_set_proxy(mode=%d) failed (sessionId=%llu, rc=%d)", modeInt, static_cast<unsigned long long>(sessionId), rc);
        return;
    }
    }
}


static void applyStoredCookiesToRequest(NetworkSession* session, ResourceRequest& request)
{
    if (!session)
        return;
    auto* storageSession = session->networkStorageSession();
    if (!storageSession)
        return;
    auto [cookieHeader, secure] = storageSession->cookieRequestHeaderFieldValue(
        request.firstPartyForCookies(),
        SameSiteInfo::create(request),
        request.url(),
        // NetworkDataTaskZNet does not yet store m_frameID/m_pageID (see NetworkDataTaskSoup.h:149-150).
        std::nullopt,
        std::nullopt,
        request.url().protocolIs("https"_s) ? IncludeSecureCookies::Yes : IncludeSecureCookies::No,
        ApplyTrackingPrevention::Yes,
        ShouldRelaxThirdPartyCookieBlocking::No,
        IsKnownCrossSiteTracker::No
    );
    UNUSED_PARAM(secure);
    if (!cookieHeader.isEmpty())
        request.setHTTPHeaderField(HTTPHeaderName::Cookie, cookieHeader);
    else
        request.removeHTTPHeaderField(HTTPHeaderName::Cookie);
}

NetworkDataTaskZNet::NetworkDataTaskZNet(NetworkSession& session, NetworkDataTaskClient& client, const NetworkLoadParameters& parameters)
    : NetworkDataTask(session, client, parameters.request, parameters.storedCredentialsPolicy, parameters.shouldClearReferrerOnHTTPSToHTTPRedirect, parameters.isMainFrameNavigation, parameters.isInitiatedByDedicatedWorker)
    , m_shouldPreconnectOnly(parameters.shouldPreconnectOnly)
{
}

NetworkDataTaskZNet::~NetworkDataTaskZNet()
{
    cancel();
}

void NetworkDataTaskZNet::cancel()
{
    if (znetDebugEnabled()) {
        std::lock_guard<std::mutex> lock(m_firstRequestMutex);
        if (znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet::cancel() called for %s", m_firstRequest.url().string().utf8().data());
    }
    m_isCancelled.store(true);
    State expectedState = m_state.load();
    while (expectedState != State::Completed && !m_state.compare_exchange_weak(expectedState, State::Canceling)) { }
    std::shared_ptr<StreamContext> ctx;
    {
        std::lock_guard<std::mutex> lock(m_streamContextMutex);
        ctx = std::move(m_streamContext);
    }
    if (ctx) {
        ctx->cancelled.store(true);
        ctx->policySemaphore.signal();
    }
    if (m_thread) {
        if (m_thread.get() != &Thread::currentSingleton())
            m_thread->detach();
        m_thread = nullptr;
    }
    m_state.store(State::Completed);
}

namespace {
class ZNetWorkerPool {
public:
    static constexpr size_t kMaxWorkers = 8;

    static ZNetWorkerPool& singleton()
    {
        static ZNetWorkerPool pool;
        return pool;
    }

    void enqueue(WTF::Function<void()>&& task)
    {
        {
            std::lock_guard<std::mutex> lock(m_mutex);
            m_queue.push(std::move(task));
            if (m_idle == 0 && m_workers < kMaxWorkers) {
                ++m_workers;
                Thread::create("ZNetWorker"_s, [this] {
                    workerLoop();
                })->detach();
            }
        }
        m_cv.notify_one();
    }

private:
    void workerLoop()
    {
        while (true) {
            WTF::Function<void()> task;
            {
                std::unique_lock<std::mutex> lock(m_mutex);
                ++m_idle;
                m_cv.wait(lock, [this] { return !m_queue.empty(); });
                --m_idle;
                task = std::move(m_queue.front());
                m_queue.pop();
            }
            task();
        }
    }

    std::mutex m_mutex;
    std::condition_variable m_cv;
    std::queue<WTF::Function<void()>> m_queue;
    size_t m_workers { 0 };
    size_t m_idle { 0 };
};
} // namespace

void NetworkDataTaskZNet::resume()
{
    if (znetDebugEnabled())
        WTFLogAlways("NetworkDataTaskZNet::resume() called for %s, preconnectOnly=%d",
            m_firstRequest.url().string().utf8().data(), m_shouldPreconnectOnly == PreconnectOnly::Yes);
    if (m_state.load() != State::Suspended)
        return;

    if (m_shouldPreconnectOnly == PreconnectOnly::Yes) {
        if (znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet: Handling PreconnectOnly task for %s", m_firstRequest.url().string().utf8().data());
        m_state.store(State::Completed);
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            if (m_isCancelled.load())
                return;
            if (RefPtr client = this->client())
                client->didCompleteWithError(ResourceError());
        });
        return;
    }

    auto* session = networkSession();

    // Cookie synchronization: query WebKit's NetworkStorageSession before launch
    applyStoredCookiesToRequest(session, m_firstRequest);

    // URL userinfo becomes the initial credential with a preemptive Basic
    // Authorization header (mirrors the former soup task); strip userinfo
    // from the request URL so it is never sent in the request target.
    {
        auto url = m_firstRequest.url();
        String user = url.user();
        String password = url.password();
        if (!user.isEmpty() || !password.isEmpty()) {
            m_initialCredential = Credential(user, password, CredentialPersistence::None);
            URL strippedURL = url;
            strippedURL.setUser(emptyString());
            strippedURL.setPassword(emptyString());
            m_firstRequest.setURL(WTF::move(strippedURL));
            CString userUtf8 = user.utf8();
            CString passUtf8 = password.utf8();
            uint8_t* authPtr = nullptr;
            size_t authLen = 0;
            if (Z_HttpAuth_BuildBasicHeader(userUtf8.data(), userUtf8.length(), passUtf8.data(), passUtf8.length(), &authPtr, &authLen) == 0 && authPtr) {
                ZHttpAuthBufferGuard authGuard(authPtr, authLen);
                m_firstRequest.setHTTPHeaderField(HTTPHeaderName::Authorization, String::fromUTF8(std::span<const uint8_t>(authPtr, authLen)));
            } else {
                WTFLogAlways("NetworkDataTaskZNet: FAILED to build preemptive Basic Authorization header for %s", m_firstRequest.url().string().utf8().data());
            }
        }
    }

    if (auto* zawraSession = static_cast<NetworkSessionZawra*>(session)) {
        // Accept-Language (formerly applied by SoupSession).
        if (m_firstRequest.httpHeaderField(HTTPHeaderName::AcceptLanguage).isEmpty()) {
            const CString& languages = zawraSession->zNetworkSession().acceptLanguages();
            if (!languages.isNull() && !languages.isEmpty())
                m_firstRequest.setHTTPHeaderField(HTTPHeaderName::AcceptLanguage, String::fromUTF8(languages.data()));
            else
                m_firstRequest.setHTTPHeaderField(HTTPHeaderName::AcceptLanguage, "en-US,en;q=0.9"_s);
        }

        // HSTS: upgrade http:// to https:// for cached HSTS hosts (default port only).
        auto url = m_firstRequest.url();
        if (url.protocolIs("http"_s) && (!url.port() || url.port().value() == 80) && zawraSession->zNetworkSession().isHSTSHost(url.host())) {
            URL httpsURL = url;
            if (httpsURL.setProtocol("https"_s))
                m_firstRequest.setURL(WTF::move(httpsURL));
        }
    }

    // Resolve Blob references on the main thread before spawning ZNetFetcher
    // (BlobRegistryImpl::blobDataFromURL asserts isMainThread() and networkSession() is main-thread-bound).
    if (RefPtr body = m_firstRequest.httpBody(); body && !body->isEmpty()) {
        RefPtr<WebCore::FormData> resolvedBody = body->resolveBlobReferences(session ? &session->blobRegistry() : nullptr);
        if (znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet::resume(): resolved body elements=%zu -> %zu session=%p",
                body->elements().size(), resolvedBody ? resolvedBody->elements().size() : 0, session);
        m_firstRequest.setHTTPBody(WTF::move(resolvedBody));
    }

    uint64_t sessionId = session ? session->sessionID().toUInt64() : 0;

    State expected = State::Suspended;
    if (m_isCancelled.load() || !m_state.compare_exchange_strong(expected, State::Running))
        return;
    ZNetWorkerPool::singleton().enqueue([this, protectedThis = Ref { *this }, sessionId] {
        startFetch(sessionId);
    });
}

void NetworkDataTaskZNet::invalidateAndCancel()
{
    cancel();
}

NetworkDataTask::State NetworkDataTaskZNet::state() const
{
    return m_state.load();
}

// Download support mirrors NetworkDataTaskFile (see its
// setPendingDownloadLocation/suggestedFilename/beginDownloadOnMainThread).
void NetworkDataTaskZNet::setPendingDownloadLocation(const String& filename, SandboxExtension::Handle&& sandboxExtensionHandle, bool allowOverwrite)
{
    NetworkDataTask::setPendingDownloadLocation(filename, WTF::move(sandboxExtensionHandle), allowOverwrite);
    m_allowOverwriteDownload = allowOverwrite;
}

String NetworkDataTaskZNet::suggestedFilename() const
{
    if (!m_suggestedFilename.isEmpty())
        return m_suggestedFilename;

    WebCore::ResourceResponse responseCopy;
    {
        std::lock_guard<std::mutex> lock(m_responseMutex);
        responseCopy = m_response;
    }
    String suggestedFilename = responseCopy.suggestedFilename();
    if (!suggestedFilename.isEmpty())
        return suggestedFilename;

    return PAL::decodeURLEscapeSequences(responseCopy.url().lastPathComponent());
}

void NetworkDataTaskZNet::completePolicyDecision(const std::shared_ptr<StreamContext>& context, WebCore::PolicyAction action)
{
    if (context->cancelled.load() || isCancelled()) {
        context->policyAction.store(WebCore::PolicyAction::Ignore);
        context->policyDispatched.store(true);
        context->policySemaphore.signal();
        return;
    }

    if (action == WebCore::PolicyAction::Download) {
        if (beginDownloadOnMainThread())
            context->downloadStarted.store(true);
        else
            context->downloadFailed.store(true);
    }

    context->policyAction.store(action);
    context->policyDispatched.store(true);
    context->policySemaphore.signal();
}

bool NetworkDataTaskZNet::beginDownloadOnMainThread()
{
    ASSERT(isDownload());

    if (m_response.httpStatusCode() >= httpStatus400BadRequest) {
        if (RefPtr client = this->client())
            client->didCompleteWithError(downloadNetworkError(m_response.url(), m_response.httpStatusText()));
        m_state.store(State::Completed);
        return false;
    }

    bool opened = false;
    {
        std::lock_guard<std::mutex> lock(m_downloadFileMutex);
        m_downloadDestinationFile = FileSystem::openFile(m_pendingDownloadLocation, FileSystem::FileOpenMode::Truncate, FileSystem::FileAccessPermission::All, { }, !m_allowOverwriteDownload);
        opened = static_cast<bool>(m_downloadDestinationFile);
    }
    if (!opened) {
        if (RefPtr client = this->client())
            client->didCompleteWithError(downloadDestinationError(m_response, "Cannot write destination file."_s));
        m_state.store(State::Completed);
        return false;
    }

    auto& downloadManager = m_session->networkProcess().downloadManager();
    Ref download = Download::create(downloadManager, *m_pendingDownloadID, *this, *m_session, suggestedFilename());
    downloadManager.dataTaskBecameDownloadTask(*m_pendingDownloadID, download.copyRef());
    download->didCreateDestination(m_pendingDownloadLocation);
    m_download = download.ptr();
    m_isDownloadStarted = true;
    return true;
}

void NetworkDataTaskZNet::finishDownloadOnMainThread()
{
    if (m_state.load() == State::Completed)
        return;
    m_state.store(State::Completed);
    {
        std::lock_guard<std::mutex> lock(m_downloadFileMutex);
        m_downloadDestinationFile = { };
    }
    if (m_download)
        m_download->didFinish();
}

void NetworkDataTaskZNet::finishDownloadWithErrorOnMainThread(WebCore::ResourceError&& error)
{
    if (m_state.load() == State::Completed)
        return;
    m_state.store(State::Completed);
    {
        std::lock_guard<std::mutex> lock(m_downloadFileMutex);
        m_downloadDestinationFile = { };
    }
    if (m_download)
        m_download->didFail(error, { });
}

void NetworkDataTaskZNet::startFetch(uint64_t sessionId)
{
    NetEngineHandle engine = sharedNetEngine();
    if (!engine) {
        m_state.store(State::Completed);
        if (m_isCancelled.load())
            return;
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            if (m_isCancelled.load())
                return;
            if (RefPtr client = this->client())
                client->didCompleteWithError(ResourceError(String(), 0, m_firstRequest.url(), "Failed to initialize z-net engine"_s));
        });
        return;
    }

    unsigned redirectCount = 0;
    const unsigned maxRedirects = 20;

    while (!m_isCancelled.load() && m_state.load() != State::Canceling) {
        URL url = m_firstRequest.url();
        if (znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet::startFetch() fetching %s", url.string().utf8().data());

        // 0. Zawra Sieve network request filter (runs before z-net socket/stream dispatch)
        {
            CString sieveUrl = url.string().utf8();
            CString sieveSourceUrl = m_firstRequest.firstPartyForCookies().string().utf8();
            CString sieveMethod = m_firstRequest.httpMethod().utf8();
            const char* sieveReqType = inferSieveRequestType(m_firstRequest);

            int32_t sieveDecision = Zawra_Sieve_CheckRequest(
                sieveUrl.data(),
                sieveSourceUrl.data(),
                sieveReqType,
                sieveMethod.data()
            );
            if (m_isCancelled.load())
                break;
            if (sieveDecision == 1) {
                if (znetDebugEnabled())
                    WTFLogAlways("NetworkDataTaskZNet: [ZAWRA-SIEVE] Blocked %s (type=%s, method=%s, source=%s)",
                        sieveUrl.data(), sieveReqType, sieveMethod.data(), sieveSourceUrl.data());
                m_state.store(State::Completed);
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, blockedUrl = url.isolatedCopy()]() mutable {
                    if (protectedTask->m_isCancelled.load())
                        return;
                    protectedTask->setCompleted();
                    if (RefPtr client = protectedTask->client())
                        client->didCompleteWithError(ResourceError(String(), 0, blockedUrl, "Blocked by Zawra Sieve"_s));
                });
                break;
            }
            if (sieveDecision == 2) {
                char* payloadPtr = Zawra_Sieve_GetRedirectPayload(
                    sieveUrl.data(),
                    sieveSourceUrl.data(),
                    sieveReqType,
                    sieveMethod.data()
                );
                if (m_isCancelled.load()) {
                    if (payloadPtr)
                        Zawra_Sieve_FreeString(payloadPtr);
                    break;
                }
                String mimeStr = "text/plain"_s;
                std::string bodyStr;
                if (payloadPtr) {
                    std::string_view sv(payloadPtr);
                    size_t nl = sv.find('\n');
                    if (nl != std::string_view::npos) {
                        mimeStr = String::fromUTF8(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(sv.data()), nl));
                        bodyStr.assign(sv.substr(nl + 1));
                    } else {
                        bodyStr.assign(sv);
                    }
                    Zawra_Sieve_FreeString(payloadPtr);
                }
                if (znetDebugEnabled())
                    WTFLogAlways("NetworkDataTaskZNet: [ZAWRA-SIEVE] Redirected %s -> %s (%zu bytes)",
                        sieveUrl.data(), mimeStr.utf8().data(), bodyStr.size());
                m_state.store(State::Completed);
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, redirUrl = url.isolatedCopy(), mimeStr = WTF::move(mimeStr).isolatedCopy(), bodyStr = WTF::move(bodyStr)]() mutable {
                    if (protectedTask->m_isCancelled.load())
                        return;
                    ResourceResponse resp;
                    resp.setURL(WTF::move(redirUrl));
                    resp.setMimeType(WTF::move(mimeStr));
                    resp.setExpectedContentLength(static_cast<long long>(bodyStr.size()));
                    resp.setTextEncodingName("UTF-8"_s);
                    resp.setHTTPStatusCode(200);
                    resp.setHTTPStatusText("OK"_s);
                    auto bodyData = bodyStr.empty()
                        ? RefPtr<SharedBuffer>()
                        : RefPtr<SharedBuffer>(SharedBuffer::create(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(bodyStr.data()), bodyStr.size())));
                    protectedTask->didReceiveResponse(WTF::move(resp), NegotiatedLegacyTLS::No, PrivateRelayed::No, std::nullopt, [protectedTask, bodyData = WTF::move(bodyData)](WebCore::PolicyAction action) mutable {
                        if (protectedTask->m_isCancelled.load())
                            return;
                        if (RefPtr client = protectedTask->client()) {
                            if (action == WebCore::PolicyAction::Use && bodyData && !bodyData->isEmpty())
                                client->didReceiveData(*bodyData);
                            protectedTask->setCompleted();
                            client->didCompleteWithError(ResourceError());
                        }
                    });
                });
                break;
            }
        }

        // 1. Prepare Request Headers
        Vector<CString> headerNames;
        Vector<CString> headerValues;
        Vector<const char*> headerNamePtrs;
        Vector<const char*> headerValPtrs;

        bool isChrome134UA = false;
        bool hasSecChUa = false;
        bool hasSecChUaMobile = false;
        bool hasSecChUaPlatform = false;
        bool hasUpgradeInsecureRequests = false;
        bool hasSecFetchSite = false;
        bool hasSecFetchMode = false;
        bool hasSecFetchUser = false;
        bool hasSecFetchDest = false;
        bool isDocumentNavigation = false;
        String secFetchDestValue;
        String acceptValue;
        std::optional<size_t> userAgentIndex;
        std::optional<size_t> acceptIndex;

        for (auto& header : m_firstRequest.httpHeaderFields()) {
            if (equalLettersIgnoringASCIICase(header.key, "user-agent"_s)) {
                if (!userAgentIndex)
                    userAgentIndex = headerNames.size();
                if (header.value.contains("Chrome/134."_s))
                    isChrome134UA = true;
            } else if (equalLettersIgnoringASCIICase(header.key, "sec-ch-ua"_s))
                hasSecChUa = true;
            else if (equalLettersIgnoringASCIICase(header.key, "sec-ch-ua-mobile"_s))
                hasSecChUaMobile = true;
            else if (equalLettersIgnoringASCIICase(header.key, "sec-ch-ua-platform"_s))
                hasSecChUaPlatform = true;
            else if (equalLettersIgnoringASCIICase(header.key, "upgrade-insecure-requests"_s))
                hasUpgradeInsecureRequests = true;
            else if (equalLettersIgnoringASCIICase(header.key, "sec-fetch-site"_s))
                hasSecFetchSite = true;
            else if (equalLettersIgnoringASCIICase(header.key, "sec-fetch-mode"_s))
                hasSecFetchMode = true;
            else if (equalLettersIgnoringASCIICase(header.key, "sec-fetch-user"_s))
                hasSecFetchUser = true;
            else if (equalLettersIgnoringASCIICase(header.key, "sec-fetch-dest"_s)) {
                hasSecFetchDest = true;
                secFetchDestValue = header.value;
            } else if (equalLettersIgnoringASCIICase(header.key, "accept"_s)) {
                if (!acceptIndex)
                    acceptIndex = headerNames.size();
                acceptValue = header.value;
            }

            headerNames.append(header.key.utf8());
            headerValues.append(header.value.utf8());
        }

        if (equalLettersIgnoringASCIICase(secFetchDestValue, "document"_s)
            || acceptValue.contains("text/html"_s))
            isDocumentNavigation = true;

        // Inject matching Chrome/134 Client Hints on HTTPS requests when the Chrome UA
        // is active: z-net uses BoringSSL, and sending a Chrome UA without Sec-CH-UA*
        // headers causes anti-bot mismatch triggers (e.g. Google /sorry/index CAPTCHA).
        // Order matches Chromium:
        //   sec-ch-ua* -> upgrade-insecure-requests -> user-agent -> accept -> sec-fetch-*
        if (url.protocolIs("https"_s) && isChrome134UA) {
            Vector<CString> chNames;
            Vector<CString> chValues;
            if (!hasSecChUa) {
                chNames.append(String("sec-ch-ua"_s).utf8());
                chValues.append(String("\"Chromium\";v=\"134\", \"Not:A-Brand\";v=\"24\", \"Google Chrome\";v=\"134\""_s).utf8());
            }
            if (!hasSecChUaMobile) {
                chNames.append(String("sec-ch-ua-mobile"_s).utf8());
                chValues.append(String("?0"_s).utf8());
            }
            if (!hasSecChUaPlatform) {
                chNames.append(String("sec-ch-ua-platform"_s).utf8());
#if OS(DARWIN)
                chValues.append(String("\"macOS\""_s).utf8());
#elif OS(WINDOWS)
                chValues.append(String("\"Windows\""_s).utf8());
#else
                chValues.append(String("\"Linux\""_s).utf8());
#endif
            }
            if (isDocumentNavigation && !hasUpgradeInsecureRequests) {
                chNames.append(String("upgrade-insecure-requests"_s).utf8());
                chValues.append(String("1"_s).utf8());
            }
            if (!chNames.isEmpty()) {
                size_t insertPos = userAgentIndex.value_or(0);
                for (size_t i = 0; i < chNames.size(); ++i) {
                    headerNames.insert(insertPos + i, WTF::move(chNames[i]));
                    headerValues.insert(insertPos + i, WTF::move(chValues[i]));
                }
                if (userAgentIndex && *userAgentIndex >= insertPos)
                    *userAgentIndex += chNames.size();
                if (acceptIndex && *acceptIndex >= insertPos)
                    *acceptIndex += chNames.size();
            }

            Vector<CString> fetchNames;
            Vector<CString> fetchValues;
            if (!hasSecFetchSite) {
                URL firstParty = m_firstRequest.firstPartyForCookies();
                String siteValue;
                if (firstParty.isEmpty() || firstParty.protocolIsAbout())
                    siteValue = "none"_s;
                else if (SecurityOrigin::create(firstParty)->isSameOriginAs(SecurityOrigin::create(url)))
                    siteValue = "same-origin"_s;
                else if (equalIgnoringASCIICase(firstParty.host(), url.host()))
                    siteValue = "same-site"_s;
                else
                    siteValue = "cross-site"_s;
                fetchNames.append(String("sec-fetch-site"_s).utf8());
                fetchValues.append(siteValue.utf8());
            }
            if (!hasSecFetchMode) {
                fetchNames.append(String("sec-fetch-mode"_s).utf8());
                fetchValues.append(String(isDocumentNavigation ? "navigate"_s : "cors"_s).utf8());
            }
            if (isDocumentNavigation && !hasSecFetchUser) {
                fetchNames.append(String("sec-fetch-user"_s).utf8());
                fetchValues.append(String("?1"_s).utf8());
            }
            if (!hasSecFetchDest) {
                fetchNames.append(String("sec-fetch-dest"_s).utf8());
                fetchValues.append(String(isDocumentNavigation ? "document"_s : "empty"_s).utf8());
            }
            if (!fetchNames.isEmpty()) {
                size_t fetchInsertPos = acceptIndex ? (*acceptIndex + 1)
                    : (userAgentIndex ? (*userAgentIndex + 1) : headerNames.size());
                for (size_t i = 0; i < fetchNames.size(); ++i) {
                    headerNames.insert(fetchInsertPos + i, WTF::move(fetchNames[i]));
                    headerValues.insert(fetchInsertPos + i, WTF::move(fetchValues[i]));
                }
            }
        }

        headerNamePtrs.reserveInitialCapacity(headerNames.size());
        headerValPtrs.reserveInitialCapacity(headerValues.size());
        for (size_t i = 0; i < headerNames.size(); ++i) {
            headerNamePtrs.append(headerNames[i].data());
            headerValPtrs.append(headerValues[i].data());
        }

        // 2. Prepare Request Body (POST/PUT/FormData)
        // Blob references were already resolved on the main thread in resume().
        Vector<uint8_t> bodyBytes;
        if (RefPtr body = m_firstRequest.httpBody()) {
            if (!body->isEmpty()) {
                if (znetDebugEnabled())
                    WTFLogAlways("NetworkDataTaskZNet: body elements=%zu", body->elements().size());
                for (const auto& element : body->elements()) {
                    bool bodyError = false;
                    WTF::switchOn(element.data,
                        [&](const Vector<uint8_t>& bytes) {
                            if (znetDebugEnabled())
                                WTFLogAlways("NetworkDataTaskZNet: element Data bytes=%zu", bytes.size());
                            bodyBytes.append(bytes.span());
                        },
                        [&](const WebCore::FormDataElement::EncodedFileData& fileData) {
                            auto fileBytes = FileSystem::readEntireFile(fileData.filename);
                            if (znetDebugEnabled())
                                WTFLogAlways("NetworkDataTaskZNet: element File path=%s readOk=%d size=%zu fileStart=%lld fileLength=%lld",
                                    fileData.filename.utf8().data(), fileBytes.has_value() ? 1 : 0, fileBytes ? fileBytes->size() : 0,
                                    static_cast<long long>(fileData.fileStart), static_cast<long long>(fileData.fileLength));
                            if (fileBytes) {
                                size_t start = fileData.fileStart > 0 ? static_cast<size_t>(fileData.fileStart) : 0;
                                if (start < fileBytes->size()) {
                                    size_t available = fileBytes->size() - start;
                                    size_t len = (fileData.fileLength > 0 && static_cast<size_t>(fileData.fileLength) < available)
                                        ? static_cast<size_t>(fileData.fileLength)
                                        : available;
                                    bodyBytes.append(fileBytes->subspan(start, len));
                                }
                            } else {
                                WTFLogAlways("NetworkDataTaskZNet: FAILED to read EncodedFileData path=%s", fileData.filename.utf8().data());
                                m_state.store(State::Completed);
                                if (!m_isCancelled.load()) {
                                    RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, path = fileData.filename.isolatedCopy()] {
                                        if (protectedTask->m_isCancelled.load())
                                            return;
                                        protectedTask->setCompleted();
                                        if (RefPtr client = protectedTask->client())
                                            client->didCompleteWithError(ResourceError("z-net"_s, -1, protectedTask->firstRequest().url(), makeString("Failed to read upload file: "_s, path)));
                                    });
                                }
                                bodyError = true;
                            }
                        },
                        [&](const WebCore::FormDataElement::EncodedBlobData& blobData) {
                            WTFLogAlways("NetworkDataTaskZNet: FAILED unresolved Blob in upload body url=%s", blobData.url.string().utf8().data());
                            m_state.store(State::Completed);
                            if (!m_isCancelled.load()) {
                                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, blobUrl = blobData.url.string().isolatedCopy()] {
                                    if (protectedTask->m_isCancelled.load())
                                        return;
                                    protectedTask->setCompleted();
                                    if (RefPtr client = protectedTask->client())
                                        client->didCompleteWithError(ResourceError("z-net"_s, -1, protectedTask->firstRequest().url(), makeString("Unresolved upload blob: "_s, blobUrl)));
                                });
                            }
                            bodyError = true;
                        }
                    );
                    if (bodyError)
                        return;
                }
            }
        }
        if (znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet: prepared bodyBytes.size()=%zu", bodyBytes.size());

        // 3. Setup Streaming Callbacks & Flow Control Context
        auto context = std::make_shared<StreamContext>(Ref { *this });
        {
            std::lock_guard<std::mutex> lock(m_streamContextMutex);
            if (m_isCancelled.load() || m_state.load() == State::Canceling) {
                context->cancelled.store(true);
                break;
            }
            m_streamContext = context;
        }

        auto onHeadersCallback = [](uint16_t status, const char* reason, size_t headerCount, const char* const* names, const char* const* values, void* userData) {
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: onHeadersCallback status=%u, count=%zu", status, headerCount);
            auto* rawCtx = static_cast<StreamContext*>(userData);
            if (!rawCtx || rawCtx->cancelled.load() || rawCtx->task->m_isCancelled.load())
                return;
            auto ctx = rawCtx->shared_from_this();

            auto response = WTF::makeUnique<ResourceResponse>();
            response->setURL(ctx->task->firstRequest().url().isolatedCopy());
            response->setHTTPStatusCode(status);
            if (reason)
                response->setHTTPStatusText(String::fromLatin1(reason));
            // ZNetHttpStreamCallbacks::on_headers (z-net/engine/src/lib.rs:1012) does not
            // expose the negotiated HTTP version (h2/h3/1.1) in the C ABI.
            response->setHTTPVersion("HTTP/1.1"_s);

            long long expectedLength = -1;
            String contentType;
            Vector<String> setCookieHeaders;

            for (size_t i = 0; i < headerCount; ++i) {
                if (names && values && names[i] && values[i]) {
                    String key = String::fromLatin1(names[i]);
                    String val = String::fromLatin1(values[i]);
                    if (equalLettersIgnoringASCIICase(key, "content-type"_s))
                        contentType = val;
                    else if (equalLettersIgnoringASCIICase(key, "content-length"_s)) {
                        if (auto len = parseContentLength(val))
                            expectedLength = static_cast<long long>(*len);
                    } else if (equalLettersIgnoringASCIICase(key, "set-cookie"_s))
                        setCookieHeaders.append(val.isolatedCopy());
                    response->addHTTPHeaderField(WTF::move(key), WTF::move(val));
                }
            }

            if (!contentType.isEmpty()) {
                response->setMimeType(extractMIMETypeFromMediaType(contentType));
                response->setTextEncodingName(extractCharsetFromMediaType(contentType).toString());
            }
            if (response->mimeType().isEmpty()) {
                response->setMimeType(MIMETypeRegistry::mimeTypeForPath(response->url().path()));
                if (response->mimeType().isEmpty())
                    response->setMimeType("text/html"_s);
            }
            response->setExpectedContentLength(expectedLength);
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: onHeadersCallback url=%s mimeType=%s textEncoding=%s expectedLength=%lld httpVersion=%s",
                    response->url().string().utf8().data(), response->mimeType().utf8().data(), response->textEncodingName().utf8().data(),
                    response->expectedContentLength(), response->httpVersion().utf8().data());

            String location = response->httpHeaderField(HTTPHeaderName::Location);
            bool isRedirect = (status >= 300 && status < 400 && !location.isEmpty());
            auto isolatedLocation = WTF::move(location).isolatedCopy();

            // Keep a copy for suggestedFilename() / download conversion, which
            // the main thread may consult before the policy semaphore is signalled.
            {
                std::lock_guard<std::mutex> lock(ctx->task->m_responseMutex);
                ctx->task->m_response = ResourceResponse::fromCrossThreadData(response->crossThreadData());
            }

            // Drop ZNetFetcher stack references to shared StringImpls before dispatching response to main thread.
            contentType = { };
            location = { };

            if (ctx->cancelled.load() || ctx->task->m_isCancelled.load())
                return;

            RunLoop::mainSingleton().dispatch([ctx, response = WTF::move(response), isRedirect, location = WTF::move(isolatedLocation), setCookieHeaders = WTF::move(setCookieHeaders)]() mutable {
                if (ctx->cancelled.load() || ctx->task->m_isCancelled.load()) {
                    if (isRedirect)
                        ctx->redirectRejected.store(true);
                    ctx->policyAction.store(WebCore::PolicyAction::Ignore);
                    ctx->policyDispatched.store(true);
                    ctx->policySemaphore.signal();
                    return;
                }

                // Two-way cookie sync: synchronize any Set-Cookie headers into WebKit's NetworkStorageSession
                if (!setCookieHeaders.isEmpty()
                    && ctx->task->m_storedCredentialsPolicy == WebCore::StoredCredentialsPolicy::Use
                    && ctx->task->firstRequest().allowCookies()) {
                    if (auto* session = ctx->task->networkSession()) {
                        if (auto* storageSession = session->networkStorageSession()) {
                            Vector<WebCore::Cookie> cookies;
                            cookies.reserveInitialCapacity(setCookieHeaders.size());
                            for (const auto& raw : setCookieHeaders) {
                                if (auto cookie = WebCore::CookieUtil::parseSetCookie(raw, response->url()))
                                    cookies.append(WTF::move(*cookie));
                            }
                            if (!cookies.isEmpty())
                                storageSession->setCookies(cookies, response->url(), ctx->task->firstRequest().firstPartyForCookies());
                        }
                    }
                }

                // HTTP authentication (401/407): challenge via the client and
                // retry with credentials (mirrors the former soup task flow).
                if (response->httpStatusCode() == 401 || response->httpStatusCode() == 407) {
                    bool isProxy = response->httpStatusCode() == 407;
                    String authHeader = response->httpHeaderField(String::fromLatin1(isProxy ? "Proxy-Authenticate" : "WWW-Authenticate"));
                    if (!authHeader.isEmpty() && ctx->task->handleAuthenticationChallenge(ctx, *response, isProxy))
                        return;
                }

                if (isRedirect) {
                    URL redirectURL = URL(ctx->task->firstRequest().url(), location);
                    if (!redirectURL.hasFragmentIdentifier() && ctx->task->firstRequest().url().hasFragmentIdentifier())
                        redirectURL.setFragmentIdentifier(ctx->task->firstRequest().url().fragmentIdentifier());

                    // Never carry credentials embedded in a redirect Location
                    // forward: they would land in the next request URL, logs and
                    // history. (The initial URL is stripped before loading.)
                    if (redirectURL.hasCredentials())
                        redirectURL = URL { Zawra::stripUrlUserinfo(redirectURL.string()) };

                    // z-net only speaks HTTP(S). Handing a file:/data:/... Location
                    // to willPerformHTTPRedirection makes the WebProcess cancel the
                    // navigation, and that teardown kills the WebProcess (r17 repro).
                    // Deliver the 3xx as a final response instead, with Location
                    // cleared, so no local resource is loaded and the navigation
                    // completes normally.
                    if (!redirectURL.protocolIsInHTTPFamily()) {
                        if (znetDebugEnabled())
                            WTFLogAlways("NetworkDataTaskZNet: blocking redirect to non-HTTP(S) URL %s", redirectURL.string().utf8().data());
                        response->setHTTPHeaderField(HTTPHeaderName::Location, String());
                        ctx->task->didReceiveResponse(WTF::move(*response), NegotiatedLegacyTLS::No, PrivateRelayed::No, std::nullopt, [ctx](WebCore::PolicyAction action) {
                            ctx->task->completePolicyDecision(ctx, action);
                        });
                        return;
                    }

                    ResourceRequest redirectRequest = ctx->task->firstRequest();
                    redirectRequest.setURL(WTF::move(redirectURL));

                    // RFC 7231 method rewriting:
                    // 303 See Other: Always switch to GET and drop payload
                    // 301 Moved Permanently / 302 Found: If POST, switch to GET and drop payload
                    if (response->httpStatusCode() == 303 || 
                        ((response->httpStatusCode() == 301 || response->httpStatusCode() == 302) && 
                         equalLettersIgnoringASCIICase(redirectRequest.httpMethod(), "post"_s))) {
                        redirectRequest.setHTTPMethod("GET"_s);
                        redirectRequest.setHTTPBody(nullptr);
                        redirectRequest.clearHTTPContentType();
                    }

                    // Cross-origin redirect protection: strip sensitive authorization & origin headers
                    // and keep them stripped for all subsequent hops once a chain crosses origins.
                    bool isCrossOrigin = !protocolHostAndPortAreEqual(ctx->task->firstRequest().url(), redirectRequest.url());
                    if (isCrossOrigin)
                        ctx->task->m_hasCrossedOrigin = true;
                    if (isCrossOrigin || ctx->task->m_hasCrossedOrigin) {
                        redirectRequest.clearHTTPAuthorization();
                        redirectRequest.clearHTTPOrigin();
                        // A redirected CORS preflight must not keep advertising
                        // the stripped Authorization header (or its method) to
                        // the new origin.
                        redirectRequest.removeHTTPHeaderField(HTTPHeaderName::AccessControlRequestHeaders);
                        redirectRequest.removeHTTPHeaderField(HTTPHeaderName::AccessControlRequestMethod);
                    }

                    // HTTPS to HTTP downgrade: strip referer
                    if (!redirectRequest.url().protocolIs("https"_s) && protocolIs(redirectRequest.httpReferrer(), "https"_s))
                        redirectRequest.clearHTTPReferrer();

                    if (RefPtr client = ctx->task->client()) {
                        client->willPerformHTTPRedirection(WTF::move(*response), WTF::move(redirectRequest), [ctx](ResourceRequest&& newRequest) {
                            if (!ctx->cancelled.load() && !ctx->task->isCancelled()) {
                                if (newRequest.isNull()) {
                                    ctx->redirectRejected.store(true);
                                } else {
                                    // Re-query WebKit's NetworkStorageSession for the redirect target URL on the main thread
                                    // after Set-Cookie headers from the 3xx response have been synchronized.
                                    bool shouldIncludeCookies = ctx->task->m_storedCredentialsPolicy == StoredCredentialsPolicy::Use
                                        && newRequest.allowCookies();
                                    String cookieHeader;
                                    if (shouldIncludeCookies) {
                                        if (auto* session = ctx->task->networkSession()) {
                                            if (auto* storageSession = session->networkStorageSession()) {
                                                auto [headerValue, secure] = storageSession->cookieRequestHeaderFieldValue(
                                                    newRequest.firstPartyForCookies(),
                                                    SameSiteInfo::create(newRequest),
                                                    newRequest.url(),
                                                    // NetworkDataTaskZNet does not yet store m_frameID/m_pageID (see NetworkDataTaskSoup.h:149-150).
                                                    std::nullopt,
                                                    std::nullopt,
                                                    newRequest.url().protocolIs("https"_s) ? IncludeSecureCookies::Yes : IncludeSecureCookies::No,
                                                    ApplyTrackingPrevention::Yes,
                                                    ShouldRelaxThirdPartyCookieBlocking::No,
                                                    IsKnownCrossSiteTracker::No
                                                );
                                                cookieHeader = WTF::move(headerValue);
                                            }
                                        }
                                    }
                                    if (!cookieHeader.isEmpty())
                                        newRequest.setHTTPHeaderField(HTTPHeaderName::Cookie, cookieHeader);
                                    else
                                        newRequest.removeHTTPHeaderField(HTTPHeaderName::Cookie);

                                    ctx->isRedirected.store(true);
                                    ctx->redirectRequest = WTF::move(newRequest);
                                }
                            } else {
                                ctx->redirectRejected.store(true);
                            }
                            ctx->policyAction.store(WebCore::PolicyAction::Ignore);
                            ctx->policyDispatched.store(true);
                            ctx->policySemaphore.signal();
                        });
                    } else {
                        ctx->redirectRejected.store(true);
                        ctx->policyAction.store(WebCore::PolicyAction::Ignore);
                        ctx->policyDispatched.store(true);
                        ctx->policySemaphore.signal();
                    }
                    return;
                }

                // Normal (non-redirect) response: dispatch to WebKit's didReceiveResponse
                ctx->task->didReceiveResponse(WTF::move(*response), NegotiatedLegacyTLS::No, PrivateRelayed::No, std::nullopt, [ctx](WebCore::PolicyAction action) {
                    if (znetDebugEnabled())
                        WTFLogAlways("NetworkDataTaskZNet: didReceiveResponse callback action=%u", static_cast<unsigned>(action));
                    ctx->task->completePolicyDecision(ctx, action);
                });
            });

            // Block ZNetFetcher thread until WebKit's main thread completes evaluation
            ctx->policySemaphore.wait();
            if (ctx->cancelled.load() || ctx->task->m_isCancelled.load())
                return;
            ctx->responseDispatched = true;
        };

        auto onDataCallback = [](const uint8_t* chunk, size_t chunkLen, void* userData) {
            auto* ctx = static_cast<StreamContext*>(userData);
            if (!ctx || ctx->cancelled.load() || ctx->task->m_isCancelled.load() || !chunk || chunkLen == 0)
                return;

            const auto action = ctx->policyAction.load();
            if (action == WebCore::PolicyAction::Download) {
                if (!ctx->downloadStarted.load())
                    return;
                std::optional<uint64_t> written;
                {
                    std::lock_guard<std::mutex> lock(ctx->task->m_downloadFileMutex);
                    written = ctx->task->m_downloadDestinationFile.write(std::span<const uint8_t>(chunk, chunkLen));
                }
                if (!written || *written != chunkLen) {
                    ctx->cancelled.store(true);
                    RunLoop::mainSingleton().dispatch([protectedTask = Ref { ctx->task.get() }] {
                        if (protectedTask->m_isCancelled.load())
                            return;
                        WebCore::ResourceResponse responseCopy;
                        {
                            std::lock_guard<std::mutex> lock(protectedTask->m_responseMutex);
                            responseCopy = protectedTask->m_response;
                        }
                        if (protectedTask->m_download)
                            protectedTask->m_download->didFail(downloadDestinationError(responseCopy, "Cannot write destination file."_s), { });
                        {
                            std::lock_guard<std::mutex> lock(protectedTask->m_downloadFileMutex);
                            protectedTask->m_downloadDestinationFile = { };
                        }
                        protectedTask->setCompleted();
                    });
                    return;
                }
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { ctx->task.get() }, writtenCount = *written] {
                    if (protectedTask->m_isCancelled.load())
                        return;
                    if (protectedTask->m_download)
                        protectedTask->m_download->didReceiveData(writtenCount, 0, 0);
                });
                return;
            }

            if (action != WebCore::PolicyAction::Use)
                return;

            {
                std::lock_guard<std::mutex> lock(ctx->pendingDataMutex);
                ctx->pendingData.append(std::span<const uint8_t>(chunk, chunkLen));
            }
            if (!ctx->drainScheduled.exchange(true, std::memory_order_acq_rel)) {
                auto sharedCtx = ctx->shared_from_this();
                RunLoop::mainSingleton().dispatch([sharedCtx = WTF::move(sharedCtx)]() mutable {
                    while (true) {
                        Vector<uint8_t> batch;
                        {
                            std::lock_guard<std::mutex> lock(sharedCtx->pendingDataMutex);
                            batch = WTF::move(sharedCtx->pendingData);
                        }
                        if (!batch.isEmpty()) {
                            if (sharedCtx->cancelled.load() || sharedCtx->task->m_isCancelled.load()) {
                                sharedCtx->drainScheduled.store(false, std::memory_order_release);
                                return;
                            }
                            auto bodyData = SharedBuffer::create(WTF::move(batch));
                            if (RefPtr client = sharedCtx->task->client())
                                client->didReceiveData(bodyData.get());
                        }
                        sharedCtx->drainScheduled.store(false, std::memory_order_release);
                        bool hasMore = false;
                        {
                            std::lock_guard<std::mutex> lock(sharedCtx->pendingDataMutex);
                            hasMore = !sharedCtx->pendingData.isEmpty();
                        }
                        if (!hasMore || sharedCtx->drainScheduled.exchange(true, std::memory_order_acq_rel))
                            break;
                    }
                });
            }
        };

        auto onCompleteCallback = [](bool /*keepAlive*/, void* userData) {
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: onCompleteCallback");
            auto* ctx = static_cast<StreamContext*>(userData);
            if (!ctx || ctx->cancelled.load() || ctx->task->m_isCancelled.load() || ctx->completedDispatched.exchange(true))
                return;

            if (ctx->isRedirected.load() || ctx->redirectRejected.load() || ctx->isAuthRetry.load() || ctx->authRejected.load()) {
                // Intermediate redirect/auth complete; do not dispatch didCompleteWithError to client
                return;
            }

            if (ctx->downloadFailed.load())
                return;

            if (ctx->downloadStarted.load()) {
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { ctx->task.get() }] {
                    if (protectedTask->m_isCancelled.load())
                        return;
                    protectedTask->finishDownloadOnMainThread();
                });
                return;
            }

            auto sharedCtx = ctx->shared_from_this();
            RunLoop::mainSingleton().dispatch([sharedCtx = WTF::move(sharedCtx)]() mutable {
                if (sharedCtx->task->m_isCancelled.load())
                    return;
                Vector<uint8_t> tail;
                {
                    std::lock_guard<std::mutex> lock(sharedCtx->pendingDataMutex);
                    tail = WTF::move(sharedCtx->pendingData);
                }
                if (!tail.isEmpty()) {
                    auto bodyData = SharedBuffer::create(WTF::move(tail));
                    if (RefPtr client = sharedCtx->task->client())
                        client->didReceiveData(bodyData.get());
                }
                sharedCtx->task->setCompleted();
                if (RefPtr client = sharedCtx->task->client())
                    client->didCompleteWithError(ResourceError());
            });
        };

        auto isCancelledCallback = [](void* userData) -> bool {
            auto* ctx = static_cast<StreamContext*>(userData);
            if (!ctx)
                return true;
            if (ctx->cancelled.load() || ctx->task->isCancelled()) {
                if (znetDebugEnabled())
                    WTFLogAlways("NetworkDataTaskZNet: isCancelled true: task->isCancelled()");
                return true;
            }
            if (ctx->isRedirected.load() || ctx->redirectRejected.load())
                return true; // Stop reading 3xx body early and proceed to fetch or abort the redirect
            if (ctx->isAuthRetry.load() || ctx->authRejected.load())
                return true; // Stop reading body early and proceed with the authenticated retry
            if (ctx->downloadFailed.load())
                return true;
            if (ctx->policyDispatched.load()) {
                const auto action = ctx->policyAction.load();
                // Download keeps reading: the body is written to the destination file.
                if (action != WebCore::PolicyAction::Use && action != WebCore::PolicyAction::Download) {
                    if (znetDebugEnabled())
                        WTFLogAlways("NetworkDataTaskZNet: isCancelled true: policyAction=%u", static_cast<unsigned>(action));
                    return true;
                }
            }
            return false;
        };

        ZNetHttpStreamCallbacks callbacks;
        callbacks.user_data = context.get();
        callbacks.on_headers = onHeadersCallback;
        callbacks.on_data = onDataCallback;
        callbacks.on_complete = onCompleteCallback;
        callbacks.is_cancelled = isCancelledCallback;

        CString methodStr = m_firstRequest.httpMethod().utf8();
        CString urlStr = m_firstRequest.url().string().utf8();

        if (m_isCancelled.load() || m_state.load() == State::Canceling) {
            context->cancelled.store(true);
            {
                std::lock_guard<std::mutex> lock(m_streamContextMutex);
                if (m_streamContext == context)
                    m_streamContext.reset();
            }
            break;
        }

        if (znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet: calling net_http_execute_streaming for %s", urlStr.data());
        int32_t res = net_http_execute_streaming(
            engine,
            sessionId,
            methodStr.data(),
            urlStr.data(),
            headerNamePtrs.isEmpty() ? nullptr : headerNamePtrs.span().data(),
            headerValPtrs.isEmpty() ? nullptr : headerValPtrs.span().data(),
            headerNamePtrs.size(),
            bodyBytes.isEmpty() ? nullptr : bodyBytes.span().data(),
            bodyBytes.size(),
            0, // body_ring_id
            &callbacks
        );
        if ((res != 0 && !m_isCancelled.load()) || znetDebugEnabled())
            WTFLogAlways("NetworkDataTaskZNet: net_http_execute_streaming returned %d", res);

        {
            std::lock_guard<std::mutex> lock(m_streamContextMutex);
            m_streamContext.reset();
        }

        if (m_isCancelled.load() || m_state.load() == State::Canceling) {
            context->cancelled.store(true);
            break;
        }

        if (context->redirectRejected.load()) {
            m_state.store(State::Completed);
            break;
        }

        if (context->isRedirected.load()) {
            if (++redirectCount > maxRedirects) {
                m_state.store(State::Completed);
                if (!m_isCancelled.load()) {
                    RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }] {
                        if (protectedTask->m_isCancelled.load())
                            return;
                        protectedTask->setCompleted();
                        if (RefPtr client = protectedTask->client())
                            client->didCompleteWithError(ResourceError(String(), 0, protectedTask->firstRequest().url(), "Too many redirects"_s));
                    });
                }
                break;
            }

            {
                std::lock_guard<std::mutex> lock(m_firstRequestMutex);
                m_firstRequest = WTF::move(context->redirectRequest);
            }
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: Following redirect #%u to %s", redirectCount, m_firstRequest.url().string().utf8().data());
            continue; // Loop to fetch redirected URL!
        }

        if (context->isAuthRetry.load()) {
            if (m_authAttemptCount > 3) {
                m_state.store(State::Completed);
                if (!m_isCancelled.load()) {
                    RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }] {
                        if (protectedTask->m_isCancelled.load())
                            return;
                        protectedTask->setCompleted();
                        if (RefPtr client = protectedTask->client())
                            client->didCompleteWithError(ResourceError("WebKitNetworkError"_s, 401, protectedTask->firstRequest().url(), "Too many authentication attempts"_s));
                    });
                }
                break;
            }
            {
                std::lock_guard<std::mutex> lock(m_firstRequestMutex);
                m_firstRequest = WTF::move(context->authRetryRequest);
            }
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: Retrying with credentials after authentication challenge for %s", m_firstRequest.url().string().utf8().data());
            continue; // Loop to fetch with the Authorization header!
        }

        if (context->authRejected.load()) {
            m_state.store(State::Completed);
            if (!m_isCancelled.load()) {
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }] {
                    if (protectedTask->m_isCancelled.load())
                        return;
                    protectedTask->setCompleted();
                    if (RefPtr client = protectedTask->client())
                        client->didCompleteWithError(cancelledError(protectedTask->firstRequest()));
                });
            }
            break;
        }

        if (!m_isCancelled.load() && !context->downloadFailed.load() && !context->completedDispatched.exchange(true)) {
            RunLoop::mainSingleton().dispatch([protectedTask = Ref { context->task.get() }, res]() mutable {
                if (protectedTask->m_isCancelled.load())
                    return;
                if (protectedTask->m_isDownloadStarted) {
                    if (res == 0)
                        protectedTask->finishDownloadOnMainThread();
                    else
                        protectedTask->finishDownloadWithErrorOnMainThread(ResourceError("z-net"_s, res, protectedTask->firstRequest().url(), makeString("Network request failed in z-net (code="_s, res, ')')));
                    return;
                }
                protectedTask->setCompleted();
                if (RefPtr client = protectedTask->client()) {
                    if (res == 0) {
                        if (znetDebugEnabled())
                            WTFLogAlways("NetworkDataTaskZNet: dispatching didCompleteWithError(success)");
                        client->didCompleteWithError(ResourceError());
                    } else {
                        WTFLogAlways("NetworkDataTaskZNet: failing request url=%s res=%d", protectedTask->firstRequest().url().string().utf8().data(), res);
                        client->didCompleteWithError(ResourceError("z-net"_s, res, protectedTask->firstRequest().url(), makeString("Network request failed in z-net (code="_s, res, ')')));
                    }
                }
            });
        }

        break; // Request done, exit loop
    }
}

// ---- HTTP authentication helpers (401/407 challenges) ----
// Challenge parsing, RFC 1321 MD5, RFC 7617 Basic, and RFC 2617/7616 Digest
// response generation are delegated to safe Rust (`src/engine/http_auth.rs`).
// NTLM and Negotiate challenges fall through to normal response handling.

static String authParameter(const HashMap<String, String, ASCIICaseInsensitiveHash>& parameters, ASCIILiteral name, const String& fallback = { })
{
    auto it = parameters.find(String(name));
    return it != parameters.end() ? it->value : fallback;
}

static String sliceChallengeField(const uint8_t* bufPtr, size_t bufLen, size_t offset, size_t len)
{
    if (!bufPtr || len == 0 || offset > bufLen || len > bufLen - offset)
        return { };
    return String::fromUTF8(std::span<const uint8_t>(bufPtr + offset, len));
}

bool NetworkDataTaskZNet::handleAuthenticationChallenge(std::shared_ptr<StreamContext> context, const ResourceResponse& response, bool isProxy)
{
    String authHeader = response.httpHeaderField(String::fromLatin1(isProxy ? "Proxy-Authenticate" : "WWW-Authenticate"));
    if (authHeader.isEmpty())
        return false;

    CString authHeaderUtf8 = authHeader.utf8();
    ZHttpAuthChallenge selected { };
    if (!Z_HttpAuth_SelectChallenge(authHeaderUtf8.data(), authHeaderUtf8.length(), &selected))
        return false;
    ZHttpAuthBufferGuard challengeGuard(selected.buf_ptr, selected.buf_len);

    bool isDigest = selected.scheme == Z_AUTH_SCHEME_DIGEST;
    String scheme = isDigest ? "Digest"_s : "Basic"_s;
    String realm = sliceChallengeField(selected.buf_ptr, selected.buf_len, selected.realm_offset, selected.realm_len);
    String nonce = sliceChallengeField(selected.buf_ptr, selected.buf_len, selected.nonce_offset, selected.nonce_len);
    String opaque = sliceChallengeField(selected.buf_ptr, selected.buf_len, selected.opaque_offset, selected.opaque_len);
    String algorithm = sliceChallengeField(selected.buf_ptr, selected.buf_len, selected.algorithm_offset, selected.algorithm_len);

    HashMap<String, String, ASCIICaseInsensitiveHash> challengeParameters;
    if (!realm.isEmpty())
        challengeParameters.set("realm"_s, realm);
    if (!nonce.isEmpty())
        challengeParameters.set("nonce"_s, nonce);
    if (!opaque.isEmpty())
        challengeParameters.set("opaque"_s, opaque);
    if (!algorithm.isEmpty())
        challengeParameters.set("algorithm"_s, algorithm);
    if (selected.has_qop)
        challengeParameters.set("qop"_s, "auth"_s);

    auto url = response.url();
    auto port = url.port().value_or(defaultPortForProtocol(url.protocol()).value_or(0));
    ProtectionSpace::ServerType serverType;
    if (isProxy)
        serverType = url.protocolIs("https"_s) ? ProtectionSpace::ServerType::ProxyHTTPS : ProtectionSpace::ServerType::ProxyHTTP;
    else
        serverType = url.protocolIs("https"_s) ? ProtectionSpace::ServerType::HTTPS : ProtectionSpace::ServerType::HTTP;
    ProtectionSpace protectionSpace(url.host().toString(), static_cast<int>(port), serverType,
        realm, isDigest ? ProtectionSpace::AuthenticationScheme::HTTPDigest : ProtectionSpace::AuthenticationScheme::HTTPBasic);

    context->authStatusCode = response.httpStatusCode();
    context->authReasonPhrase = response.httpStatusText();

    auto* session = networkSession();
    auto* storageSession = session ? session->networkStorageSession() : nullptr;

    auto proceedToClientChallenge = [this, context, protectionSpace, responseCopy = ResourceResponse(response), error = ResourceError::transportError(response.url(), response.httpStatusCode(), response.httpStatusText()), scheme, challengeParameters, isProxy](Credential&& proposedCredential) mutable {
        auto finishUnableToAuthenticate = [context]() {
            context->authRejected.store(true);
            context->policyAction.store(WebCore::PolicyAction::Ignore);
            context->policyDispatched.store(true);
            context->policySemaphore.signal();
        };

        RefPtr client = this->client();
        if (!client) {
            finishUnableToAuthenticate();
            return;
        }

        if (proposedCredential.isEmpty() && m_authAttemptCount == 0 && !m_initialCredential.isEmpty())
            proposedCredential = m_initialCredential;

        AuthenticationChallenge authenticationChallenge(protectionSpace, proposedCredential, static_cast<unsigned>(m_authAttemptCount), responseCopy, error);
        client->didReceiveChallenge(WTF::move(authenticationChallenge), NegotiatedLegacyTLS::No,
            [this, context, protectionSpace, responseCopy, scheme, challengeParameters, isProxy](AuthenticationChallengeDisposition disposition, const Credential& credential) mutable {
                if (disposition == AuthenticationChallengeDisposition::UseCredential && !credential.isEmpty()) {
                    if (m_storedCredentialsPolicy == StoredCredentialsPolicy::Use) {
                        if (auto* currentSession = networkSession()) {
                            if (auto* currentStorageSession = currentSession->networkStorageSession()) {
                                if (credential.persistence() == CredentialPersistence::ForSession || credential.persistence() == CredentialPersistence::Permanent)
                                    currentStorageSession->credentialStorage().set(m_partition, credential, protectionSpace, responseCopy.url());
                                if (credential.persistence() == CredentialPersistence::Permanent && static_cast<NetworkSessionZawra*>(currentSession)->persistentCredentialStorageEnabled())
                                    currentStorageSession->saveCredentialToPersistentStorage(protectionSpace, credential);
                            }
                        }
                    }
                    applyCredentialAndRetry(context, credential, scheme, challengeParameters, isProxy);
                    return;
                }

                // PerformDefaultHandling (and Cancel: the shell has no credential
                // prompt and cancels) must not stall the fetch thread. Surface the
                // 401/407 response through the normal response path so its policy
                // decision signals the semaphore.
                if (disposition == AuthenticationChallengeDisposition::PerformDefaultHandling
                    || disposition == AuthenticationChallengeDisposition::Cancel) {
                    context->task->didReceiveResponse(ResourceResponse(responseCopy), NegotiatedLegacyTLS::No, PrivateRelayed::No, std::nullopt, [context](WebCore::PolicyAction action) {
                        context->task->completePolicyDecision(context, action);
                    });
                    return;
                }

                context->authRejected.store(true);
                context->policyAction.store(WebCore::PolicyAction::Ignore);
                context->policyDispatched.store(true);
                context->policySemaphore.signal();
            });
    };

    if (m_storedCredentialsPolicy == StoredCredentialsPolicy::Use && storageSession) {
        if (m_authAttemptCount > 0) {
            // The previously supplied credential was rejected; drop the stored one.
            storageSession->credentialStorage().remove(m_partition, protectionSpace);
        } else {
            Credential storedCredential = storageSession->credentialStorage().get(m_partition, protectionSpace);
            if (!storedCredential.isEmpty() && storedCredential != m_initialCredential) {
                storageSession->credentialStorage().set(m_partition, storedCredential, protectionSpace, response.url());
                applyCredentialAndRetry(context, storedCredential, scheme, challengeParameters, isProxy);
                return true;
            }
        }

        if (session && static_cast<NetworkSessionZawra*>(session)->persistentCredentialStorageEnabled()) {
            storageSession->getCredentialFromPersistentStorage(protectionSpace, nullptr,
                [proceedToClientChallenge = WTF::move(proceedToClientChallenge)](Credential&& credential) mutable {
                    proceedToClientChallenge(WTF::move(credential));
                });
            return true;
        }
    }

    proceedToClientChallenge({ });
    return true;
}

void NetworkDataTaskZNet::applyCredentialAndRetry(std::shared_ptr<StreamContext> context, const Credential& credential, const String& scheme, const HashMap<String, String, ASCIICaseInsensitiveHash>& challengeParameters, bool isProxy)
{
    auto finishRejected = [context]() {
        context->authRejected.store(true);
        context->policyAction.store(WebCore::PolicyAction::Ignore);
        context->policyDispatched.store(true);
        context->policySemaphore.signal();
    };

    CString userUtf8 = credential.user().utf8();
    CString passUtf8 = credential.password().utf8();
    uint8_t* authPtr = nullptr;
    size_t authLen = 0;

    if (equalLettersIgnoringASCIICase(scheme, "basic"_s)) {
        if (Z_HttpAuth_BuildBasicHeader(userUtf8.data(), userUtf8.length(), passUtf8.data(), passUtf8.length(), &authPtr, &authLen) != 0 || !authPtr) {
            WTFLogAlways("NetworkDataTaskZNet: FAILED to build Basic Authorization header for %s", firstRequest().url().string().utf8().data());
            finishRejected();
            return;
        }
    } else if (equalLettersIgnoringASCIICase(scheme, "digest"_s)) {
        String realm = authParameter(challengeParameters, "realm"_s);
        String nonce = authParameter(challengeParameters, "nonce"_s);
        String opaque = authParameter(challengeParameters, "opaque"_s);
        String algorithm = authParameter(challengeParameters, "algorithm"_s, "MD5"_s);
        bool hasQop = !authParameter(challengeParameters, "qop"_s).isEmpty();
        bool isSessionAlgorithm = equalLettersIgnoringASCIICase(algorithm, "md5-sess"_s);

        if (nonce.isEmpty()) {
            finishRejected();
            return;
        }

        String cnonce;
        if (hasQop || isSessionAlgorithm) {
            unsigned char randomBytes[8];
            GRand* random = g_rand_new();
            for (size_t i = 0; i < sizeof(randomBytes); i += 4) {
                guint32 chunk = g_rand_int(random);
                memcpy(randomBytes + i, &chunk, std::min<size_t>(4, sizeof(randomBytes) - i));
            }
            g_rand_free(random);
            cnonce = WTF::toHexString(std::span<const uint8_t>(randomBytes, sizeof(randomBytes)));
        }

        const URL& url = firstRequest().url();
        String uri = url.path().isEmpty() ? "/"_s : url.path().toString();
        if (url.hasQuery())
            uri = makeString(uri, '?', url.query());
        String method = firstRequest().httpMethod().isEmpty() ? "GET"_s : firstRequest().httpMethod();

        CString methodUtf8 = method.utf8();
        CString uriUtf8 = uri.utf8();
        CString realmUtf8 = realm.utf8();
        CString nonceUtf8 = nonce.utf8();
        CString opaqueUtf8 = opaque.utf8();
        CString algorithmUtf8 = algorithm.utf8();
        CString cnonceUtf8 = cnonce.utf8();

        if (Z_HttpAuth_BuildDigestHeader(
                userUtf8.data(), userUtf8.length(),
                passUtf8.data(), passUtf8.length(),
                methodUtf8.data(), methodUtf8.length(),
                uriUtf8.data(), uriUtf8.length(),
                realmUtf8.data(), realmUtf8.length(),
                nonceUtf8.data(), nonceUtf8.length(),
                opaqueUtf8.data(), opaqueUtf8.length(),
                algorithmUtf8.data(), algorithmUtf8.length(),
                cnonceUtf8.data(), cnonceUtf8.length(),
                hasQop,
                &authPtr, &authLen) != 0 || !authPtr) {
            WTFLogAlways("NetworkDataTaskZNet: FAILED to build Digest Authorization header for %s (algorithm=%s)", firstRequest().url().string().utf8().data(), algorithmUtf8.data());
            finishRejected();
            return;
        }
    } else {
        finishRejected();
        return;
    }

    ZHttpAuthBufferGuard authGuard(authPtr, authLen);
    String authorization = String::fromUTF8(std::span<const uint8_t>(authPtr, authLen));

    context->authRetryRequest = firstRequest();
    String headerName = isProxy ? "Proxy-Authorization"_s : "Authorization"_s;
    context->authRetryRequest.setHTTPHeaderField(headerName, authorization);
    context->isAuthRetry.store(true);
    ++m_authAttemptCount;
    context->policyAction.store(WebCore::PolicyAction::Ignore);
    context->policyDispatched.store(true);
    context->policySemaphore.signal();
}

} // namespace WebKit
