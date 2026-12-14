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

#pragma once
#pragma once

#if ENABLE(REMOTE_INSPECTOR)

#include "RemoteInspectorClient.h"
#include <wtf/HashMap.h>
#include <wtf/Vector.h>
#include <wtf/glib/GRefPtr.h>
#include <memory>
#include <mutex>

namespace WebCore {
class HTTPHeaderMap;
}

namespace WebKit {

// Zawra-native remote inspector HTTP server (replaces the libsoup
// SoupServer-based implementation). Listening and per-connection handling
// use GSocket directly: HTTP requests are handled on the main run loop,
// WebSocket connections run on a detached thread per connection with
// main-loop dispatch for client-bridge calls.
class RemoteInspectorHTTPServer final : public RemoteInspectorObserver {
public:
    static RemoteInspectorHTTPServer& singleton();

    bool start(GRefPtr<GSocketAddress>&&, unsigned inspectorPort);
    bool isRunning() const { return !!m_listener; }
    const String& inspectorServerAddress() const LIFETIME_BOUND;

    void sendMessageToFrontend(uint64_t connectionID, uint64_t targetID, const String& message) const;
    void targetDidClose(uint64_t connectionID, uint64_t targetID);

private:
    struct WebSocketConnection {
        GRefPtr<GSocketConnection> socketConnection;
        GRefPtr<GInputStream> inputStream;
        GRefPtr<GOutputStream> outputStream;
        std::mutex writeMutex;
        Vector<uint8_t> readBuffer;
        Vector<uint8_t> fragmentedMessage;
        bool hasFragment { false };
        bool closed { false };
    };

    static void writeWebSocketFrame(WebSocketConnection&, uint8_t opcode, std::span<const uint8_t> payload);
    unsigned handleRequest(const String& path, WebCore::HTTPHeaderMap& responseHeaders, Vector<uint8_t>& responseBody) const;
    void acceptNextConnection();
    void handleNewConnection(GSocketConnection*);
    void connectionMainLoop(GRefPtr<GSocketConnection>&&);
    void didCloseWebSocket(const std::shared_ptr<WebSocketConnection>&);
    void sendMessageToBackend(const std::shared_ptr<WebSocketConnection>&, const String&) const;

    void targetListChanged(RemoteInspectorClient&) override { }
    void connectionClosed(RemoteInspectorClient&) override { }

    GRefPtr<GSocketListener> m_listener;
    std::unique_ptr<RemoteInspectorClient> m_client;
    mutable std::mutex m_mapMutex;
    HashMap<std::pair<uint64_t, uint64_t>, std::shared_ptr<WebSocketConnection>> m_webSocketConnectionMap;
    HashMap<WebSocketConnection*, std::pair<uint64_t, uint64_t>> m_webSocketConnectionToTargetMap;
};

} // namespace WebKit

#endif // ENABLE(REMOTE_INSPECTOR)
