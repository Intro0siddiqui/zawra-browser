/*
 * Copyright (C) 2014 Igalia S.L.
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
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR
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

#include "ZawraNetworkProxySettings.h"
#include <gio/gio.h>
#include <glib-object.h>
#include <pal/SessionID.h>
#include <wtf/Function.h>
#include <wtf/HashMap.h>
#include <wtf/Noncopyable.h>
#include <wtf/TZoneMalloc.h>
#include <wtf/WallTime.h>
#include <wtf/glib/GRefPtr.h>
#include <wtf/text/StringHash.h>
#include <wtf/text/WTFString.h>

namespace WebCore {

class CertificateInfo;
class HostTLSCertificateSet;
class ResourceError;

// Zawra-native replacement for ZawraNetworkSession. The former libsoup
// SoupSession (transport, proxy resolver, cookie jar feature, HSTS enforcer
// feature, logger, TLS database) is gone: HTTP/HTTPS transport is z-net,
// cookies live in NetworkStorageSession, and this class only carries the
// per-session settings/state that used to be configured on the SoupSession:
// proxy settings, accept languages, TLS error policy, allowed certificates,
// and the HSTS policy store.
class ZawraNetworkSession {
    WTF_MAKE_TZONE_ALLOCATED(ZawraNetworkSession);
    WTF_MAKE_NONCOPYABLE(ZawraNetworkSession);
public:
    explicit ZawraNetworkSession(PAL::SessionID);
    ~ZawraNetworkSession();

    void setHSTSPersistentStorage(const String& hstsStorageDirectory);

    static void clearOldCache(const String& cacheDirectory);

    void setProxySettings(const ZawraNetworkProxySettings&);
    const ZawraNetworkProxySettings& proxySettings() const { return m_proxySettings; }

    static void setInitialAcceptLanguages(const CString&);
    void setAcceptLanguages(const CString&);
    const CString& acceptLanguages() const { return m_acceptLanguages; }

    WEBCORE_EXPORT void setIgnoreTLSErrors(bool);
    bool ignoreTLSErrors() const { return m_ignoreTLSErrors; }
    std::optional<ResourceError> checkTLSErrors(const URL&, GTlsCertificate*, GTlsCertificateFlags);
    void allowSpecificHTTPSCertificateForHost(const CertificateInfo&, const String& host);

    void getHostNamesWithHSTSCache(HashSet<String>&);
    void deleteHSTSCacheForHostNames(const Vector<String>&);
    void clearHSTSCache(WallTime);
    bool isHSTSHost(StringView host) const;

private:
    struct HSTSPolicy {
        String domain;
        int64_t maxAge { 0 };
        WallTime created;
        bool includeSubdomains { false };
    };

    void saveHSTSPoliciesToPersistentStorage() const;
    void loadHSTSPoliciesFromPersistentStorage();

    PAL::SessionID m_sessionID;
    bool m_ignoreTLSErrors { false };
    ZawraNetworkProxySettings m_proxySettings;
    CString m_acceptLanguages;
    HashMap<String, HostTLSCertificateSet, ASCIICaseInsensitiveHash> m_allowedCertificates;
    HashMap<String, HSTSPolicy, ASCIICaseInsensitiveHash> m_hstsPolicies;
    String m_hstsStorageDirectory;
};

} // namespace WebCore
