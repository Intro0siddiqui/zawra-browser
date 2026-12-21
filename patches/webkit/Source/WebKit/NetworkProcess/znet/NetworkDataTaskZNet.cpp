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
#include <gcrypt.h>
#include <wtf/HexNumber.h>
#include <wtf/text/Base64.h>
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
}

namespace WebKit {
using namespace WebCore;

static bool znetDebugEnabled()
{
    static const bool enabled = [] {
        char buf[64];
        size_t len = 0;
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

    if (!secFetchDest.isEmpty()) {
        if (equalLettersIgnoringASCIICase(secFetchDest, "document"_s))
            return "document";
        if (equalLettersIgnoringASCIICase(secFetchDest, "iframe"_s) || equalLettersIgnoringASCIICase(secFetchDest, "frame"_s))
            return "subdocument";
        if (equalLettersIgnoringASCIICase(secFetchDest, "script"_s) || equalLettersIgnoringASCIICase(secFetchDest, "worker"_s))
            return "script";
        if (equalLettersIgnoringASCIICase(secFetchDest, "style"_s))
            return "stylesheet";
        if (equalLettersIgnoringASCIICase(secFetchDest, "image"_s))
            return "image";
        if (equalLettersIgnoringASCIICase(secFetchDest, "font"_s))
            return "font";
        if (equalLettersIgnoringASCIICase(secFetchDest, "video"_s) || equalLettersIgnoringASCIICase(secFetchDest, "audio"_s))
            return "media";
        if (equalLettersIgnoringASCIICase(secFetchDest, "empty"_s))
            return "xmlhttprequest";
    }

    if (!acceptHeader.isEmpty()) {
        if (acceptHeader.contains("text/html"_s))
            return "document";
        if (acceptHeader.contains("text/css"_s))
            return "stylesheet";
        if (acceptHeader.contains("image/"_s))
            return "image";
    }

    StringView path = request.url().path();
    if (path.endsWithIgnoringASCIICase(".js"_s) || path.endsWithIgnoringASCIICase(".mjs"_s))
        return "script";
    if (path.endsWithIgnoringASCIICase(".css"_s))
        return "stylesheet";
    if (path.endsWithIgnoringASCIICase(".png"_s) || path.endsWithIgnoringASCIICase(".jpg"_s)
        || path.endsWithIgnoringASCIICase(".jpeg"_s) || path.endsWithIgnoringASCIICase(".gif"_s)
        || path.endsWithIgnoringASCIICase(".webp"_s) || path.endsWithIgnoringASCIICase(".svg"_s))
        return "image";
    if (path.endsWithIgnoringASCIICase(".woff2"_s) || path.endsWithIgnoringASCIICase(".woff"_s)
        || path.endsWithIgnoringASCIICase(".ttf"_s))
        return "font";

    return "other";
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
    case Mode::Default:
        net_session_clear_proxy(engine, sessionId);
        return;
    case Mode::NoProxy:
        net_session_set_proxy(engine, sessionId, 1, nullptr, nullptr, nullptr, nullptr);
        return;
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
        net_session_set_proxy(
            engine,
            sessionId,
            modeInt,
            httpProxy.isEmpty() ? nullptr : httpProxy.data(),
            httpsProxy.isEmpty() ? nullptr : httpsProxy.data(),
            noProxy.isEmpty() ? nullptr : noProxy.data(),
            nullptr
        );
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
        WTFLogAlways("NetworkDataTaskZNet::cancel() called for %s", m_firstRequest.url().string().utf8().data());
    }
    m_isCancelled.store(true);
    m_state.store(State::Canceling);
    std::shared_ptr<StreamContext> ctx;
    {
        std::lock_guard<std::mutex> lock(m_streamContextMutex);
        ctx = m_streamContext;
    }
    if (ctx) {
        ctx->cancelled.store(true);
        ctx->policySemaphore.signal();
    }
    if (m_thread) {
        if (m_thread.get() != &Thread::currentSingleton())
            m_thread->waitForCompletion();
        m_thread = nullptr;
    }
    m_state.store(State::Completed);
}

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
            CString credentials = makeString(user, ":"_s, password).utf8();
            String authorization = makeString("Basic "_s, base64EncodeToString(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(credentials.data()), credentials.length())));
            m_firstRequest.setHTTPHeaderField(HTTPHeaderName::Authorization, WTF::move(authorization));
        }
    }

    if (auto* zawraSession = static_cast<NetworkSessionZawra*>(session)) {
        // Accept-Language (formerly applied by SoupSession).
        const CString& languages = zawraSession->zNetworkSession().acceptLanguages();
        if (!languages.isNull() && !languages.isEmpty() && m_firstRequest.httpHeaderField(HTTPHeaderName::AcceptLanguage).isEmpty())
            m_firstRequest.setHTTPHeaderField(HTTPHeaderName::AcceptLanguage, String::fromUTF8(languages.data()));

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

    m_state.store(State::Running);
    m_thread = Thread::create("ZNetFetcher"_s, [this, protectedThis = Ref { *this }, sessionId] {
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
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            if (m_isCancelled.load()) return;
            if (RefPtr client = this->client())
                client->didCompleteWithError(ResourceError(String(), 0, m_firstRequest.url(), "Failed to initialize z-net engine"_s));
        });
        m_state.store(State::Completed);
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
            if (sieveDecision == 1) {
                if (znetDebugEnabled())
                    WTFLogAlways("NetworkDataTaskZNet: [ZAWRA-SIEVE] Blocked %s (type=%s, method=%s, source=%s)",
                        sieveUrl.data(), sieveReqType, sieveMethod.data(), sieveSourceUrl.data());
                m_state.store(State::Completed);
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, blockedUrl = url.isolatedCopy()]() mutable {
                    if (protectedTask->isCancelled())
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
                    if (protectedTask->isCancelled())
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
                        if (protectedTask->isCancelled())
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

        for (auto& header : m_firstRequest.httpHeaderFields()) {
            headerNames.append(header.key.utf8());
            headerValues.append(header.value.utf8());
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
                                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, path = fileData.filename.isolatedCopy()] {
                                    if (protectedTask->isCancelled())
                                        return;
                                    protectedTask->setCompleted();
                                    if (RefPtr client = protectedTask->client())
                                        client->didCompleteWithError(ResourceError("z-net"_s, -1, protectedTask->firstRequest().url(), makeString("Failed to read upload file: "_s, path)));
                                });
                                m_state.store(State::Completed);
                                bodyError = true;
                            }
                        },
                        [&](const WebCore::FormDataElement::EncodedBlobData& blobData) {
                            WTFLogAlways("NetworkDataTaskZNet: FAILED unresolved Blob in upload body url=%s", blobData.url.string().utf8().data());
                            RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }, blobUrl = blobData.url.string().isolatedCopy()] {
                                if (protectedTask->isCancelled())
                                    return;
                                protectedTask->setCompleted();
                                if (RefPtr client = protectedTask->client())
                                    client->didCompleteWithError(ResourceError("z-net"_s, -1, protectedTask->firstRequest().url(), makeString("Unresolved upload blob: "_s, blobUrl)));
                            });
                            m_state.store(State::Completed);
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
            m_streamContext = context;
        }

        auto onHeadersCallback = [](uint16_t status, const char* reason, size_t headerCount, const char* const* names, const char* const* values, void* userData) {
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: onHeadersCallback status=%u, count=%zu", status, headerCount);
            auto* rawCtx = static_cast<StreamContext*>(userData);
            if (!rawCtx || rawCtx->cancelled.load() || rawCtx->task->isCancelled())
                return;
            auto ctx = rawCtx->shared_from_this();

            auto response = WTF::makeUnique<ResourceResponse>();
            response->setURL(ctx->task->firstRequest().url().isolatedCopy());
            response->setHTTPStatusCode(status);
            if (reason)
                response->setHTTPStatusText(String::fromLatin1(reason));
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

            RunLoop::mainSingleton().dispatch([ctx, response = WTF::move(response), isRedirect, location = WTF::move(isolatedLocation), setCookieHeaders = WTF::move(setCookieHeaders)]() mutable {
                if (ctx->cancelled.load() || ctx->task->isCancelled()) {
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
            ctx->responseDispatched = true;
        };

        auto onDataCallback = [](const uint8_t* chunk, size_t chunkLen, void* userData) {
            auto* ctx = static_cast<StreamContext*>(userData);
            if (!ctx || ctx->cancelled.load() || ctx->task->isCancelled() || !chunk || chunkLen == 0)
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
                    if (protectedTask->isCancelled())
                        return;
                    if (protectedTask->m_download)
                        protectedTask->m_download->didReceiveData(writtenCount, 0, 0);
                });
                return;
            }

            if (action != WebCore::PolicyAction::Use)
                return;

            auto bodyData = SharedBuffer::create(std::span<const uint8_t>(chunk, chunkLen));
            RunLoop::mainSingleton().dispatch([protectedTask = Ref { ctx->task.get() }, bodyData = WTF::move(bodyData)]() mutable {
                if (protectedTask->isCancelled())
                    return;
                if (RefPtr client = protectedTask->client())
                    client->didReceiveData(bodyData.get());
            });
        };

        auto onCompleteCallback = [](bool /*keepAlive*/, void* userData) {
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: onCompleteCallback");
            auto* ctx = static_cast<StreamContext*>(userData);
            if (!ctx || ctx->completedDispatched.exchange(true))
                return;

            if (ctx->isRedirected.load() || ctx->redirectRejected.load() || ctx->isAuthRetry.load() || ctx->authRejected.load()) {
                // Intermediate redirect/auth complete; do not dispatch didCompleteWithError to client
                return;
            }

            if (ctx->downloadFailed.load())
                return;

            if (ctx->downloadStarted.load()) {
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { ctx->task.get() }] {
                    protectedTask->finishDownloadOnMainThread();
                });
                return;
            }

            RunLoop::mainSingleton().dispatch([protectedTask = Ref { ctx->task.get() }]() mutable {
                if (protectedTask->isCancelled())
                    return;
                protectedTask->setCompleted();
                if (RefPtr client = protectedTask->client())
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
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }] {
                    if (protectedTask->isCancelled())
                        return;
                    protectedTask->setCompleted();
                    if (RefPtr client = protectedTask->client())
                        client->didCompleteWithError(ResourceError(String(), 0, protectedTask->firstRequest().url(), "Too many redirects"_s));
                });
                m_state.store(State::Completed);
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
                RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }] {
                    if (protectedTask->isCancelled())
                        return;
                    protectedTask->setCompleted();
                    if (RefPtr client = protectedTask->client())
                        client->didCompleteWithError(ResourceError("WebKitNetworkError"_s, 401, protectedTask->firstRequest().url(), "Too many authentication attempts"_s));
                });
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
            RunLoop::mainSingleton().dispatch([protectedTask = Ref { *this }] {
                if (protectedTask->isCancelled())
                    return;
                protectedTask->setCompleted();
                if (RefPtr client = protectedTask->client())
                    client->didCompleteWithError(cancelledError(protectedTask->firstRequest()));
            });
            break;
        }

        if (!context->downloadFailed.load() && !context->completedDispatched.exchange(true)) {
            RunLoop::mainSingleton().dispatch([protectedTask = Ref { context->task.get() }, res]() mutable {
                if (protectedTask->isCancelled())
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
// Basic and Digest are supported (Digest via libgcrypt MD5). NTLM and
// Negotiate challenges fall through to normal response handling.

struct ParsedAuthChallenge {
    String scheme;
    HashMap<String, String, ASCIICaseInsensitiveHash> parameters;
};

static Vector<String> splitAuthHeaderValue(const String& value, UChar separator)
{
    Vector<String> result;
    StringBuilder current;
    bool inQuotes = false;
    bool escaped = false;
    for (size_t i = 0; i < value.length(); ++i) {
        auto character = value[i];
        if (escaped) {
            current.append(character);
            escaped = false;
            continue;
        }
        if (character == '\\' && inQuotes) {
            current.append(character);
            escaped = true;
            continue;
        }
        if (character == '"')
            inQuotes = !inQuotes;
        if (character == separator && !inQuotes) {
            result.append(current.toString());
            current.clear();
            continue;
        }
        current.append(character);
    }
    result.append(current.toString());
    return result;
}

static String unquoteAuthParameter(String value)
{
    value = value.trim(isASCIIWhitespace<char16_t>);
    if (value.length() >= 2 && value[0] == '"' && value[value.length() - 1] == '"') {
        StringBuilder builder;
        bool escaped = false;
        for (size_t i = 1; i + 1 < value.length(); ++i) {
            auto character = value[i];
            if (escaped) {
                builder.append(character);
                escaped = false;
            } else if (character == '\\')
                escaped = true;
            else
                builder.append(character);
        }
        return builder.toString();
    }
    return value;
}

static Vector<ParsedAuthChallenge> parseAuthChallenges(const String& headerValue)
{
    Vector<ParsedAuthChallenge> challenges;
    for (auto& segment : splitAuthHeaderValue(headerValue, ',')) {
        String trimmed = segment.trim(isASCIIWhitespace<char16_t>);
        if (trimmed.isEmpty())
            continue;
        auto spacePosition = trimmed.find(' ');
        ParsedAuthChallenge challenge;
        challenge.scheme = spacePosition == notFound ? trimmed : trimmed.left(spacePosition);
        if (spacePosition != notFound) {
            String rest = trimmed.substring(spacePosition + 1);
            for (auto& parameter : splitAuthHeaderValue(rest, ',')) {
                auto equalsPosition = parameter.find('=');
                if (equalsPosition == notFound)
                    continue;
                String name = parameter.left(equalsPosition).trim(isASCIIWhitespace<char16_t>);
                String value = unquoteAuthParameter(parameter.substring(equalsPosition + 1));
                if (!name.isEmpty())
                    challenge.parameters.set(name, WTF::move(value));
            }
        }
        challenges.append(WTF::move(challenge));
    }
    return challenges;
}

static String authParameter(const HashMap<String, String, ASCIICaseInsensitiveHash>& parameters, ASCIILiteral name, const String& fallback = { })
{
    auto it = parameters.find(String(name));
    return it != parameters.end() ? it->value : fallback;
}

static String md5Hex(const String& input)
{
    static std::once_flag once;
    std::call_once(once, [] { gcry_check_version(nullptr); });

    CString utf8 = input.utf8();
    gcry_md_hd_t handle = nullptr;
    if (gcry_md_open(&handle, GCRY_MD_MD5, 0))
        return { };
    gcry_md_write(handle, utf8.data(), utf8.length());
    const unsigned char* digest = gcry_md_read(handle, 0);
    String result = WTF::toHexString(std::span<const uint8_t>(digest, gcry_md_get_algo_dlen(GCRY_MD_MD5)));
    gcry_md_close(handle);
    return result;
}

static String quoteAuthParameter(const String& value)
{
    StringBuilder builder;
    builder.append('"');
    for (size_t i = 0; i < value.length(); ++i) {
        auto character = value[i];
        if (character == '"' || character == '\\')
            builder.append('\\');
        builder.append(character);
    }
    builder.append('"');
    return builder.toString();
}

static bool digestParametersSupported(const HashMap<String, String, ASCIICaseInsensitiveHash>& parameters)
{
    if (authParameter(parameters, "nonce"_s).isEmpty())
        return false;
    String algorithm = authParameter(parameters, "algorithm"_s, "MD5"_s);
    if (!equalLettersIgnoringASCIICase(algorithm, "md5"_s) && !equalLettersIgnoringASCIICase(algorithm, "md5-sess"_s))
        return false;
    String qop = authParameter(parameters, "qop"_s);
    if (!qop.isEmpty()) {
        bool hasAuth = false;
        for (auto& token : qop.split(','))
            if (equalLettersIgnoringASCIICase(token.trim(isASCIIWhitespace<char16_t>), "auth"_s))
                hasAuth = true;
        if (!hasAuth)
            return false;
    }
    return true;
}

bool NetworkDataTaskZNet::handleAuthenticationChallenge(std::shared_ptr<StreamContext> context, const ResourceResponse& response, bool isProxy)
{
    String authHeader = response.httpHeaderField(String::fromLatin1(isProxy ? "Proxy-Authenticate" : "WWW-Authenticate"));
    if (authHeader.isEmpty())
        return false;

    auto challenges = parseAuthChallenges(authHeader);

    // Prefer Basic, then Digest; other schemes (NTLM, Negotiate, Bearer)
    // fall through to normal response handling.
    const ParsedAuthChallenge* selected = nullptr;
    for (auto& challenge : challenges) {
        if (equalLettersIgnoringASCIICase(challenge.scheme, "basic"_s)) {
            selected = &challenge;
            break;
        }
    }
    if (!selected) {
        for (auto& challenge : challenges) {
            if (equalLettersIgnoringASCIICase(challenge.scheme, "digest"_s) && digestParametersSupported(challenge.parameters)) {
                selected = &challenge;
                break;
            }
        }
    }
    if (!selected)
        return false;

    ParsedAuthChallenge challenge = *selected;
    bool isDigest = equalLettersIgnoringASCIICase(challenge.scheme, "digest"_s);

    auto url = response.url();
    auto port = url.port().value_or(defaultPortForProtocol(url.protocol()).value_or(0));
    ProtectionSpace::ServerType serverType;
    if (isProxy)
        serverType = url.protocolIs("https"_s) ? ProtectionSpace::ServerType::ProxyHTTPS : ProtectionSpace::ServerType::ProxyHTTP;
    else
        serverType = url.protocolIs("https"_s) ? ProtectionSpace::ServerType::HTTPS : ProtectionSpace::ServerType::HTTP;
    ProtectionSpace protectionSpace(url.host().toString(), static_cast<int>(port), serverType,
        authParameter(challenge.parameters, "realm"_s), isDigest ? ProtectionSpace::AuthenticationScheme::HTTPDigest : ProtectionSpace::AuthenticationScheme::HTTPBasic);

    context->authStatusCode = response.httpStatusCode();
    context->authReasonPhrase = response.httpStatusText();

    auto* session = networkSession();
    auto* storageSession = session ? session->networkStorageSession() : nullptr;

    auto proceedToClientChallenge = [this, context, protectionSpace, responseCopy = ResourceResponse(response), error = ResourceError::transportError(response.url(), response.httpStatusCode(), response.httpStatusText()), challenge, isProxy](Credential&& proposedCredential) mutable {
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
            [this, context, protectionSpace, responseCopy, challenge, isProxy](AuthenticationChallengeDisposition disposition, const Credential& credential) mutable {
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
                    applyCredentialAndRetry(context, credential, challenge.scheme, challenge.parameters, isProxy);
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
                applyCredentialAndRetry(context, storedCredential, challenge.scheme, challenge.parameters, isProxy);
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

    String authorization;
    if (equalLettersIgnoringASCIICase(scheme, "basic"_s)) {
        CString credentials = makeString(credential.user(), ":"_s, credential.password()).utf8();
        authorization = makeString("Basic "_s, base64EncodeToString(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(credentials.data()), credentials.length())));
    } else if (equalLettersIgnoringASCIICase(scheme, "digest"_s)) {
        String realm = authParameter(challengeParameters, "realm"_s);
        String nonce = authParameter(challengeParameters, "nonce"_s);
        String opaque = authParameter(challengeParameters, "opaque"_s);
        String algorithm = authParameter(challengeParameters, "algorithm"_s, "MD5"_s);
        String qopParameter = authParameter(challengeParameters, "qop"_s);
        bool hasQop = !qopParameter.isEmpty();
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

        String ha1 = md5Hex(makeString(credential.user(), ":"_s, realm, ":"_s, credential.password()));
        if (isSessionAlgorithm)
            ha1 = md5Hex(makeString(ha1, ":"_s, nonce, ":"_s, cnonce));
        String ha2 = md5Hex(makeString(firstRequest().httpMethod().isEmpty() ? "GET"_s : firstRequest().httpMethod(), ":"_s, uri));
        String responseDigest = hasQop
            ? md5Hex(makeString(ha1, ":"_s, nonce, ":00000001:"_s, cnonce, ":auth:"_s, ha2))
            : md5Hex(makeString(ha1, ":"_s, nonce, ":"_s, ha2));

        StringBuilder builder;
        builder.append("Digest username="_s, quoteAuthParameter(credential.user()), ", realm="_s, quoteAuthParameter(realm), ", nonce="_s, quoteAuthParameter(nonce), ", uri="_s, quoteAuthParameter(uri), ", response="_s, quoteAuthParameter(responseDigest));
        if (!opaque.isEmpty())
            builder.append(", opaque="_s, quoteAuthParameter(opaque));
        if (!equalLettersIgnoringASCIICase(algorithm, "md5"_s))
            builder.append(", algorithm="_s, algorithm);
        if (hasQop)
            builder.append(", qop=auth, nc=00000001, cnonce="_s, quoteAuthParameter(cnonce));
        authorization = builder.toString();
    } else {
        finishRejected();
        return;
    }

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
