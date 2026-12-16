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
#include <pal/crypto/CryptoDigest.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/glib/GRefPtr.h>
#include <wtf/glib/GUniquePtr.h>
#include <wtf/glib/RunLoopSourcePriority.h>
#include <wtf/text/Base64.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>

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
    , m_cancellable(adoptGRef(g_cancellable_new()))
    , m_delayFailTimer(RunLoop::mainSingleton(), "WebSocketTask::DelayFailTimer"_s, this, &WebSocketTask::delayFailTimerFired)
{
    startConnect();
}

WebSocketTask::~WebSocketTask()
{
    cancel();
}

void WebSocketTask::cancel()
{
    if (m_cancellable)
        g_cancellable_cancel(m_cancellable.get());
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

    GRefPtr<GSocketConnectable> connectable = adoptGRef(g_network_address_new(host.utf8().data(), port));
    GRefPtr<GSocketClient> client = adoptGRef(g_socket_client_new());
    g_socket_client_set_tls(client.get(), isSecure ? TRUE : FALSE);
    if (isSecure)
        g_socket_client_set_tls_validation_flags(client.get(), G_TLS_CERTIFICATE_VALIDATE_ALL);

    g_socket_client_connect_async(client.get(), connectable.get(), m_cancellable.get(),
        reinterpret_cast<GAsyncReadyCallback>(connectCallback), &Ref { *this }.leakRef());
}

void WebSocketTask::connectCallback(GObject* socketClient, GAsyncResult* result, WebSocketTask* task)
{
    RefPtr<WebSocketTask> protectedThis = adoptRef(task);

    GUniqueOutPtr<GError> error;
    GSocketConnection* connection = g_socket_client_connect_finish(G_SOCKET_CLIENT(socketClient), result, &error.outPtr());
    if (error) {
        if (g_error_matches(error.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED))
            return;
        task->didFailConnectionError(String::fromUTF8(error->message));
        return;
    }

    task->m_connection = adoptGRef(connection);

    const URL& url = task->m_request.url();
    bool isSecure = url.protocolIs("wss"_s);
    if (!isSecure) {
        // g_io_stream_get_*_stream() are transfer-none (owned by the
        // GIOStream): take our own reference instead of adopting theirs.
        task->m_inputStream = GRefPtr<GInputStream>(g_io_stream_get_input_stream(G_IO_STREAM(task->m_connection.get())));
        task->m_outputStream = GRefPtr<GOutputStream>(g_io_stream_get_output_stream(G_IO_STREAM(task->m_connection.get())));
        task->sendHandshakeRequest();
        return;
    }

    GIOStream* stream = G_IO_STREAM(task->m_connection.get());
    GRefPtr<GSocketConnectable> identity = adoptGRef(g_network_address_new(url.host().toString().utf8().data(), url.port().value_or(443)));
    GUniqueOutPtr<GError> tlsCreateError;
    GIOStream* rawTlsConnection = g_tls_client_connection_new(stream, identity.get(), &tlsCreateError.outPtr());
    if (!rawTlsConnection) {
        task->didFailConnectionError(tlsCreateError ? String::fromUTF8(tlsCreateError->message) : "Failed to create TLS connection"_s);
        return;
    }
    GRefPtr<GTlsConnection> tlsConnection = adoptGRef(G_TLS_CONNECTION(rawTlsConnection));
    const char* protocols[] = { "http/1.1", nullptr };
    g_tls_connection_set_advertised_protocols(tlsConnection.get(), const_cast<char**>(protocols));

    // Set the client certificate upfront, mirroring the former soup task.
    if (RefPtr channel = task->m_channel.get()) {
        if (auto* session = static_cast<NetworkSessionZawra*>(channel->session())) {
            if (auto* storageSession = session->networkStorageSession()) {
                auto protectionSpace = WebCore::AuthenticationChallenge::protectionSpaceForClientCertificate(url);
                auto certificate = storageSession->credentialStorage().get(task->m_request.cachePartition(), protectionSpace).certificate();
                if (certificate)
                    g_tls_connection_set_certificate(tlsConnection.get(), certificate);
            }
        }
    }

    task->m_tlsConnection = tlsConnection;
    g_tls_connection_handshake_async(tlsConnection.get(), RunLoopSourcePriority::AsyncIONetwork, task->m_cancellable.get(),
        reinterpret_cast<GAsyncReadyCallback>(tlsHandshakeCallback), static_cast<gpointer>(protectedThis.leakRef()));
}

