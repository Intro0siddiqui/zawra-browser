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
#include <glib.h>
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
}

namespace WebKit {
using namespace WebCore;

WTF_MAKE_TZONE_ALLOCATED_IMPL(WebSocketTask);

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
    String value = headerValue(headers, name);
    for (auto& part : value.split(',')) {
        if (equalLettersIgnoringASCIICase(part.trim(isASCIIWhitespace<char16_t>), token))
            return true;
    }
    return false;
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
    unsigned port = url.port().value_or(isSecure ? 443 : 80);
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
    String host = url.host().toString();
    unsigned defaultPort = url.protocolIs("wss"_s) ? 443 : 80;
    unsigned port = url.port().value_or(defaultPort);
    String hostHeader = port != defaultPort ? makeString(host, ':', String::number(port)) : host;

    // 16-byte random nonce, base64-encoded.
    unsigned char randomBytes[16];
    GRand* random = g_rand_new();
    for (size_t i = 0; i < sizeof(randomBytes); i += 4) {
        guint32 chunk = g_rand_int(random);
        memcpy(randomBytes + i, &chunk, std::min<size_t>(4, sizeof(randomBytes) - i));
    }
    g_rand_free(random);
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

    String path = url.path().isEmpty() ? "/"_s : url.path().toString();
    String requestPath = url.hasQuery() ? makeString(path, '?', url.query()) : path;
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
    String protocolList;
    for (auto& subprotocol : m_protocolParameter.split(',')) {
        auto trimmed = subprotocol.trim(isASCIIWhitespace<char16_t>);
        if (trimmed.isEmpty())
            continue;
        if (!protocolList.isEmpty())
            protocolList = makeString(protocolList, ", "_s);
        protocolList = makeString(protocolList, trimmed);
    }
    if (!protocolList.isEmpty())
        extraHeaders.append("Sec-WebSocket-Protocol: "_s, protocolList, "\r\n"_s);

    for (auto& field : m_request.httpHeaderFields()) {
        StringView key(field.key);
        if (headerNameEquals(key, "host"_s) || headerNameEquals(key, "connection"_s) || headerNameEquals(key, "upgrade"_s)
            || headerNameEquals(key, "sec-websocket-key"_s) || headerNameEquals(key, "sec-websocket-version"_s)
            || headerNameEquals(key, "sec-websocket-protocol"_s) || headerNameEquals(key, "content-length"_s))
            continue;
        extraHeaders.append(field.key, ": "_s, field.value, "\r\n"_s);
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
            didClose(m_sentCloseCode ? m_sentCloseCode : static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeNoStatusRcvd), m_sentCloseReason);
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
        if (m_state == State::Closing)
            didClose(m_sentCloseCode ? m_sentCloseCode : static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeAbnormalClosure), m_sentCloseReason);
        else if (m_state == State::Open)
            didClose(static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeAbnormalClosure), { });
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
    // Find the end of the HTTP header block.
    size_t headerEnd = notFound;
    for (size_t i = 0; i + 3 < m_receiveBuffer.size(); ++i) {
        if (m_receiveBuffer[i] == '\r' && m_receiveBuffer[i + 1] == '\n' && m_receiveBuffer[i + 2] == '\r' && m_receiveBuffer[i + 3] == '\n') {
            headerEnd = i;
            break;
        }
    }
    if (headerEnd == notFound) {
        if (m_receiveBuffer.size() > 64 * 1024)
            didFail("WebSocket handshake response too large"_s);
        return;
    }

    String headerText = String::fromUTF8(m_receiveBuffer.span().subspan(0, headerEnd));
    m_receiveBuffer.removeAt(0, headerEnd + 4);

    auto lines = headerText.split("\r\n"_s);
    if (lines.isEmpty()) {
        didFail("Invalid WebSocket handshake response"_s);
        return;
    }

    // Status line: "HTTP/1.1 101 Switching Protocols".
    String httpVersion = "HTTP/1.1"_s;
    int statusCode = 0;
    String reasonPhrase;
    {
        auto firstSpace = lines[0].find(' ');
        if (firstSpace != notFound) {
            httpVersion = lines[0].left(firstSpace);
            auto rest = lines[0].substring(firstSpace + 1);
            auto secondSpace = rest.find(' ');
            if (secondSpace != notFound) {
                statusCode = parseInteger<int>(rest.left(secondSpace)).value_or(0);
                reasonPhrase = rest.substring(secondSpace + 1);
            } else
                statusCode = parseInteger<int>(rest).value_or(0);
        }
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

    // Validate the upgrade response (RFC 6455 section 4.2.2) via z-net.
    String accept = headerValue(headers, "sec-websocket-accept"_s).trim(isASCIIWhitespace<char16_t>);
    CString keyUtf8 = m_websocketKey.utf8();
    CString acceptUtf8 = accept.utf8();
    int32_t acceptResult = net_ws_verify_accept(
        reinterpret_cast<const uint8_t*>(keyUtf8.data()), keyUtf8.length(),
        reinterpret_cast<const uint8_t*>(acceptUtf8.data()), acceptUtf8.length());
    if (acceptResult < 0)
        fprintf(stderr, "[ZAWRA-WS] net_ws_verify_accept error: rc=%d\n", acceptResult);

    bool valid = statusCode == 101
        && headerValueContainsToken(headers, "upgrade"_s, "websocket"_s)
        && headerValueContainsToken(headers, "connection"_s, "upgrade"_s)
        && acceptResult == 1;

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
            if (payload.size() > 2) {
                reason = String::fromUTF8(std::span<const uint8_t>(payload.span().data() + 2, payload.size() - 2));
                if (reason.isNull()) {
                    didFail("WebSocket protocol error: invalid UTF-8 in close reason"_s);
                    return false;
                }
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
            String text = String::fromUTF8(payload.span());
            if (text.isNull() && !payload.isEmpty()) {
                didFail("WebSocket protocol error: invalid UTF-8 in text message"_s);
                return false;
            }
            channel->didReceiveText(WTF::move(text));
        } else
            channel->didReceiveBinaryData(payload.span());
    }
    return true;
}

void WebSocketTask::sendFrame(uint8_t opcode, std::span<const uint8_t> payload)
{
    uint8_t maskKey[4];
    guint32 randomValue = g_random_int();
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
        Vector<uint8_t> payload;
        payload.append(static_cast<uint8_t>((code >> 8) & 0xff));
        payload.append(static_cast<uint8_t>(code & 0xff));
        CString utf8 = reason.utf8();
        size_t reasonLength = std::min<size_t>(utf8.length(), 123);
        payload.append(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), reasonLength));
        m_sentCloseCode = static_cast<unsigned short>(code);
        m_sentCloseReason = reason;
        sendFrame(0x8, payload.span());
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
