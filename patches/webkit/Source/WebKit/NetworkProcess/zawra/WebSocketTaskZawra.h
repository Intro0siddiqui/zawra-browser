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

#pragma once

#include <WebCore/ResourceRequest.h>
#include <WebCore/ResourceResponse.h>
#include <gio/gio.h>
#include <wtf/RunLoop.h>
#include <wtf/TZoneMalloc.h>
#include <wtf/glib/GRefPtr.h>
#include <array>

namespace WebKit {
class NetworkSocketChannel;
struct SessionSet;

// Zawra-native WebSocket client task (replaces WebSocketTaskSoup).
// RFC 6455 handshake construction, Sec-WebSocket-Accept validation, masked
// client frame encoding, and strict server frame decoding are delegated to
// z-net's sans-I/O `net_ws_*` C ABI. Async TCP/TLS transport remains on GIO
// (GSocketClient + GTlsClientConnection) until z-net exposes an HTTP/1.1-ALPN
// `net_ws_connect` transport API.
class WebSocketTask : public ThreadSafeRefCountedAndCanMakeThreadSafeWeakPtr<WebSocketTask> {
    WTF_MAKE_TZONE_ALLOCATED(WebSocketTask);
public:
    static Ref<WebSocketTask> create(NetworkSocketChannel&, WebCore::ResourceRequest&&, const String& protocol, bool shouldBlockCookies);
    ~WebSocketTask();

    void sendString(std::span<const uint8_t>, CompletionHandler<void()>&&);
    void sendData(std::span<const uint8_t>, CompletionHandler<void()>&&);
    void close(int32_t code, const String& reason);

    void cancel();
    void resume();

    SessionSet* sessionSet() { return nullptr; }

private:
    enum class State { Connecting, Handshaking, Open, Closing, Closed };

    WebSocketTask(NetworkSocketChannel&, WebCore::ResourceRequest&&, const String& protocol, bool shouldBlockCookies);

    void startConnect();
    void sendHandshakeRequest();
    void didConnect();
    void didFail(String&&);
    void didFailConnectionError(String&&);
    void didClose(unsigned short code, const String& reason);
    void delayFailTimerFired();
    void ensureHandshakeResponseSent(WebCore::ResourceResponse&&);
    void sendHandshakeResponseIfNeeded();

    void readMore();
    void handleReadResult(gssize bytesRead, GError* error);
    void processHandshakeBytes();
    void processFrames();
    bool processOneFrame();

    void sendFrame(uint8_t opcode, std::span<const uint8_t> payload);
    void queueWrite(Vector<uint8_t>&&);
    void startWrite();
    void handleWriteResult(bool success, GError* error);
    void teardownConnection();
    void finishTeardownConnection();
    void maybeFinishTeardownConnection();

    static void connectCallback(GObject*, GAsyncResult*, WebSocketTask*);
    static void tlsHandshakeCallback(GObject*, GAsyncResult*, WebSocketTask*);
    static void readCallback(GObject*, GAsyncResult*, WebSocketTask*);
    static void writeCallback(GObject*, GAsyncResult*, WebSocketTask*);

    WeakPtr<NetworkSocketChannel> m_channel;
    WebCore::ResourceRequest m_request;
    String m_protocolParameter;
    bool m_shouldBlockCookies;
    GRefPtr<GCancellable> m_cancellable;
    GRefPtr<GSocketConnection> m_connection;
    GRefPtr<GTlsConnection> m_tlsConnection;
    GRefPtr<GInputStream> m_inputStream;
    GRefPtr<GOutputStream> m_outputStream;

    State m_state { State::Connecting };
    bool m_receivedDidFail { false };
    bool m_receivedDidClose { false };
    bool m_handshakeResponseSent { false };
    bool m_didSendHandshakeRequest { false };
    String m_selectedProtocol;
    WebCore::ResourceResponse m_handshakeResponse;
    String m_websocketKey;

    Vector<uint8_t> m_receiveBuffer;
    Vector<uint8_t> m_fragmentedMessage;
    uint8_t m_fragmentedOpcode { 0 };
    bool m_hasFragment { false };

    Vector<Vector<uint8_t>> m_writeQueue;
    bool m_writeInProgress { false };
    bool m_readInProgress { false };
    bool m_teardownPending { false };

    unsigned short m_sentCloseCode { 0 };
    String m_sentCloseReason;

    String m_delayErrorMessage;
    RunLoop::Timer m_delayFailTimer;
    std::array<uint8_t, 16 * 1024> m_readChunk;
};

} // namespace WebKit