void WebSocketTask::tlsHandshakeCallback(GObject* tlsObject, GAsyncResult* result, WebSocketTask* task)
{
    RefPtr<WebSocketTask> protectedThis = adoptRef(task);

    GUniqueOutPtr<GError> error;
    if (!g_tls_connection_handshake_finish(G_TLS_CONNECTION(tlsObject), result, &error.outPtr())) {
        if (g_error_matches(error.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED))
            return;
        task->didFailConnectionError(String::fromUTF8(error->message));
        return;
    }

    auto* tlsConnection = G_TLS_CONNECTION(tlsObject);
    GTlsCertificateFlags errors = g_tls_connection_get_peer_certificate_errors(tlsConnection);
    if (errors && !WebCore::DeprecatedGlobalSettings::allowsAnySSLCertificate()) {
        bool accepted = false;
        if (RefPtr channel = task->m_channel.get()) {
            if (auto* session = static_cast<NetworkSessionZawra*>(channel->session())) {
                GTlsCertificate* certificate = g_tls_connection_get_peer_certificate(tlsConnection);
                accepted = !session->zNetworkSession().checkTLSErrors(task->m_request.url(), certificate, errors);
            }
        }
        if (!accepted) {
            task->didFailConnectionError("TLS certificate validation failed"_s);
            return;
        }
    }

    // Transfer-none streams (owned by the GTlsConnection): take our own refs.
    task->m_inputStream = GRefPtr<GInputStream>(g_io_stream_get_input_stream(G_IO_STREAM(tlsConnection)));
    task->m_outputStream = GRefPtr<GOutputStream>(g_io_stream_get_output_stream(G_IO_STREAM(tlsConnection)));
    task->sendHandshakeRequest();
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

    StringBuilder builder;
    builder.append("GET "_s);
    String path = url.path().isEmpty() ? "/"_s : url.path().toString();
    if (url.hasQuery())
        builder.append(path, '?', url.query());
    else
        builder.append(path);
    builder.append(" HTTP/1.1\r\n"_s);
    builder.append("Host: "_s, hostHeader);
    builder.append("\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: "_s, m_websocketKey, "\r\nSec-WebSocket-Version: 13\r\n"_s);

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
        builder.append("Sec-WebSocket-Protocol: "_s, protocolList, "\r\n"_s);

    for (auto& field : m_request.httpHeaderFields()) {
        StringView key(field.key);
        if (headerNameEquals(key, "host"_s) || headerNameEquals(key, "connection"_s) || headerNameEquals(key, "upgrade"_s)
            || headerNameEquals(key, "sec-websocket-key"_s) || headerNameEquals(key, "sec-websocket-version"_s)
            || headerNameEquals(key, "sec-websocket-protocol"_s) || headerNameEquals(key, "content-length"_s))
            continue;
        builder.append(field.key, ": "_s, field.value, "\r\n"_s);
    }
    builder.append("\r\n"_s);

    CString utf8 = builder.toString().utf8();
    Vector<uint8_t> requestBytes;
    requestBytes.append(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length()));
    queueWrite(WTF::move(requestBytes));

    readMore();
}

void WebSocketTask::readMore()
{
    if (!m_inputStream || m_state == State::Closed)
        return;
    m_readInProgress = true;
    g_input_stream_read_async(m_inputStream.get(), m_readChunk.data(), m_readChunk.size(), RunLoopSourcePriority::AsyncIONetwork, m_cancellable.get(),
        reinterpret_cast<GAsyncReadyCallback>(readCallback), &Ref { *this }.leakRef());
}

void WebSocketTask::readCallback(GObject* stream, GAsyncResult* result, WebSocketTask* task)
{
    RefPtr<WebSocketTask> protectedThis = adoptRef(task);

    task->m_readInProgress = false;

    GUniqueOutPtr<GError> error;
    gssize bytesRead = g_input_stream_read_finish(G_INPUT_STREAM(stream), result, &error.outPtr());

    if (task->m_state == State::Closed) {
        task->maybeFinishTeardownConnection();
        return;
    }

    task->handleReadResult(bytesRead, error.get());
    task->maybeFinishTeardownConnection();
}

