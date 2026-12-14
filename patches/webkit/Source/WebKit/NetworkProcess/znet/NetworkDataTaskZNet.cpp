#include "config.h"
#include "NetworkDataTaskZNet.h"

#include "AuthenticationManager.h"
#include "NetworkLoadParameters.h"
#include "NetworkSession.h"
#include <WebCore/Cookie.h>
#include <WebCore/CookieJar.h>
#include <libsoup/soup.h>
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
    bool completedDispatched { false };
    WTF::BinarySemaphore policySemaphore;
    std::atomic<WebCore::PolicyAction> policyAction { WebCore::PolicyAction::Ignore };
    std::atomic<bool> policyDispatched { false };

    // Redirection tracking
    bool isRedirected { false };
    ResourceRequest redirectRequest;
    bool redirectRejected { false };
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
    if (znetDebugEnabled())
        WTFLogAlways("NetworkDataTaskZNet::cancel() called for %s", m_firstRequest.url().string().utf8().data());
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

            // Drop ZNetFetcher stack references to shared StringImpls before dispatching response to main thread.
            contentType = { };
            location = { };

            RunLoop::mainSingleton().dispatch([ctx, response = WTF::move(response), isRedirect, location = WTF::move(isolatedLocation), setCookieHeaders = WTF::move(setCookieHeaders)]() mutable {
                if (ctx->cancelled.load() || ctx->task->isCancelled()) {
                    if (isRedirect)
                        ctx->redirectRejected = true;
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
                            if (GUri* origin = g_uri_parse(response->url().string().utf8().data(), static_cast<GUriFlags>(SOUP_HTTP_URI_FLAGS), nullptr)) {
                                Vector<WebCore::Cookie> cookies;
                                cookies.reserveInitialCapacity(setCookieHeaders.size());
                                for (const auto& raw : setCookieHeaders) {
                                    if (SoupCookie* soupCookie = soup_cookie_parse(raw.utf8().data(), origin)) {
                                        cookies.append(WebCore::Cookie { soupCookie });
                                        soup_cookie_free(soupCookie);
                                    }
                                }
                                g_uri_unref(origin);
                                if (!cookies.isEmpty())
                                    storageSession->setCookies(cookies, response->url(), ctx->task->firstRequest().firstPartyForCookies());
                            }
                        }
                    }
                }

                if (isRedirect) {
                    URL redirectURL = URL(ctx->task->firstRequest().url(), location);
                    if (!redirectURL.hasFragmentIdentifier() && ctx->task->firstRequest().url().hasFragmentIdentifier())
                        redirectURL.setFragmentIdentifier(ctx->task->firstRequest().url().fragmentIdentifier());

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
                    bool isCrossOrigin = !protocolHostAndPortAreEqual(ctx->task->firstRequest().url(), redirectRequest.url());
                    if (isCrossOrigin) {
                        redirectRequest.clearHTTPAuthorization();
                        redirectRequest.clearHTTPOrigin();
                    }

                    // HTTPS to HTTP downgrade: strip referer
                    if (!redirectRequest.url().protocolIs("https"_s) && protocolIs(redirectRequest.httpReferrer(), "https"_s))
                        redirectRequest.clearHTTPReferrer();

                    if (RefPtr client = ctx->task->client()) {
                        client->willPerformHTTPRedirection(WTF::move(*response), WTF::move(redirectRequest), [ctx](ResourceRequest&& newRequest) {
                            if (!ctx->cancelled.load() && !ctx->task->isCancelled()) {
                                if (newRequest.isNull()) {
                                    ctx->redirectRejected = true;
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

                                    ctx->isRedirected = true;
                                    ctx->redirectRequest = WTF::move(newRequest);
                                }
                            } else {
                                ctx->redirectRejected = true;
                            }
                            ctx->policyAction.store(WebCore::PolicyAction::Ignore);
                            ctx->policyDispatched.store(true);
                            ctx->policySemaphore.signal();
                        });
                    } else {
                        ctx->redirectRejected = true;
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
                    ctx->policyAction.store(action);
                    ctx->policyDispatched.store(true);
                    ctx->policySemaphore.signal();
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
            if (ctx->policyAction.load() != WebCore::PolicyAction::Use)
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
            if (!ctx || ctx->completedDispatched)
                return;
            ctx->completedDispatched = true;

            if (ctx->isRedirected) {
                // Intermediate redirect complete; do not dispatch didCompleteWithError to client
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
            if (ctx->isRedirected)
                return true; // Stop reading 3xx body early and proceed to fetch the redirect target
            if (ctx->policyDispatched.load() && ctx->policyAction.load() != WebCore::PolicyAction::Use) {
                if (znetDebugEnabled())
                    WTFLogAlways("NetworkDataTaskZNet: isCancelled true: policyAction=%u", static_cast<unsigned>(ctx->policyAction.load()));
                return true;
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

        if (context->isRedirected) {
            if (context->redirectRejected) {
                m_state.store(State::Completed);
                break;
            }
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

            m_firstRequest = WTF::move(context->redirectRequest);
            if (znetDebugEnabled())
                WTFLogAlways("NetworkDataTaskZNet: Following redirect #%u to %s", redirectCount, m_firstRequest.url().string().utf8().data());
            continue; // Loop to fetch redirected URL!
        }

        if (!context->completedDispatched) {
            context->completedDispatched = true;
            RunLoop::mainSingleton().dispatch([protectedTask = Ref { context->task.get() }, res]() mutable {
                if (protectedTask->isCancelled())
                    return;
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

} // namespace WebKit
