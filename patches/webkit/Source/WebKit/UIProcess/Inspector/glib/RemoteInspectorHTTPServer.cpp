/*
 * Copyright (C) 2022 Igalia S.L.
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
 * THIS SOFTWARE IS PROVIDED BY APPLE COMPUTER, INC. ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE COMPUTER, INC. OR
 * CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 * EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 * PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 * PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
 * OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"

#if ENABLE(REMOTE_INSPECTOR)

#include "RemoteInspectorHTTPServer.h"

#include <WebCore/HTTPHeaderMap.h>
#include <pal/crypto/CryptoDigest.h>
#include <wtf/FileSystem.h>
#include <wtf/HashSet.h>
#include <wtf/RunLoop.h>
#include <wtf/URL.h>
#include <wtf/glib/GSpanExtras.h>
#include <wtf/glib/GUniquePtr.h>
#include <wtf/text/Base64.h>
#include <wtf/text/CStringView.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>
#include <wtf/threads/BinarySemaphore.h>
#include <memory>
#include <thread>

namespace WebKit {

RemoteInspectorHTTPServer& RemoteInspectorHTTPServer::singleton()
{
    static RemoteInspectorHTTPServer server;
    return server;
}

using HeaderList = Vector<std::pair<String, String>>;

static String headerValue(const HeaderList& headers, ASCIILiteral name)
{
    for (auto& header : headers) {
        if (equalLettersIgnoringASCIICase(header.first, name))
            return header.second;
    }
    return String();
}

static bool headerContainsToken(const HeaderList& headers, ASCIILiteral name, ASCIILiteral token)
{
    String value = headerValue(headers, name);
    for (auto& part : value.split(','))
        if (equalLettersIgnoringASCIICase(part.trim(isASCIIWhitespace<char16_t>), token))
            return true;
    return false;
}

static bool isTrustedRequest(const String& hostHeader, const String& originHeader)
{
    // Requiring an IP or localhost Host prevents DNS rebinding.
    URL requestURL { makeString("http://"_s, hostHeader) };
    String host = requestURL.host().toString();
    if (host.isEmpty() || (!URL::hostIsIPAddress(host) && !equalLettersIgnoringASCIICase(host, "localhost"_s)))
        return false;

    if (originHeader.isEmpty())
        return true;

    return protocolHostAndPortAreEqual(URL { originHeader }, requestURL);
}

static const char* httpStatusPhrase(unsigned statusCode)
{
    switch (statusCode) {
    case 101: return "Switching Protocols";
    case 200: return "OK";
    case 204: return "No Content";
    case 400: return "Bad Request";
    case 403: return "Forbidden";
    case 404: return "Not Found";
    case 405: return "Method Not Allowed";
    case 500: return "Internal Server Error";
    default: return "";
    }
}

static bool writeAll(GOutputStream* stream, std::span<const uint8_t> data)
{
    size_t totalWritten = 0;
    while (totalWritten < data.size()) {
        GUniqueOutPtr<GError> error;
        gsize written = 0;
        if (!g_output_stream_write_all(stream, data.data() + totalWritten, data.size() - totalWritten, &written, nullptr, &error.outPtr())) {
            g_warning("Remote inspector write_all failed at offset %zu/%zu: %s", totalWritten, data.size(), error ? error->message : "unknown error");
            return false;
        }
        if (!written) {
            g_warning("Remote inspector write_all wrote 0 bytes at offset %zu/%zu", totalWritten, data.size());
            return false;
        }
        totalWritten += written;
    }
    return true;
}

void RemoteInspectorHTTPServer::writeWebSocketFrame(WebSocketConnection& connection, uint8_t opcode, std::span<const uint8_t> payload)
{
    // Server-to-client frames are not masked (RFC 6455 section 5.3).
    Vector<uint8_t> frame;
    frame.reserveInitialCapacity(payload.size() + 10);
    frame.append(static_cast<uint8_t>(0x80 | opcode));
    uint64_t length = payload.size();
    if (length < 126)
        frame.append(static_cast<uint8_t>(length));
    else if (length <= 0xffff) {
        frame.append(126);
        frame.append(static_cast<uint8_t>((length >> 8) & 0xff));
        frame.append(static_cast<uint8_t>(length & 0xff));
    } else {
        frame.append(127);
        for (int shift = 56; shift >= 0; shift -= 8)
            frame.append(static_cast<uint8_t>((length >> shift) & 0xff));
    }
    size_t payloadOffset = frame.size();
    frame.append(payload);
    (void)payloadOffset;

    std::lock_guard<std::mutex> lock(connection.writeMutex);
    if (!connection.closed && connection.outputStream) {
        if (!writeAll(connection.outputStream.get(), frame.span()))
            g_warning("Remote inspector failed to write WebSocket frame (opcode=0x%x, payloadBytes=%zu)", opcode, payload.size());
    }
}

bool RemoteInspectorHTTPServer::start(GRefPtr<GSocketAddress>&& socketAddress, unsigned inspectorPort)
{
    m_listener = adoptGRef(g_socket_listener_new());

    GUniqueOutPtr<GError> error;
    if (!g_socket_listener_add_address(m_listener.get(), socketAddress.get(), G_SOCKET_TYPE_STREAM, G_SOCKET_PROTOCOL_DEFAULT, nullptr, nullptr, &error.outPtr())) {
        GUniquePtr<char> address(g_socket_connectable_to_string(G_SOCKET_CONNECTABLE(socketAddress.get())));
        g_warning("Failed to start remote inspector HTTP server on %s: %s", address.get(), error->message);
        return false;
    }

    acceptNextConnection();

    auto* inetAddress = g_inet_socket_address_get_address(G_INET_SOCKET_ADDRESS(socketAddress.get()));
    GUniquePtr<char> host(g_inet_address_to_string(inetAddress));
    GUniquePtr<char> inspectorServerAddress;
    if (g_inet_address_get_family(inetAddress) == G_SOCKET_FAMILY_IPV6)
        inspectorServerAddress.reset(g_strdup_printf("[%s]:%u", host.get(), inspectorPort));
    else
        inspectorServerAddress.reset(g_strdup_printf("%s:%u", host.get(), inspectorPort));
    m_client = makeUnique<RemoteInspectorClient>(String::fromUTF8(inspectorServerAddress.get()), *this);

    return true;
}

void RemoteInspectorHTTPServer::acceptNextConnection()
{
    g_socket_listener_accept_async(m_listener.get(), nullptr,
        [](GObject* listener, GAsyncResult* result, gpointer data) {
            auto& server = *static_cast<RemoteInspectorHTTPServer*>(data);
            GUniqueOutPtr<GError> error;
            GSocketConnection* connection = g_socket_listener_accept_finish(G_SOCKET_LISTENER(listener), result, nullptr, &error.outPtr());
            if (error) {
                g_warning("Remote inspector accept failed: %s", error->message);
                server.acceptNextConnection();
                return;
            }
            server.handleNewConnection(connection);
            server.acceptNextConnection();
        }, this);
}

void RemoteInspectorHTTPServer::handleNewConnection(GSocketConnection* connection)
{
    auto adoptedConnection = adoptGRef(connection);
    std::thread([this, connection = WTF::move(adoptedConnection)]() mutable {
        connectionMainLoop(WTF::move(connection));
    }).detach();
}

const String& RemoteInspectorHTTPServer::inspectorServerAddress() const
{
    return m_client ? m_client->hostAndPort() : emptyString();
}

unsigned RemoteInspectorHTTPServer::handleRequest(const String& path, WebCore::HTTPHeaderMap& responseHeaders, Vector<uint8_t>& responseBody) const
{
    if (path == "/"_s) {
        auto html = m_client->buildTargetListPage(RemoteInspectorClient::InspectorType::HTTP).toString().utf8();
        responseHeaders.set(String::fromLatin1("Content-Type"), String::fromLatin1("text/html"));
        responseBody.append(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(html.data()), html.length()));
        return 200;
    }

    GUniquePtr<char> resourcePath(g_build_filename("/org/webkit/inspector/UserInterface", path.utf8().data(), nullptr));

    GUniqueOutPtr<GError> error;
    GRefPtr<GBytes> bytes = adoptGRef(g_resources_lookup_data(resourcePath.get(), G_RESOURCE_LOOKUP_FLAGS_NONE, &error.outPtr()));
    if (bytes) {
        gsize dataSize = 0;
        const auto* data = static_cast<const guchar*>(g_bytes_get_data(bytes.get(), &dataSize));
        GUniquePtr<char> fileName(g_path_get_basename(resourcePath.get()));
        GUniquePtr<char> contentType(g_content_type_guess(fileName.get(), data, dataSize, nullptr));
        responseHeaders.set(String::fromLatin1("Content-Type"), String::fromUTF8(contentType.get()));
        responseBody.append(std::span<const uint8_t>(data, dataSize));
        return 200;
    }

    g_warning("Failed to load inspector resource %s: %s", resourcePath.get(), error ? error->message : "unknown error");

    return 404;
}

void RemoteInspectorHTTPServer::connectionMainLoop(GRefPtr<GSocketConnection>&& connectionRef)
{
    GSocketConnection* connection = connectionRef.get();
    // g_io_stream_get_*_stream() are transfer-none (owned by the
    // GSocketConnection): take our own references instead of adopting
    // theirs, otherwise the locals free the substreams on return and the
    // connection's dispose later closes dangling streams (segfault).
    GRefPtr<GInputStream> inputStream = GRefPtr<GInputStream>(g_io_stream_get_input_stream(G_IO_STREAM(connection)));
    GRefPtr<GOutputStream> outputStream = GRefPtr<GOutputStream>(g_io_stream_get_output_stream(G_IO_STREAM(connection)));

    // Slowloris guard: the header read below is blocking, so bound the total
    // monotonic time a client may take to deliver a complete header block.
    // Without a total deadline, a peer that trickles bytes slowly would reset
    // the per-read socket timeout indefinitely and exhaust connection threads.
    // The timeout is cleared once the header block arrives so long-lived
    // WebSocket inspector connections are unaffected.
    GSocket* socket = g_socket_connection_get_socket(connection);
    const gint64 headerDeadline = g_get_monotonic_time() + static_cast<gint64>(10) * G_USEC_PER_SEC;

    // Read the request headers (bounded in both size and total elapsed time).
    Vector<uint8_t> buffer;
    std::array<uint8_t, 8192> chunk;
    size_t headerEnd = notFound;
    while (headerEnd == notFound) {
        gint64 remainingUsec = headerDeadline - g_get_monotonic_time();
        if (remainingUsec <= 0)
            return;
        if (socket) {
            guint remainingSeconds = static_cast<guint>((remainingUsec + G_USEC_PER_SEC - 1) / G_USEC_PER_SEC);
            g_socket_set_timeout(socket, remainingSeconds ? remainingSeconds : 1);
        }
        GUniqueOutPtr<GError> error;
        gssize bytesRead = g_input_stream_read(inputStream.get(), chunk.data(), chunk.size(), nullptr, &error.outPtr());
        if (bytesRead <= 0) {
            if (bytesRead < 0)
                g_warning("Remote inspector header read failed: %s", error ? error->message : "unknown error");
            return;
        }
        if (g_get_monotonic_time() > headerDeadline)
            return;
        buffer.append(std::span<const uint8_t>(chunk.data(), static_cast<size_t>(bytesRead)));
        if (buffer.size() > 64 * 1024)
            return;
        for (size_t i = 0; i + 3 < buffer.size(); ++i) {
            if (buffer.span()[i] == '\r' && buffer.span()[i + 1] == '\n' && buffer.span()[i + 2] == '\r' && buffer.span()[i + 3] == '\n') {
                headerEnd = i;
                break;
            }
        }
    }

    if (socket)
        g_socket_set_timeout(socket, 0);

    String headerText = String::fromUTF8(buffer.span().subspan(0, headerEnd));
    Vector<uint8_t> leftover;
    if (buffer.size() > headerEnd + 4)
        leftover.append(std::span<const uint8_t>(buffer.span().data() + headerEnd + 4, buffer.size() - headerEnd - 4));

    auto lines = headerText.split("\r\n"_s);
    if (lines.isEmpty())
        return;
    auto requestLine = lines[0].split(' ');
    if (requestLine.size() < 2)
        return;

    String rawPath = requestLine[1];
    auto queryPosition = rawPath.find('?');
    String path = queryPosition == notFound ? rawPath : rawPath.left(queryPosition);

    HeaderList headers;
    for (size_t i = 1; i < lines.size(); ++i) {
        auto colonPosition = lines[i].find(':');
        if (colonPosition == notFound)
            continue;
        headers.append(std::make_pair(
            lines[i].left(colonPosition).trim(isASCIIWhitespace<char16_t>),
            lines[i].substring(colonPosition + 1).trim(isASCIIWhitespace<char16_t>)));
    }

    String hostHeader = headerValue(headers, "host"_s);
    String originHeader = headerValue(headers, "origin"_s);
    bool trusted = isTrustedRequest(hostHeader, originHeader);

    auto writeResponse = [&](unsigned statusCode, const WebCore::HTTPHeaderMap& responseHeaders, std::span<const uint8_t> body) {
        StringBuilder builder;
        builder.append(makeString("HTTP/1.1 "_s, String::number(statusCode), ' ', String::fromLatin1(httpStatusPhrase(statusCode)), "\r\n"_s));
        for (auto& field : responseHeaders)
            builder.append(field.key, ": "_s, field.value, "\r\n"_s);
        builder.append(makeString("Content-Length: "_s, String::number(body.size()), "\r\nConnection: close\r\n\r\n"_s));
        CString headerUtf8 = builder.toString().utf8();
        if (!writeAll(outputStream.get(), std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(headerUtf8.data()), headerUtf8.length())))
            g_warning("Remote inspector failed to write HTTP %u response headers", statusCode);
        else if (!body.empty() && !writeAll(outputStream.get(), body))
            g_warning("Remote inspector failed to write HTTP %u response body (%zu bytes)", statusCode, body.size());
        GUniqueOutPtr<GError> flushError;
        if (!g_output_stream_flush(outputStream.get(), nullptr, &flushError.outPtr()))
            g_warning("Remote inspector failed to flush HTTP %u response: %s", statusCode, flushError ? flushError->message : "unknown error");
    };

    // WebSocket upgrade for the inspector socket endpoint.
    if (trusted && headerContainsToken(headers, "upgrade"_s, "websocket"_s) && path.startsWith("/socket"_s)) {
        String key = headerValue(headers, "sec-websocket-key"_s).trim(isASCIIWhitespace<char16_t>);
        if (key.isEmpty())
            return;

        auto items = path.split('/');
        if (items.size() != 4)
            return;
        uint64_t connectionID = items[1].toDouble();
        uint64_t targetID = items[2].toDouble();
        String targetType = items[3];

        auto digest = PAL::Crypto::CryptoDigest::create(PAL::Crypto::CryptoDigest::Algorithm::SHA_1);
        String acceptInput = makeString(key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"_s);
        CString acceptUtf8 = acceptInput.utf8();
        digest->addBytes(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(acceptUtf8.data()), acceptUtf8.length()));
        String accept = base64EncodeToString(digest->computeHash().span());

        StringBuilder responseBuilder;
        responseBuilder.append("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "_s, accept, "\r\n"_s);
        String offeredProtocol = headerValue(headers, "sec-websocket-protocol"_s).trim(isASCIIWhitespace<char16_t>);
        if (!offeredProtocol.isEmpty()) {
            auto firstProtocol = offeredProtocol.split(',')[0].trim(isASCIIWhitespace<char16_t>);
            if (!firstProtocol.isEmpty())
                responseBuilder.append("Sec-WebSocket-Protocol: "_s, firstProtocol, "\r\n"_s);
        }
        responseBuilder.append("\r\n"_s);
        CString responseUtf8 = responseBuilder.toString().utf8();
        if (!writeAll(outputStream.get(), std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(responseUtf8.data()), responseUtf8.length())))
            return;
        GUniqueOutPtr<GError> flushError;
        if (!g_output_stream_flush(outputStream.get(), nullptr, &flushError.outPtr())) {
            g_warning("Remote inspector failed to flush WebSocket handshake: %s", flushError ? flushError->message : "unknown error");
            return;
        }

        auto wsConnection = std::make_shared<WebSocketConnection>();
        wsConnection->socketConnection = connectionRef;
        wsConnection->inputStream = inputStream;
        wsConnection->outputStream = outputStream;
        wsConnection->readBuffer = WTF::move(leftover);

        {
            std::lock_guard<std::mutex> lock(m_mapMutex);
            m_webSocketConnectionMap.set(std::make_pair(connectionID, targetID), wsConnection);
            m_webSocketConnectionToTargetMap.set(wsConnection.get(), std::make_pair(connectionID, targetID));
        }

        RunLoop::mainSingleton().dispatch([this, connectionID, targetID, targetType = targetType.isolatedCopy()]() mutable {
            m_client->inspect(connectionID, targetID, WTF::move(targetType), RemoteInspectorClient::InspectorType::HTTP);
        });

        // Frame loop (blocking reads on this thread; client-bridge calls are
        // dispatched back to the main run loop).
        std::array<uint8_t, 16384> readChunk;
        bool shouldLoop = true;
        while (shouldLoop) {
            GUniqueOutPtr<GError> error;
            gssize bytesRead = g_input_stream_read(inputStream.get(), readChunk.data(), readChunk.size(), nullptr, &error.outPtr());
            if (bytesRead <= 0) {
                if (bytesRead < 0)
                    g_warning("Remote inspector WebSocket read failed: %s", error ? error->message : "unknown error");
                break;
            }
            wsConnection->readBuffer.append(std::span<const uint8_t>(readChunk.data(), static_cast<size_t>(bytesRead)));

            while (shouldLoop) {
                auto& receiveBuffer = wsConnection->readBuffer;
                if (receiveBuffer.size() < 2)
                    break;
                uint8_t firstByte = receiveBuffer[0];
                bool fin = firstByte & 0x80;
                uint8_t opcode = firstByte & 0x0f;
                uint8_t secondByte = receiveBuffer[1];
                bool masked = secondByte & 0x80;
                uint64_t payloadLength = secondByte & 0x7f;
                size_t headerLength = 2;
                if (payloadLength == 126) {
                    if (receiveBuffer.size() < 4)
                        break;
                    payloadLength = (static_cast<uint64_t>(receiveBuffer[2]) << 8) | receiveBuffer[3];
                    headerLength = 4;
                } else if (payloadLength == 127) {
                    if (receiveBuffer.size() < 10)
                        break;
                    payloadLength = 0;
                    for (int i = 0; i < 8; ++i)
                        payloadLength = (payloadLength << 8) | receiveBuffer[2 + i];
                    headerLength = 10;
                }
                if (masked)
                    headerLength += 4;
                if (payloadLength > 512ull * 1024 * 1024) {
                    shouldLoop = false;
                    break;
                }
                if (receiveBuffer.size() < headerLength + payloadLength)
                    break;

                Vector<uint8_t> payload;
                const uint8_t* payloadData = receiveBuffer.span().data() + headerLength;
                if (masked) {
                    const uint8_t* maskKey = payloadData - 4;
                    payload.reserveInitialCapacity(static_cast<size_t>(payloadLength));
                    for (uint64_t i = 0; i < payloadLength; ++i)
                        payload.append(payloadData[i] ^ maskKey[i % 4]);
                } else
                    payload.append(std::span<const uint8_t>(payloadData, static_cast<size_t>(payloadLength)));
                receiveBuffer.removeAt(0, headerLength + static_cast<size_t>(payloadLength));

                if (opcode == 0x8) { // Close.
                    writeWebSocketFrame(*wsConnection, 0x8, payload.span());
                    shouldLoop = false;
                    break;
                }
                if (opcode == 0x9) { // Ping.
                    writeWebSocketFrame(*wsConnection, 0xA, payload.span());
                    continue;
                }
                if (opcode == 0xA) // Pong.
                    continue;
                if (opcode == 0x1 || opcode == 0x2) {
                    if (!fin) {
                        wsConnection->fragmentedMessage = WTF::move(payload);
                        wsConnection->hasFragment = true;
                        continue;
                    }
                } else if (opcode == 0x0) {
                    if (!wsConnection->hasFragment) {
                        shouldLoop = false;
                        break;
                    }
                    wsConnection->fragmentedMessage.append(payload.span());
                    if (!fin)
                        continue;
                    payload = WTF::move(wsConnection->fragmentedMessage);
                    wsConnection->fragmentedMessage.clear();
                    wsConnection->hasFragment = false;
                } else {
                    shouldLoop = false;
                    break;
                }

                String message = String::fromUTF8(payload.span());
                auto wsCopy = wsConnection;
                RunLoop::mainSingleton().dispatch([this, wsCopy, message = message.isolatedCopy()]() mutable {
                    sendMessageToBackend(wsCopy, WTF::move(message));
                });
            }
        }

        {
            std::lock_guard<std::mutex> lock(wsConnection->writeMutex);
            wsConnection->closed = true;
        }
        if (GSocket* wsSocket = g_socket_connection_get_socket(connection)) {
            GUniqueOutPtr<GError> shutdownError;
            if (!g_socket_shutdown(wsSocket, TRUE, TRUE, &shutdownError.outPtr()))
                g_warning("Remote inspector WebSocket shutdown failed: %s", shutdownError ? shutdownError->message : "unknown error");
        }

        RunLoop::mainSingleton().dispatch([this, wsConnection = std::shared_ptr<WebSocketConnection>(wsConnection)]() mutable {
            didCloseWebSocket(wsConnection);
        });
        return;
    }

    if (!trusted) {
        writeResponse(403, WebCore::HTTPHeaderMap(), { });
        return;
    }

    // This server only serves GET (target-list page, inspector resources,
    // and the WebSocket upgrade handled above). Anything else is a 405,
    // not a 200 with the target-list HTML.
    if (requestLine[0] != "GET"_s) {
        WebCore::HTTPHeaderMap allowHeaders;
        allowHeaders.set(String::fromLatin1("Allow"), String::fromLatin1("GET"));
        writeResponse(405, allowHeaders, { });
        return;
    }

    // Handle the HTTP request on the main run loop (RemoteInspectorClient
    // state is main-thread owned), then write the response here.
    unsigned statusCode = 500;
    WebCore::HTTPHeaderMap responseHeaders;
    Vector<uint8_t> responseBody;
    WTF::BinarySemaphore semaphore;
    RunLoop::mainSingleton().dispatch([this, path = path.isolatedCopy(), &responseHeaders, &responseBody, &statusCode, &semaphore]() mutable {
        statusCode = handleRequest(path, responseHeaders, responseBody);
        semaphore.signal();
    });
    semaphore.wait();
    writeResponse(statusCode, responseHeaders, responseBody.span());
}

void RemoteInspectorHTTPServer::sendMessageToBackend(const std::shared_ptr<WebSocketConnection>& connection, const String& message) const
{
    std::pair<uint64_t, uint64_t> target;
    {
        std::lock_guard<std::mutex> lock(m_mapMutex);
        auto it = m_webSocketConnectionToTargetMap.find(connection.get());
        if (it == m_webSocketConnectionToTargetMap.end())
            return;
        target = it->value;
    }
    if (target.first && target.second)
        m_client->sendMessageToBackend(target.first, target.second, message);
}

void RemoteInspectorHTTPServer::sendMessageToFrontend(uint64_t connectionID, uint64_t targetID, const String& message) const
{
    std::shared_ptr<WebSocketConnection> connection;
    {
        std::lock_guard<std::mutex> lock(m_mapMutex);
        auto it = m_webSocketConnectionMap.find(std::make_pair(connectionID, targetID));
        if (it == m_webSocketConnectionMap.end())
            return;
        connection = it->value;
    }

    CString utf8 = message.utf8();
    writeWebSocketFrame(*connection, 0x1, std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length()));
}

void RemoteInspectorHTTPServer::targetDidClose(uint64_t connectionID, uint64_t targetID)
{
    std::shared_ptr<WebSocketConnection> connection;
    {
        std::lock_guard<std::mutex> lock(m_mapMutex);
        auto it = m_webSocketConnectionMap.find(std::make_pair(connectionID, targetID));
        if (it == m_webSocketConnectionMap.end())
            return;
        connection = it->value;
    }

    String reason = "Target closed"_s;
    CString utf8 = reason.utf8();
    Vector<uint8_t> payload;
    payload.append(static_cast<uint8_t>((1001 >> 8) & 0xff));
    payload.append(static_cast<uint8_t>(1001 & 0xff));
    payload.append(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length()));
    writeWebSocketFrame(*connection, 0x8, payload.span());

    {
        std::lock_guard<std::mutex> lock(connection->writeMutex);
        connection->closed = true;
    }
    if (connection->socketConnection) {
        if (GSocket* wsSocket = g_socket_connection_get_socket(connection->socketConnection.get())) {
            GUniqueOutPtr<GError> shutdownError;
            if (!g_socket_shutdown(wsSocket, TRUE, TRUE, &shutdownError.outPtr()))
                g_warning("Remote inspector targetDidClose shutdown failed (connectionID=%" PRIu64 ", targetID=%" PRIu64 "): %s", connectionID, targetID, shutdownError ? shutdownError->message : "unknown error");
        }
    }
}

void RemoteInspectorHTTPServer::didCloseWebSocket(const std::shared_ptr<WebSocketConnection>& connection)
{
    std::pair<uint64_t, uint64_t> target;
    {
        std::lock_guard<std::mutex> lock(m_mapMutex);
        target = m_webSocketConnectionToTargetMap.take(connection.get());
        m_webSocketConnectionMap.remove(target);
    }

    if (!target.first && !target.second)
        return;
    m_client->closeFromFrontend(target.first, target.second);
}

} // namespace WebKit

#endif // ENABLE(REMOTE_INSPECTOR)