void WebSocketTask::handleReadResult(gssize bytesRead, GError* error)
{
    if (bytesRead < 0) {
        if (error && g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED))
            return;
        if (m_state == State::Closing) {
            didClose(m_sentCloseCode ? m_sentCloseCode : static_cast<unsigned short>(WebCore::ThreadableWebSocketChannel::CloseEventCodeNoStatusRcvd), m_sentCloseReason);
            return;
        }
        if (m_state == State::Open)
            didFail(error ? String::fromUTF8(error->message) : "WebSocket connection error"_s);
        else
            didFailConnectionError(error ? String::fromUTF8(error->message) : "WebSocket connection error"_s);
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

    if (m_state != State::Closed)
        readMore();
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

    // Validate the upgrade response (RFC 6455 section 4.2.2).
    String expectedAccept;
    {
        auto digest = PAL::Crypto::CryptoDigest::create(PAL::Crypto::CryptoDigest::Algorithm::SHA_1);
        String input = makeString(m_websocketKey, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"_s);
        CString utf8 = input.utf8();
        digest->addBytes(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length()));
        expectedAccept = base64EncodeToString(digest->computeHash().span());
    }

    String accept = headerValue(headers, "sec-websocket-accept"_s).trim(isASCIIWhitespace<char16_t>);
    bool valid = statusCode == 101
        && headerValueContainsToken(headers, "upgrade"_s, "websocket"_s)
        && headerValueContainsToken(headers, "connection"_s, "upgrade"_s)
        && accept == expectedAccept;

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

    uint8_t firstByte = m_receiveBuffer[0];
    bool fin = firstByte & 0x80;
    uint8_t rsv = firstByte & 0x70;
    uint8_t opcode = firstByte & 0x0f;
    uint8_t secondByte = m_receiveBuffer[1];
    bool masked = secondByte & 0x80;
    uint64_t payloadLength = secondByte & 0x7f;
    size_t headerLength = 2;

    if (payloadLength == 126) {
        if (m_receiveBuffer.size() < 4)
            return false;
        payloadLength = (static_cast<uint64_t>(m_receiveBuffer[2]) << 8) | m_receiveBuffer[3];
        headerLength = 4;
    } else if (payloadLength == 127) {
        if (m_receiveBuffer.size() < 10)
            return false;
        payloadLength = 0;
        for (int i = 0; i < 8; ++i)
            payloadLength = (payloadLength << 8) | m_receiveBuffer[2 + i];
        headerLength = 10;
    }

    if (masked)
        headerLength += 4;
    if (m_receiveBuffer.size() < headerLength + payloadLength)
        return false;

    if (rsv != 0) {
        didFail("WebSocket protocol error: reserved bits set"_s);
        return false;
    }
    if (masked) {
        didFail("WebSocket protocol error: masked server frame"_s);
        return false;
    }
    if (opcode >= 0x8 && payloadLength > 125) {
        didFail("WebSocket protocol error: control frame payload too large"_s);
        return false;
    }
    if (payloadLength > 512ull * 1024 * 1024) {
        didFail("WebSocket protocol error: frame too large"_s);
        return false;
    }

    Vector<uint8_t> payload;
    payload.reserveInitialCapacity(static_cast<size_t>(payloadLength));
    const uint8_t* payloadData = m_receiveBuffer.span().data() + headerLength;
    if (masked) {
        const uint8_t* maskKey = payloadData - 4;
        for (uint64_t i = 0; i < payloadLength; ++i)
            payload.append(payloadData[i] ^ maskKey[i % 4]);
    } else
        payload.append(std::span<const uint8_t>(payloadData, static_cast<size_t>(payloadLength)));

    m_receiveBuffer.removeAt(0, headerLength + static_cast<size_t>(payloadLength));

    bool isControlFrame = opcode >= 0x8;
    if (isControlFrame && !fin) {
        didFail("WebSocket protocol error: fragmented control frame"_s);
        return false;
    }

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
        if (g_cancellable_is_cancelled(m_cancellable.get()))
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
    Vector<uint8_t> frame;
    frame.reserveInitialCapacity(payload.size() + 14);
    frame.append(static_cast<uint8_t>(0x80 | opcode));

    uint64_t length = payload.size();
    if (length < 126)
        frame.append(static_cast<uint8_t>(0x80 | length));
    else if (length <= 0xffff) {
        frame.append(static_cast<uint8_t>(0x80 | 126));
        frame.append(static_cast<uint8_t>((length >> 8) & 0xff));
        frame.append(static_cast<uint8_t>(length & 0xff));
    } else {
        frame.append(static_cast<uint8_t>(0x80 | 127));
        for (int shift = 56; shift >= 0; shift -= 8)
            frame.append(static_cast<uint8_t>((length >> shift) & 0xff));
    }

    uint8_t maskKey[4];
    guint32 randomValue = g_random_int();
    memcpy(maskKey, &randomValue, sizeof(maskKey));
    frame.append(std::span<const uint8_t>(maskKey, 4));

    size_t maskOffset = frame.size();
    frame.append(payload);
    for (size_t i = 0; i < payload.size(); ++i)
        frame[maskOffset + i] ^= maskKey[i % 4];

    queueWrite(WTF::move(frame));
}

