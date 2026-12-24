/*
 * Copyright (C) 2019 Apple Inc. All rights reserved.
 * Copyright (C) 2026 Zawra Project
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
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"
#include "zawra/WebSocketTaskZawra.h"

#include "NetworkProcess.h"
#include "NetworkSession.h"
#include "NetworkSessionZawra.h"
#include "NetworkSocketChannel.h"
#include <WebCore/AuthenticationChallenge.h>
#include <WebCore/Cookie.h>
#include <WebCore/Credential.h>
#include <WebCore/CredentialStorage.h>
#include <WebCore/DeprecatedGlobalSettings.h>
#include <WebCore/NetworkStorageSession.h>
#include <WebCore/ResourceResponse.h>
#include <WebCore/ThreadableWebSocketChannel.h>
#include <WebCore/ZawraNetworkSession.h>
#include <cstdio>
#include <random>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/text/Base64.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>

extern "C" {
ssize_t net_ws_build_handshake(const uint8_t* hostPtr, size_t hostLen, const uint8_t* pathPtr, size_t pathLen, const uint8_t* keyPtr, size_t keyLen, uint8_t* outBuf, size_t outCap);
int32_t net_ws_verify_accept(const uint8_t* keyPtr, size_t keyLen, const uint8_t* acceptPtr, size_t acceptLen);
ssize_t net_ws_encode_frame(uint8_t opcode, uint8_t fin, const uint8_t* payloadPtr, size_t payloadLen, const uint8_t* maskKeyPtr, uint8_t* outBuf, size_t outCap);
ssize_t net_ws_decode_frame(const uint8_t* inPtr, size_t inLen, uint8_t* outOpcode, uint8_t* outFin, uint8_t* outPayloadPtr, size_t outPayloadCap, size_t* outPayloadLen);
int64_t net_ws_connect(const uint8_t* hostPtr, size_t hostLen, uint16_t port, int32_t useTls, uint32_t timeoutMs);
ssize_t net_ws_send_raw(int64_t handle, const uint8_t* dataPtr, size_t dataLen);
ssize_t net_ws_recv_raw(int64_t handle, uint8_t* outPtr, size_t outCap, uint32_t timeoutMs);
int32_t net_ws_close_conn(int64_t handle);
// Rust helpers from src/engine/page_registry.rs (also declared in include/zawra_ffi.h)
void Z_PageReg_FreeBuffer(uint8_t* ptr, size_t len);
uint16_t Z_WS_DefaultPort(bool isSecure);
int32_t Z_WS_NormalizeHostHeader(const uint8_t* hostPtr, size_t hostLen, uint16_t port, bool isSecure, uint8_t** outPtr, size_t* outLen);
int32_t Z_WS_NormalizeRequestPath(const uint8_t* pathPtr, size_t pathLen, const uint8_t* queryPtr, size_t queryLen, uint8_t** outPtr, size_t* outLen);
int32_t Z_WS_NormalizeSubprotocols(const uint8_t* rawPtr, size_t rawLen, uint8_t** outPtr, size_t* outLen);
bool Z_WS_IsReservedHandshakeHeader(const uint8_t* namePtr, size_t nameLen);
int32_t Z_WS_FormatExtraHeader(const uint8_t* namePtr, size_t nameLen, const uint8_t* valPtr, size_t valLen, uint8_t** outPtr, size_t* outLen);
bool Z_WS_HeaderContainsToken(const uint8_t* valuePtr, size_t valueLen, const uint8_t* tokenPtr, size_t tokenLen);
bool Z_WS_ValidateCloseCode(uint16_t code);
bool Z_WS_ValidateUtf8(const uint8_t* ptr, size_t len);
ssize_t Z_WS_FindHeaderEnd(const uint8_t* bufPtr, size_t bufLen);
int32_t Z_WS_ParseStatusLine(const uint8_t* linePtr, size_t lineLen, int32_t* outStatusCode, uint8_t** outVerPtr, size_t* outVerLen, uint8_t** outReasonPtr, size_t* outReasonLen);
bool Z_WS_ValidateUpgradeResponse(int32_t statusCode, const uint8_t* upgradePtr, size_t upgradeLen, const uint8_t* connPtr, size_t connLen, int32_t acceptResult);
int32_t Z_WS_BuildClosePayload(uint16_t code, const uint8_t* reasonPtr, size_t reasonLen, uint8_t** outPtr, size_t* outLen);
uint16_t Z_WS_MapCloseCodeOnEof(uint8_t state, uint16_t sentCloseCode, bool isError);
}

namespace WebKit {
using namespace WebCore;

WTF_MAKE_TZONE_ALLOCATED_IMPL(WebSocketTask);

static String takeRustString(uint8_t* ptr, size_t len)
{
    if (!ptr)
        return String();
    String s = len ? String::fromUTF8(std::span<const uint8_t>(ptr, len)) : String();
    Z_PageReg_FreeBuffer(ptr, len);
    return s;
}

static bool headerNameEquals(StringView name, ASCIILiteral expected)
{
    return equalLettersIgnoringASCIICase(name, expected);
}

static String headerValue(const Vector<std::pair<String, String>>& headers, ASCIILiteral name)
{
    for (auto& header : headers) {
        if (headerNameEquals(header.first, name))
            return header.second;
    }
    return String();
}

static bool headerValueContainsToken(const Vector<std::pair<String, String>>& headers, ASCIILiteral name, ASCIILiteral token)
{
    CString valUtf8 = headerValue(headers, name).utf8();
    return Z_WS_HeaderContainsToken(
        reinterpret_cast<const uint8_t*>(valUtf8.data()), valUtf8.length(),
        reinterpret_cast<const uint8_t*>(token.characters()), token.length());
}

Ref<WebSocketTask> WebSocketTask::create(NetworkSocketChannel& channel, WebCore::ResourceRequest&& request, const String& protocol, bool shouldBlockCookies)
{
    return adoptRef(*new WebSocketTask(channel, WTF::move(request), protocol, shouldBlockCookies));
}

WebSocketTask::WebSocketTask(NetworkSocketChannel& channel, WebCore::ResourceRequest&& request, const String& protocol, bool shouldBlockCookies)
    : m_channel(channel)
    , m_request(WTF::move(request))
    , m_protocolParameter(protocol)
    , m_shouldBlockCookies(shouldBlockCookies)
    , m_delayFailTimer(RunLoop::mainSingleton(), "WebSocketTask::DelayFailTimer"_s, this, &WebSocketTask::delayFailTimerFired)
    , m_pollTimer(RunLoop::mainSingleton(), "WebSocketTask::PollTimer"_s, this, &WebSocketTask::pollRead)
{
    startConnect();
}

WebSocketTask::~WebSocketTask()
{
    cancel();
}

void WebSocketTask::cancel()
{
    m_cancelled = true;
    teardownConnection();
}

void WebSocketTask::resume()
{
}

void WebSocketTask::startConnect()
{
    const URL& url = m_request.url();
    bool isSecure = url.protocolIs("wss"_s);
    String host = url.host().toString();
    unsigned port = url.port().value_or(Z_WS_DefaultPort(isSecure));
    CString hostUtf8 = host.utf8();

    constexpr uint32_t kConnectTimeoutMs = 10000;
    m_wsHandle = net_ws_connect(
        reinterpret_cast<const uint8_t*>(hostUtf8.data()),
        hostUtf8.length(),
        static_cast<uint16_t>(port),
        isSecure ? 1 : 0,
        kConnectTimeoutMs);
    if (m_wsHandle <= 0) {
        fprintf(stderr, "[ZAWRA-WS] net_ws_connect failed: host=%s port=%u tls=%d rc=%lld\n",
            hostUtf8.data(), port, isSecure ? 1 : 0, static_cast<long long>(m_wsHandle));
        int64_t rc = m_wsHandle;
        m_wsHandle = 0;
        if (rc == -3)
            didFailConnectionError("TLS handshake or certificate verification failed"_s);
        else if (rc == -4)
            didFailConnectionError("WebSocket connection timed out"_s);
        else
            didFailConnectionError(makeString("WebSocket connect failed ("_s, static_cast<long long>(rc), ')'));
        return;
    }

    sendHandshakeRequest();
}

void WebSocketTask::sendHandshakeRequest()
{
    m_state = State::Handshaking;

    const URL& url = m_request.url();
    bool isSecure = url.protocolIs("wss"_s);
    CString rawHostUtf8 = url.host().toString().utf8();
    uint16_t port = static_cast<uint16_t>(url.port().value_or(0));
    uint8_t* normHostPtr = nullptr;
    size_t normHostLen = 0;
    String hostHeader;
    if (Z_WS_NormalizeHostHeader(reinterpret_cast<const uint8_t*>(rawHostUtf8.data()), rawHostUtf8.length(), port, isSecure, &normHostPtr, &normHostLen) == 0)
        hostHeader = takeRustString(normHostPtr, normHostLen);
    else {
        fprintf(stderr, "[ZAWRA-WS] Z_WS_NormalizeHostHeader failed for host=%s\n", rawHostUtf8.data());
        didFail("WebSocket invalid host header"_s);
        return;
    }

    // 16-byte random nonce, base64-encoded.
    unsigned char randomBytes[16];
    std::random_device rd;
    for (size_t i = 0; i < sizeof(randomBytes); i += 4) {
        uint32_t chunk = rd();
        memcpy(randomBytes + i, &chunk, std::min<size_t>(4, sizeof(randomBytes) - i));
    }
    m_websocketKey = base64EncodeToString(std::span<const uint8_t>(randomBytes, sizeof(randomBytes)));

    // Notify the channel about the handshake request, with the WebSocket
    // upgrade headers added (like the former soup "starting" signal did).
    if (!m_didSendHandshakeRequest) {
        m_didSendHandshakeRequest = true;
        ResourceRequest handshakeRequest = m_request;
        handshakeRequest.setHTTPHeaderField(String::fromLatin1("Host"), hostHeader);
        handshakeRequest.setHTTPHeaderField(String::fromLatin1("Upgrade"), "websocket"_s);
        handshakeRequest.setHTTPHeaderField(String::fromLatin1("Connection"), "Upgrade"_s);
        handshakeRequest.setHTTPHeaderField(String::fromLatin1("Sec-WebSocket-Key"), m_websocketKey);
        handshakeRequest.setHTTPHeaderField(String::fromLatin1("Sec-WebSocket-Version"), "13"_s);
        if (!m_protocolParameter.split(',').isEmpty())
            handshakeRequest.setHTTPHeaderField(String::fromLatin1("Sec-WebSocket-Protocol"), m_protocolParameter);
        if (RefPtr channel = m_channel.get())
            channel->didSendHandshakeRequest(WTF::move(handshakeRequest));
    }

    CString rawPathUtf8 = url.path().toString().utf8();
    CString rawQueryUtf8 = url.hasQuery() ? url.query().toString().utf8() : CString();
    uint8_t* normPathPtr = nullptr;
    size_t normPathLen = 0;
    String requestPath;
    if (Z_WS_NormalizeRequestPath(
            reinterpret_cast<const uint8_t*>(rawPathUtf8.data()), rawPathUtf8.length(),
            reinterpret_cast<const uint8_t*>(rawQueryUtf8.data()), rawQueryUtf8.length(),
            &normPathPtr, &normPathLen) == 0)
        requestPath = takeRustString(normPathPtr, normPathLen);
    else {
        fprintf(stderr, "[ZAWRA-WS] Z_WS_NormalizeRequestPath failed\n");
        didFail("WebSocket invalid request path"_s);
        return;
    }

    CString hostUtf8 = hostHeader.utf8();
    CString pathUtf8 = requestPath.utf8();
    CString keyUtf8 = m_websocketKey.utf8();

    Vector<uint8_t> requestBytes(hostUtf8.length() + pathUtf8.length() + keyUtf8.length() + 256);
    ssize_t builtLen = net_ws_build_handshake(
        reinterpret_cast<const uint8_t*>(hostUtf8.data()), hostUtf8.length(),
        reinterpret_cast<const uint8_t*>(pathUtf8.data()), pathUtf8.length(),
        reinterpret_cast<const uint8_t*>(keyUtf8.data()), keyUtf8.length(),
        requestBytes.mutableSpan().data(), requestBytes.size());
    if (builtLen <= 0) {
        fprintf(stderr, "[ZAWRA-WS] net_ws_build_handshake failed: host=%s path=%s rc=%zd\n",
            hostUtf8.data(), pathUtf8.data(), builtLen);
        didFail(makeString("WebSocket handshake build failed: "_s, static_cast<long long>(builtLen)));
        return;
    }
    requestBytes.shrink(static_cast<size_t>(builtLen));

    StringBuilder extraHeaders;
    CString protoUtf8 = m_protocolParameter.utf8();
    uint8_t* normProtoPtr = nullptr;
    size_t normProtoLen = 0;
    int32_t protoRc = Z_WS_NormalizeSubprotocols(reinterpret_cast<const uint8_t*>(protoUtf8.data()), protoUtf8.length(), &normProtoPtr, &normProtoLen);
    if (protoRc != 0)
        fprintf(stderr, "[ZAWRA-WS] Z_WS_NormalizeSubprotocols failed: rc=%d\n", protoRc);
    else if (normProtoLen > 0)
        extraHeaders.append("Sec-WebSocket-Protocol: "_s, takeRustString(normProtoPtr, normProtoLen), "\r\n"_s);
    else if (normProtoPtr)
        Z_PageReg_FreeBuffer(normProtoPtr, normProtoLen);

    for (auto& field : m_request.httpHeaderFields()) {
        CString kUtf8 = field.key.utf8();
        if (Z_WS_IsReservedHandshakeHeader(reinterpret_cast<const uint8_t*>(kUtf8.data()), kUtf8.length()))
            continue;
        CString vUtf8 = field.value.utf8();
        uint8_t* hdrPtr = nullptr;
        size_t hdrLen = 0;
        int32_t hdrRc = Z_WS_FormatExtraHeader(
            reinterpret_cast<const uint8_t*>(kUtf8.data()), kUtf8.length(),
            reinterpret_cast<const uint8_t*>(vUtf8.data()), vUtf8.length(),
            &hdrPtr, &hdrLen);
        if (hdrRc != 0)
            fprintf(stderr, "[ZAWRA-WS] Z_WS_FormatExtraHeader failed for %s: rc=%d\n", kUtf8.data(), hdrRc);
        else if (hdrLen > 0)
            extraHeaders.append(takeRustString(hdrPtr, hdrLen));
        else if (hdrPtr)
            Z_PageReg_FreeBuffer(hdrPtr, hdrLen);
    }

    if (!extraHeaders.isEmpty() && requestBytes.size() >= 2) {
        // Insert extra headers before the terminating "\r\n" emitted by net_ws_build_handshake.
        requestBytes.shrink(requestBytes.size() - 2);
        CString extraUtf8 = extraHeaders.toString().utf8();
        requestBytes.append(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(extraUtf8.data()), extraUtf8.length()));
        requestBytes.append(static_cast<uint8_t>('\r'));
        requestBytes.append(static_cast<uint8_t>('\n'));
    }

    queueWrite(std::move(requestBytes));

    if (m_state != State::Closed && m_wsHandle > 0 && !m_cancelled)
        m_pollTimer.startRepeating(Seconds::fromMilliseconds(16));
}

void WebSocketTask::pollRead()
{
    if (m_wsHandle <= 0 || m_state == State::Closed || m_cancelled) {
        m_pollTimer.stop();
        return;
    }

    constexpr unsigned kMaxReadsPerTick = 16;
    for (unsigned i = 0; i < kMaxReadsPerTick; ++i) {
        if (m_wsHandle <= 0 || m_state == State::Closed || m_cancelled)
            return;

        ssize_t bytesRead = net_ws_recv_raw(m_wsHandle, m_readChunk.data(), m_readChunk.size(), 0);
        if (bytesRead == -5)
            break; // Would-block / no data ready on this tick.

        handleReadResult(bytesRead);
        if (bytesRead <= 0)
            return;
    }
}

void WebSocketTask::handleReadResult(ssize_t bytesRead)
{
    if (bytesRead < 0) {
        fprintf(stderr, "[ZAWRA-WS] net_ws_recv_raw failed: handle=%lld rc=%zd\n",
            static_cast<long long>(m_wsHandle), bytesRead);
        if (m_cancelled)
            return;
        if (m_state == State::Closing) {
            didClose(Z_WS_MapCloseCodeOnEof(static_cast<uint8_t>(m_state), m_sentCloseCode, true), m_sentCloseReason);
            return;
        }
        String msg = makeString("WebSocket connection error ("_s, static_cast<long long>(bytesRead), ')');
        if (m_state == State::Open)
            didFail(WTF::move(msg));
        else
            didFailConnectionError(WTF::move(msg));
        return;
    }

    if (!bytesRead) {
        if (m_state == State::Closing || m_state == State::Open)
            didClose(Z_WS_MapCloseCodeOnEof(static_cast<uint8_t>(m_state), m_sentCloseCode, false), m_state == State::Closing ? m_sentCloseReason : String());
        else if (m_state == State::Handshaking)
            didFailConnectionError("Connection closed during WebSocket handshake"_s);
        return;
    }

    m_receiveBuffer.append(std::span<const uint8_t>(m_readChunk.data(), static_cast<size_t>(bytesRead)));

    if (m_state == State::Handshaking)
        processHandshakeBytes();
    else if (m_state == State::Open || m_state == State::Closing)
        processFrames();
}

void WebSocketTask::processHandshakeBytes()
{
    // Find the end of the HTTP header block via Rust helper (enforces 64 KiB cap).
    ssize_t headerEndRc = Z_WS_FindHeaderEnd(m_receiveBuffer.span().data(), m_receiveBuffer.size());
    if (headerEndRc == -2) {
        didFail("WebSocket handshake response too large"_s);
        return;
    }
    if (headerEndRc < 0)
        return;
    size_t headerEnd = static_cast<size_t>(headerEndRc);

    String headerText = String::fromUTF8(m_receiveBuffer.span().subspan(0, headerEnd));
    m_receiveBuffer.removeAt(0, headerEnd + 4);

    auto lines = headerText.split("\r\n"_s);
    if (lines.isEmpty()) {
        didFail("Invalid WebSocket handshake response"_s);
        return;
    }

    // Status line: "HTTP/1.1 101 Switching Protocols".
    CString statusLineUtf8 = lines[0].utf8();
    int32_t statusCode = 0;
    uint8_t* verPtr = nullptr;
    size_t verLen = 0;
    uint8_t* reasonPtr = nullptr;
    size_t reasonLen = 0;
    String httpVersion = "HTTP/1.1"_s;
    String reasonPhrase;
    int32_t statusRc = Z_WS_ParseStatusLine(
        reinterpret_cast<const uint8_t*>(statusLineUtf8.data()), statusLineUtf8.length(),
        &statusCode, &verPtr, &verLen, &reasonPtr, &reasonLen);
    if (statusRc == 0) {
        httpVersion = takeRustString(verPtr, verLen);
        reasonPhrase = takeRustString(reasonPtr, reasonLen);
    } else {
        fprintf(stderr, "[ZAWRA-WS] Z_WS_ParseStatusLine failed: line=%s rc=%d\n", statusLineUtf8.data(), statusRc);
    }

    Vector<std::pair<String, String>> headers;
    for (size_t i = 1; i < lines.size(); ++i) {
        auto colonPosition = lines[i].find(':');
        if (colonPosition == notFound)
            continue;
        String name = lines[i].left(colonPosition).trim(isASCIIWhitespace<char16_t>);
        String value = lines[i].substring(colonPosition + 1).trim(isASCIIWhitespace<char16_t>);
        headers.append(std::make_pair(WTF::move(name), WTF::move(value)));
    }

    ResourceResponse response;
    response.setURL(URL { m_request.url() });
    response.setHTTPStatusCode(statusCode);
    response.setHTTPStatusText(WTF::move(reasonPhrase));
    response.setHTTPVersion(WTF::move(httpVersion));
    response.setExpectedContentLength(-1);
    for (auto& header : headers)
        response.addHTTPHeaderField(header.first, header.second);
    m_handshakeResponse = response;

    // Store handshake cookies (mirrors the former SoupSession cookie jar).
    if (!m_shouldBlockCookies && m_request.allowCookies()) {
        if (RefPtr channel = m_channel.get()) {
            if (auto* session = static_cast<NetworkSessionZawra*>(channel->session())) {
                if (auto* storageSession = session->networkStorageSession()) {
                    Vector<WebCore::Cookie> cookies;
                    for (auto& header : headers) {
                        if (!headerNameEquals(header.first, "set-cookie"_s))
                            continue;
                        if (auto cookie = WebCore::CookieUtil::parseSetCookie(header.second, m_request.url()))
                            cookies.append(WTF::move(*cookie));
                    }
                    if (!cookies.isEmpty())
                        storageSession->setCookies(cookies, m_request.url(), m_request.firstPartyForCookies());
                }
            }
        }
    }

    // Validate the upgrade response (RFC 6455 section 4.2.2) via z-net + page_registry.
    String accept = headerValue(headers, "sec-websocket-accept"_s).trim(isASCIIWhitespace<char16_t>);
    CString keyUtf8 = m_websocketKey.utf8();
    CString acceptUtf8 = accept.utf8();
    int32_t acceptResult = net_ws_verify_accept(
        reinterpret_cast<const uint8_t*>(keyUtf8.data()), keyUtf8.length(),
        reinterpret_cast<const uint8_t*>(acceptUtf8.data()), acceptUtf8.length());
    if (acceptResult < 0)
        fprintf(stderr, "[ZAWRA-WS] net_ws_verify_accept error: rc=%d\n", acceptResult);

    CString upgradeUtf8 = headerValue(headers, "upgrade"_s).utf8();
    CString connUtf8 = headerValue(headers, "connection"_s).utf8();
    bool valid = Z_WS_ValidateUpgradeResponse(
        statusCode,
        reinterpret_cast<const uint8_t*>(upgradeUtf8.data()), upgradeUtf8.length(),
        reinterpret_cast<const uint8_t*>(connUtf8.data()), connUtf8.length(),
        acceptResult);

    if (!valid) {
        ensureHandshakeResponseSent(ResourceResponse(m_handshakeResponse));
        didFail(makeString("WebSocket handshake failed with status "_s, statusCode));
        return;
    }

    m_selectedProtocol = headerValue(headers, "sec-websocket-protocol"_s).trim(isASCIIWhitespace<char16_t>);
    didConnect();

    if (m_state == State::Open)
        processFrames();
}

void WebSocketTask::processFrames()
{
    while (m_state == State::Open || m_state == State::Closing) {
        if (!processOneFrame())
            break;
    }
}

bool WebSocketTask::processOneFrame()
{
    if (m_receiveBuffer.size() < 2)
        return false;

    uint8_t opcode = 0;
    uint8_t finByte = 0;
    size_t payloadLen = 0;
    Vector<uint8_t> payload(m_receiveBuffer.size());
    ssize_t consumed = net_ws_decode_frame(
        m_receiveBuffer.span().data(), m_receiveBuffer.size(),
        &opcode, &finByte,
        payload.mutableSpan().data(), payload.size(), &payloadLen);
    if (consumed == 0)
        return false;
    if (consumed < 0) {
        fprintf(stderr, "[ZAWRA-WS] net_ws_decode_frame error: bufLen=%zu rc=%zd\n",
            m_receiveBuffer.size(), consumed);
        didFail(makeString("WebSocket protocol error: frame decode failed ("_s, static_cast<long long>(consumed), ')'));
        return false;
    }

    bool fin = finByte != 0;
    payload.shrink(payloadLen);
    m_receiveBuffer.removeAt(0, static_cast<size_t>(consumed));

    switch (opcode) {
    case 0x8: { // Close.
        unsigned short code = static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeNoStatusRcvd);
        String reason;
        if (payload.size() >= 2) {
            code = (static_cast<unsigned short>(payload[0]) << 8) | payload[1];
            if (!Z_WS_ValidateCloseCode(code)) {
                fprintf(stderr, "[ZAWRA-WS] invalid close code received: %u\n", static_cast<unsigned>(code));
                didFail("WebSocket protocol error: invalid close code"_s);
                return false;
            }
            if (payload.size() > 2) {
                const uint8_t* reasonPtr = payload.span().data() + 2;
                size_t reasonLen = payload.size() - 2;
                if (!Z_WS_ValidateUtf8(reasonPtr, reasonLen)) {
                    didFail("WebSocket protocol error: invalid UTF-8 in close reason"_s);
                    return false;
                }
                reason = String::fromUTF8(std::span<const uint8_t>(reasonPtr, reasonLen));
            }
        }
        if (m_state == State::Open) {
            m_sentCloseCode = code;
            m_sentCloseReason = reason;
            sendFrame(0x8, payload.span());
            m_state = State::Closing;
        }
        didClose(code, reason);
        return false;
    }
    case 0x9: // Ping -> Pong.
        sendFrame(0xA, payload.span());
        return true;
    case 0xA: // Pong.
        return true;
    case 0x1: // Text.
    case 0x2: // Binary.
        if (!fin) {
            m_fragmentedMessage = WTF::move(payload);
            m_fragmentedOpcode = opcode;
            m_hasFragment = true;
            return true;
        }
        break;
    case 0x0: // Continuation.
        if (!m_hasFragment) {
            didFail("WebSocket protocol error: unexpected continuation frame"_s);
            return false;
        }
        m_fragmentedMessage.append(payload.span());
        if (!fin)
            return true;
        payload = WTF::move(m_fragmentedMessage);
        opcode = m_fragmentedOpcode;
        m_fragmentedMessage.clear();
        m_hasFragment = false;
        break;
    default:
        didFail("WebSocket protocol error: unknown opcode"_s);
        return false;
    }

    if (RefPtr channel = m_channel.get()) {
        if (m_cancelled)
            return false;
        if (opcode == 0x1) {
            // Payload here is the completed (possibly reassembled) message.
            if (!payload.isEmpty() && !Z_WS_ValidateUtf8(payload.span().data(), payload.size())) {
                didFail("WebSocket protocol error: invalid UTF-8 in text message"_s);
                return false;
            }
            String text = payload.isEmpty() ? String() : String::fromUTF8(payload.span());
            channel->didReceiveText(WTF::move(text));
        } else
            channel->didReceiveBinaryData(payload.span());
    }
    return true;
}

void WebSocketTask::sendFrame(uint8_t opcode, std::span<const uint8_t> payload)
{
    uint8_t maskKey[4];
    std::random_device rd;
    uint32_t randomValue = rd();
    memcpy(maskKey, &randomValue, sizeof(maskKey));

    Vector<uint8_t> frame(payload.size() + 14);
    ssize_t written = net_ws_encode_frame(
        opcode,
        1,
        payload.data(),
        payload.size(),
        maskKey,
        frame.mutableSpan().data(),
        frame.size());
    if (written <= 0) {
        fprintf(stderr, "[ZAWRA-WS] net_ws_encode_frame failed: opcode=%u payloadLen=%zu rc=%zd\n",
            static_cast<unsigned>(opcode), payload.size(), written);
        didFail(makeString("WebSocket frame encode failed: "_s, static_cast<long long>(written)));
        return;
    }

    frame.shrink(static_cast<size_t>(written));
    queueWrite(std::move(frame));
}

void WebSocketTask::queueWrite(Vector<uint8_t>&& frame)
{
    m_writeQueue.append(WTF::move(frame));
    flushWrites();
}

void WebSocketTask::flushWrites()
{
    while (!m_writeQueue.isEmpty() && m_wsHandle > 0 && !m_cancelled) {
        auto& front = m_writeQueue[0];
        ssize_t sent = net_ws_send_raw(m_wsHandle, front.span().data(), front.size());
        if (sent < 0) {
            fprintf(stderr, "[ZAWRA-WS] net_ws_send_raw failed: handle=%lld len=%zu rc=%zd\n",
                static_cast<long long>(m_wsHandle), front.size(), sent);
            didFail(makeString("WebSocket write error ("_s, static_cast<long long>(sent), ')'));
            return;
        }
        if (static_cast<size_t>(sent) < front.size())
            front.removeAt(0, static_cast<size_t>(sent));
        else
            m_writeQueue.removeAt(0);
    }
}

void WebSocketTask::sendString(std::span<const uint8_t> utf8, CompletionHandler<void()>&& callback)
{
    if (m_state == State::Open || m_state == State::Closing)
        sendFrame(0x1, utf8);
    callback();
}

void WebSocketTask::sendData(std::span<const uint8_t> data, CompletionHandler<void()>&& callback)
{
    if (m_state == State::Open || m_state == State::Closing)
        sendFrame(0x2, data);
    callback();
}

void WebSocketTask::close(int32_t code, const String& reason)
{
    if (m_receivedDidClose)
        return;

    if (m_state == State::Connecting || m_state == State::Handshaking) {
        m_cancelled = true;
        teardownConnection();
        didClose(code ? static_cast<unsigned short>(code) : static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeAbnormalClosure), reason);
        return;
    }

    if (code == WebCore::ThreadableWebSocketChannel::CloseEventCodeNotSpecified)
        code = WebCore::ThreadableWebSocketChannel::CloseEventCodeNoStatusRcvd;

    if (m_state == State::Open) {
        CString utf8 = reason.utf8();
        uint8_t* payloadPtr = nullptr;
        size_t payloadLen = 0;
        if (Z_WS_BuildClosePayload(
                static_cast<uint16_t>(code),
                reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length(),
                &payloadPtr, &payloadLen) != 0) {
            fprintf(stderr, "[ZAWRA-WS] Z_WS_BuildClosePayload failed: code=%d\n", code);
            didFail("WebSocket close payload build failed"_s);
            return;
        }
        m_sentCloseCode = static_cast<unsigned short>(code);
        m_sentCloseReason = reason;
        sendFrame(0x8, std::span<const uint8_t>(payloadPtr, payloadLen));
        Z_PageReg_FreeBuffer(payloadPtr, payloadLen);
        m_state = State::Closing;
    }
}

void WebSocketTask::didConnect()
{
    m_state = State::Open;

    if (RefPtr channel = m_channel.get()) {
        channel->didConnect(m_selectedProtocol, { });
        sendHandshakeResponseIfNeeded();
    }
}

void WebSocketTask::ensureHandshakeResponseSent(WebCore::ResourceResponse&& response)
{
    if (m_handshakeResponseSent)
        return;
    m_handshakeResponseSent = true;
    if (RefPtr channel = m_channel.get())
        channel->didReceiveHandshakeResponse(WTF::move(response));
}

void WebSocketTask::sendHandshakeResponseIfNeeded()
{
    if (m_handshakeResponseSent)
        return;
    if (m_handshakeResponse.isNull()) {
        ResourceResponse response;
        response.setURL(URL { m_request.url() });
        response.setHTTPStatusCode(0);
        ensureHandshakeResponseSent(WTF::move(response));
        return;
    }
    ensureHandshakeResponseSent(ResourceResponse(m_handshakeResponse));
}

void WebSocketTask::didFailConnectionError(String&& errorMessage)
{
    if (m_receivedDidFail)
        return;
    m_delayErrorMessage = WTF::move(errorMessage);
    m_delayFailTimer.startOneShot(NetworkProcess::randomClosedPortDelay());
}

void WebSocketTask::delayFailTimerFired()
{
    didFail(WTF::move(m_delayErrorMessage));
}

void WebSocketTask::didFail(String&& errorMessage)
{
    if (m_receivedDidFail)
        return;

    RefPtr channel = m_channel.get();
    if (!channel)
        return;

    m_receivedDidFail = true;
    sendHandshakeResponseIfNeeded();
    channel->didReceiveMessageError(WTF::move(errorMessage));

    if (m_state == State::Connecting || m_state == State::Handshaking)
        didClose(static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeAbnormalClosure), { });
    else if (m_state == State::Open)
        didClose(static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeAbnormalClosure), { });
}

void WebSocketTask::didClose(unsigned short code, const String& reason)
{
    if (m_receivedDidClose)
        return;

    m_receivedDidClose = true;
    m_state = State::Closed;
    teardownConnection();
    if (RefPtr channel = m_channel.get())
        channel->didClose(code, reason);
}

void WebSocketTask::teardownConnection()
{
    m_pollTimer.stop();
    if (m_wsHandle > 0) {
        int32_t rc = net_ws_close_conn(m_wsHandle);
        if (rc < 0) {
            fprintf(stderr, "[ZAWRA-WS] net_ws_close_conn failed: handle=%lld rc=%d\n",
                static_cast<long long>(m_wsHandle), rc);
        }
        m_wsHandle = 0;
    }
    m_writeQueue.clear();
}

} // namespace WebKit
