/*
 * Copyright (C) 2016 Igalia S.L.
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
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"
#include "NetworkSessionZawra.h"
#include "../znet/NetworkDataTaskZNet.h"

#include "NetworkProcess.h"
#include "NetworkSessionCreationParameters.h"
#include "WebCookieManager.h"
#include "zawra/WebSocketTaskZawra.h"
#include <WebCore/CookieJar.h>
#include <WebCore/CredentialStorage.h>
#include <WebCore/HTTPHeaderNames.h>
#include <WebCore/NetworkStorageSession.h>
#include <WebCore/RegistrableDomain.h>
#include <WebCore/ResourceRequest.h>
#include <WebCore/SameSiteInfo.h>
#include <WebCore/ShouldRelaxThirdPartyCookieBlocking.h>
#include <WebCore/ZawraNetworkSession.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/text/MakeString.h>

namespace WebKit {
using namespace WebCore;

WTF_MAKE_TZONE_ALLOCATED_IMPL(NetworkSessionZawra);

NetworkSessionZawra::NetworkSessionZawra(NetworkProcess& networkProcess, const NetworkSessionCreationParameters& parameters)
    : NetworkSession(networkProcess, parameters)
    , m_networkSession(makeUnique<ZawraNetworkSession>(m_sessionID))
    , m_persistentCredentialStorageEnabled(parameters.persistentCredentialStorageEnabled)
{
    CheckedPtr storageSession = networkStorageSession();
    ASSERT(storageSession);

    storageSession->setCookieAcceptPolicy(parameters.cookieAcceptPolicy);

    setIgnoreTLSErrors(parameters.ignoreTLSErrors);

    if (parameters.proxySettings.mode != ZawraNetworkProxySettings::Mode::Default)
        setProxySettings(parameters.proxySettings);

    if (!parameters.cookiePersistentStoragePath.isEmpty())
        setCookiePersistentStorage(parameters.cookiePersistentStoragePath, parameters.cookiePersistentStorageType);
    // Otherwise cookies live in the storage session's in-tree jar.

    if (!parameters.hstsStorageDirectory.isEmpty())
        m_networkSession->setHSTSPersistentStorage(parameters.hstsStorageDirectory);
}

NetworkSessionZawra::~NetworkSessionZawra() = default;

void NetworkSessionZawra::setCookiePersistentStorage(const String& storagePath, ZawraCookiePersistentStorageType storageType)
{
    CheckedPtr storageSession = networkStorageSession();
    if (!storageSession)
        return;

    // Both storage kinds now use the storage session's own jar file
    // (mirrored to BrowserDB); the Text/SQLite distinction is retained
    // only for API compatibility.
    UNUSED_PARAM(storageType);
    storageSession->setCookiePersistentStoragePath(storagePath);
}

void NetworkSessionZawra::clearCredentials(WallTime)
{
    if (CheckedPtr storageSession = networkStorageSession())
        storageSession->credentialStorage().clearCredentials();
}

RefPtr<WebSocketTask> NetworkSessionZawra::createWebSocketTask(WebPageProxyIdentifier webPageProxyID, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, NetworkSocketChannel& channel, const ResourceRequest& request, const String& protocol, const ClientOrigin&, bool, bool, OptionSet<WebCore::AdvancedPrivacyProtections>, StoredCredentialsPolicy storedCredentialsPolicy, IsInitiatedByDedicatedWorker)
{
    bool shouldBlockCookies = (isTrackingPreventionEnabled() && RegistrableDomain(request.firstPartyForCookies()).isEmpty())
        || protect(networkStorageSession())->shouldBlockCookies(request, frameID, pageID, networkProcess().shouldRelaxThirdPartyCookieBlockingForPage(webPageProxyID), WebCore::IsKnownCrossSiteTracker::No);

    ResourceRequest handshakeRequest = request;
    if (shouldBlockCookies)
        handshakeRequest.removeHTTPHeaderField(HTTPHeaderName::Cookie);
    else if (storedCredentialsPolicy == StoredCredentialsPolicy::Use && handshakeRequest.allowCookies()) {
        if (auto* storageSession = networkStorageSession()) {
            auto [cookieHeader, secure] = storageSession->cookieRequestHeaderFieldValue(
                handshakeRequest.firstPartyForCookies(),
                SameSiteInfo::create(handshakeRequest),
                handshakeRequest.url(),
                frameID,
                pageID,
                handshakeRequest.url().protocolIs("wss"_s) ? IncludeSecureCookies::Yes : IncludeSecureCookies::No,
                ApplyTrackingPrevention::Yes,
                ShouldRelaxThirdPartyCookieBlocking::No,
                IsKnownCrossSiteTracker::No);
            UNUSED_PARAM(secure);
            if (!cookieHeader.isEmpty())
                handshakeRequest.setHTTPHeaderField(HTTPHeaderName::Cookie, cookieHeader);
            else
                handshakeRequest.removeHTTPHeaderField(HTTPHeaderName::Cookie);
        }
    }

    return WebSocketTask::create(channel, WTF::move(handshakeRequest), protocol, shouldBlockCookies);
}

void NetworkSessionZawra::setIgnoreTLSErrors(bool ignoreTLSErrors)
{
    m_networkSession->setIgnoreTLSErrors(ignoreTLSErrors);
}

void NetworkSessionZawra::allowSpecificHTTPSCertificateForHost(const CertificateInfo& certificateInfo, const String& host)
{
    m_networkSession->allowSpecificHTTPSCertificateForHost(certificateInfo, host);
}

void NetworkSessionZawra::setProxySettings(const ZawraNetworkProxySettings& settings)
{
    m_networkSession->setProxySettings(settings);
    applyZNetSessionProxySettings(sessionID().toUInt64(), settings);
}

} // namespace WebKit