void WebSocketTask::queueWrite(Vector<uint8_t>&& frame)
{
    m_writeQueue.append(WTF::move(frame));
    startWrite();
}

void WebSocketTask::startWrite()
{
    if (m_writeInProgress || m_writeQueue.isEmpty() || !m_outputStream)
        return;
    m_writeInProgress = true;
    auto& front = m_writeQueue[0];
    g_output_stream_write_all_async(m_outputStream.get(), front.span().data(), front.size(), RunLoopSourcePriority::AsyncIONetwork, m_cancellable.get(),
        reinterpret_cast<GAsyncReadyCallback>(writeCallback), &Ref { *this }.leakRef());
}

void WebSocketTask::writeCallback(GObject* stream, GAsyncResult* result, WebSocketTask* task)
{
    RefPtr<WebSocketTask> protectedThis = adoptRef(task);

    GUniqueOutPtr<GError> error;
    gsize bytesWritten = 0;
    bool success = g_output_stream_write_all_finish(G_OUTPUT_STREAM(stream), result, &bytesWritten, &error.outPtr());
    task->m_writeInProgress = false;
    if (!task->m_writeQueue.isEmpty() && success)
        task->m_writeQueue.removeAt(0);

    if (!success) {
        if (error && g_error_matches(error.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
            task->maybeFinishTeardownConnection();
            return;
        }
        task->didFail(error ? String::fromUTF8(error->message) : "WebSocket write error"_s);
        task->maybeFinishTeardownConnection();
        return;
    }

    if (task->m_teardownPending) {
        task->maybeFinishTeardownConnection();
        return;
    }

    task->startWrite();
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
        if (m_cancellable)
            g_cancellable_cancel(m_cancellable.get());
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
    if (m_cancellable)
        g_cancellable_cancel(m_cancellable.get());
    // A pending write_all_async borrows m_writeQueue[0]'s buffer and a
    // pending read_async borrows m_readChunk. Cancelling makes them
    // complete promptly; defer closing the streams and clearing the
    // queue until both have drained (their callbacks call
    // maybeFinishTeardownConnection()), so GLib never touches freed
    // buffers or streams that are already gone.
    if (m_writeInProgress || m_readInProgress) {
        m_teardownPending = true;
        return;
    }
    finishTeardownConnection();
}

void WebSocketTask::maybeFinishTeardownConnection()
{
    if (!m_teardownPending || m_writeInProgress || m_readInProgress)
        return;
    finishTeardownConnection();
}

void WebSocketTask::finishTeardownConnection()
{
    m_teardownPending = false;
    if (m_outputStream)
        g_output_stream_close(m_outputStream.get(), nullptr, nullptr);
    if (m_inputStream)
        g_input_stream_close(m_inputStream.get(), nullptr, nullptr);
    m_inputStream = nullptr;
    m_outputStream = nullptr;
    m_tlsConnection = nullptr;
    m_connection = nullptr;
    m_writeQueue.clear();
}

} // namespace WebKit
