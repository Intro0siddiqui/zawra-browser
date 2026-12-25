/*
 * Copyright (C) 2013 Apple Inc. All rights reserved.
 * Copyright (C) 2013 University of Szeged. All rights reserved.
 * Copyright (C) 2016 Igalia S.L.
 * Copyright (C) 2017 Endless Mobile, Inc.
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
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS ``AS IS''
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
#include "NetworkStorageSession.h"

#if USE(SOUP)

#include "Cookie.h"
#include "CookieRequestHeaderFieldProxy.h"
#include "CookieStoreGetOptions.h"
#include "HTTPCookieAcceptPolicy.h"
#include "PublicSuffixStore.h"
#include <WebCore/SameSiteInfo.h>
#include <algorithm>
#include "../zawra/ZawraStorageBridge.h"
#include <wtf/FileSystem.h>
#include <wtf/MainThread.h>
#include <wtf/NeverDestroyed.h>
#include <wtf/Vector.h>
#include <wtf/WallTime.h>
#include <wtf/glib/GUniquePtr.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>

#include <cstdio>

extern "C" {
int32_t Z_Vault_StoreCredential(const uint8_t* originPtr, size_t originLen, const uint8_t* userPtr, size_t userLen, const uint8_t* passPtr, size_t passLen);
int32_t Z_Vault_GetCredential(const uint8_t* originPtr, size_t originLen, uint8_t** outUserPtr, size_t* outUserLen, uint8_t** outPassPtr, size_t* outPassLen);
void Z_Vault_FreeBuffer(uint8_t* ptr, size_t len);
}

namespace WebCore {

enum class ForHTTPHeader : bool { No, Yes };

// Zawra-native cookie jar (replaces libsoup SoupCookieJar). Cookies are
// WebCore::Cookie values kept in insertion order; BrowserDB mirroring is
// retained through ZawraStorageBridge, and optional persistence uses an
// own tab-separated jar file in the profile storage path.

static double nowMilliseconds()
{
    return WallTime::now().secondsSinceEpoch().milliseconds();
}

static String normalizedCookieDomain(const String& domain)
{
    String result = domain.convertToASCIILowercase();
    while (!result.isEmpty() && result[0] == '.')
        result = result.substring(1);
    return result;
}

static bool cookieIsExpired(const Cookie& cookie, double now)
{
    return cookie.expires && *cookie.expires <= now;
}

static bool cookieDomainMatchesHost(const Cookie& cookie, StringView host)
{
    String loweredDomain = cookie.domain.convertToASCIILowercase();
    if (loweredDomain.isEmpty())
        return false;
    String loweredHost = host.toString().convertToASCIILowercase();
    if (loweredDomain.startsWith('.')) {
        String bareDomain = normalizedCookieDomain(loweredDomain);
        if (bareDomain.isEmpty())
            return false;
        if (loweredHost == bareDomain)
            return true;
        return loweredHost.length() > bareDomain.length() + 1
            && loweredHost[loweredHost.length() - bareDomain.length() - 1] == '.'
            && loweredHost.right(bareDomain.length()) == bareDomain;
    }
    return loweredHost == loweredDomain;
}

static bool cookiePathMatches(const Cookie& cookie, StringView requestPath)
{
    const String& cookiePath = cookie.path;
    if (requestPath.startsWith(cookiePath))
        return cookiePath.endsWith('/') || requestPath.length() == cookiePath.length() || requestPath[cookiePath.length()] == '/';
    return false;
}

static bool cookieKeyMatches(const Cookie& a, const Cookie& b)
{
    return a.name == b.name && a.domain.convertToASCIILowercase() == b.domain.convertToASCIILowercase() && a.path == b.path;
}

NetworkStorageSession::NetworkStorageSession(PAL::SessionID sessionID, IsInMemoryCookieStore isInMemoryCookieStore)
    : m_sessionID(sessionID)
    , m_isInMemoryCookieStore(isInMemoryCookieStore == IsInMemoryCookieStore::Yes)
    , m_cookieAcceptPolicy(HTTPCookieAcceptPolicy::AlwaysAccept)
{
    if (!m_isInMemoryCookieStore && !m_sessionID.isEphemeral())
        hydrateCookiesFromBrowserDB();
}

NetworkStorageSession::~NetworkStorageSession()
{
    clearCookiesVersionChangeCallbacks();
}

#if HAVE(COOKIE_CHANGE_LISTENER_API)
void NetworkStorageSession::notifyCookie(const Cookie& cookie, bool added)
{
    if (cookie.httpOnly)
        return;

    for (const auto& host : m_cookieChangeObservers.keys()) {
        if (!cookieDomainMatchesHost(cookie, host))
            continue;

        auto observers = m_cookieChangeObservers.getOptional(host);
        if (!observers)
            continue;

        for (auto& observer : *observers) {
            if (added)
                observer.cookiesAdded(host, { cookie });
            else
                observer.cookiesDeleted(host, { cookie });
        }
    }
}

void NetworkStorageSession::notifyCookieAdded(const Cookie& newCookie)
{
    notifyCookie(newCookie, true);
}

void NetworkStorageSession::notifyCookieDeleted(const Cookie& oldCookie)
{
    notifyCookie(oldCookie, false);
}
#endif

void NetworkStorageSession::cookiesDidChange(const Cookie* oldCookie, const Cookie* newCookie)
{
    if (m_cookieObserverHandler)
        m_cookieObserverHandler();

#if HAVE(COOKIE_CHANGE_LISTENER_API)
    if (m_cookieChangeObservers.isEmpty())
        return;

    // In the case of a new cookie *or* an updated cookie we notify the observer.
    // Adding a cookie that matches (name & path) the old one replaces it.
    if (newCookie) {
        notifyCookieAdded(*newCookie);
        return;
    }

    if (oldCookie) {
        notifyCookieDeleted(*oldCookie);
        return;
    }
#else
    UNUSED_PARAM(oldCookie);
    UNUSED_PARAM(newCookie);
#endif
}

void NetworkStorageSession::setCookiePersistentStoragePath(const String& path)
{
    ASSERT(!m_isInMemoryCookieStore);
    m_cookiePersistentStoragePath = path;
    m_cookies.clear();
    loadCookiesFromPersistentStorage();
    hydrateCookiesFromBrowserDB();

#if HAVE(COOKIE_CHANGE_LISTENER_API)
    for (auto& [host, observers] : m_cookieChangeObservers) {
        for (auto& observer : observers)
            observer.allCookiesDeleted();
    }
    for (auto& cookie : m_cookies)
        notifyCookieAdded(cookie);
#endif
}

void NetworkStorageSession::loadCookiesFromPersistentStorage()
{
    if (m_cookiePersistentStoragePath.isEmpty())
        return;

    auto fileContent = FileSystem::readEntireFile(m_cookiePersistentStoragePath);
    if (!fileContent)
        return;

    double now = nowMilliseconds();
    String content = String::fromUTF8(fileContent->span());
    for (auto& line : content.split('\n')) {
        if (line.isEmpty() || line.startsWith('#')) {
            // Lines starting with '#HttpOnly_' carry the httpOnly flag in
            // the domain field prefix (Netscape file convention).
            if (!line.startsWith("#HttpOnly_"_s))
                continue;
        }
        bool httpOnly = line.startsWith("#HttpOnly_"_s);
        // splitAllowingEmptyEntries: a cookie with an empty value writes two
        // adjacent tabs; plain split() would drop the empty field and shift
        // every later column (value would load as the SameSite token).
        auto fields = line.splitAllowingEmptyEntries('\t');
        if (fields.size() < 7)
            continue;
        String domainField = (httpOnly ? fields[0].substring(10) : fields[0]).convertToASCIILowercase();
        bool includeSubdomains = equalLettersIgnoringASCIICase(fields[1], "true"_s);
        if (includeSubdomains && !domainField.isEmpty() && !domainField.startsWith('.'))
            domainField = makeString('.', domainField);
        else if (!includeSubdomains && domainField.startsWith('.'))
            domainField = normalizedCookieDomain(domainField);
        auto expiresSeconds = parseInteger<int64_t>(fields[4]);
        Cookie cookie;
        cookie.domain = domainField;
        cookie.path = fields[2].isEmpty() ? "/"_s : fields[2];
        cookie.secure = equalLettersIgnoringASCIICase(fields[3], "true"_s);
        cookie.name = fields[5];
        cookie.value = fields[6];
        cookie.httpOnly = httpOnly;
        // 8th column: SameSite value written by saveCookiesToPersistentStorage().
        // Legacy 7-column lines (and unrecognized values) keep the Cookie
        // default, SameSitePolicy::None, preserving pre-existing send behavior.
        if (fields.size() >= 8) {
            String sameSiteField = fields[7];
            if (sameSiteField.endsWith('\r'))
                sameSiteField = sameSiteField.left(sameSiteField.length() - 1);
            // equalLettersIgnoringASCIICase requires a lowercase literal
            // (it only lowercases the input string). CookieSoup.cpp parses
            // "strict"/"lax"/"none"; keep the loader in the same form or
            // persisted SameSite attributes silently reload as None.
            if (equalLettersIgnoringASCIICase(sameSiteField, "strict"_s))
                cookie.sameSite = Cookie::SameSitePolicy::Strict;
            else if (equalLettersIgnoringASCIICase(sameSiteField, "lax"_s))
                cookie.sameSite = Cookie::SameSitePolicy::Lax;
            else
                cookie.sameSite = Cookie::SameSitePolicy::None;
        }
        cookie.created = now;
        if (expiresSeconds && *expiresSeconds > 0) {
            cookie.expires = static_cast<double>(*expiresSeconds) * 1000.0;
            cookie.session = false;
            if (*cookie.expires <= now)
                continue;
        } else {
            // Expiry 0/unparseable: session cookies are never persisted
            // (RFC 6265 §5.3). Drop legacy jar lines written by older
            // builds instead of resurrecting them as session cookies.
            continue;
        }
        if (cookie.name.isEmpty() || cookie.domain.isEmpty())
            continue;
        m_cookies.append(WTF::move(cookie));
    }
}

void NetworkStorageSession::hydrateCookiesFromBrowserDB()
{
    if (m_isInMemoryCookieStore || m_sessionID.isEphemeral() || !processMayUseCookieAPI())
        return;

    Vector<Cookie> dbCookies = ZSB::loadAllCookies();
    if (dbCookies.isEmpty())
        return;

    double now = nowMilliseconds();
    size_t hydrated = 0;
    size_t skippedExisting = 0;
    size_t skippedSession = 0;
    size_t skippedExpired = 0;
    for (auto& cookie : dbCookies) {
        if (cookie.session) {
            ++skippedSession;
            continue;
        }
        if (cookieIsExpired(cookie, now)) {
            ++skippedExpired;
            continue;
        }
        cookie.domain = cookie.domain.convertToASCIILowercase();
        if (cookie.path.isEmpty())
            cookie.path = "/"_s;
        if (cookie.name.isEmpty() || cookie.domain.isEmpty())
            continue;
        if (cookie.created <= 0)
            cookie.created = now;

        auto existingIt = std::find_if(m_cookies.begin(), m_cookies.end(), [&](const Cookie& existing) {
            return cookieKeyMatches(existing, cookie);
        });
        if (existingIt != m_cookies.end()) {
            // BrowserDB is updated immediately on every Set-Cookie, whereas the legacy
            // TSV jar can hold stale session tokens and does not store a last-updated
            // timestamp. Prefer BrowserDB when it has a newer/equal expiry until the
            // TSV jar is removed or persists real last-updated timestamps.
            bool dbIsNewer = cookie.expires && (!existingIt->expires || *cookie.expires >= *existingIt->expires);
            if (dbIsNewer) {
                *existingIt = WTF::move(cookie);
                ++hydrated;
            } else {
                ++skippedExisting;
            }
            continue;
        }
        m_cookies.append(WTF::move(cookie));
        ++hydrated;
    }
    fprintf(stderr, "[ZAWRA-STORAGE] Hydrated %zu cookies from BrowserDB (%zu kept existing, %zu skipped session, %zu skipped expired)\n",
        hydrated, skippedExisting, skippedSession, skippedExpired);
}

void NetworkStorageSession::saveCookiesToPersistentStorage() const
{
    if (m_cookiePersistentStoragePath.isEmpty() || m_isInMemoryCookieStore)
        return;

    StringBuilder builder;
    for (auto& cookie : m_cookies) {
        // Session cookies must not survive restart (RFC 6265 §5.3):
        // only persistent cookies (expiry set) are written to the jar file.
        if (cookie.session || !cookie.expires)
            continue;
        if (cookie.httpOnly)
            builder.append("#HttpOnly_"_s);
        bool includeSubdomains = cookie.domain.startsWith('.');
        builder.append(cookie.domain.convertToASCIILowercase());
        builder.append('\t');
        builder.append(includeSubdomains ? "TRUE"_s : "FALSE"_s);
        builder.append('\t');
        builder.append(cookie.path.isEmpty() ? "/"_s : cookie.path);
        builder.append('\t');
        builder.append(cookie.secure ? "TRUE"_s : "FALSE"_s);
        builder.append('\t');
        builder.append(String::number(cookie.session || !cookie.expires ? 0 : static_cast<int64_t>(*cookie.expires / 1000.0)));
        builder.append('\t');
        builder.append(cookie.name);
        builder.append('\t');
        builder.append(cookie.value);
        builder.append('\t');
        switch (cookie.sameSite) {
        case Cookie::SameSitePolicy::Strict:
            builder.append("Strict"_s);
            break;
        case Cookie::SameSitePolicy::Lax:
            builder.append("Lax"_s);
            break;
        case Cookie::SameSitePolicy::None:
            builder.append("None"_s);
            break;
        }
        builder.append('\n');
    }
    CString utf8 = builder.toString().utf8();
    FileSystem::overwriteEntireFile(m_cookiePersistentStoragePath,
        std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length()));
}

void NetworkStorageSession::setCookieObserverHandler(Function<void ()>&& handler)
{
    m_cookieObserverHandler = WTF::move(handler);
}

static ASCIILiteral schemeFromProtectionSpaceServerType(ProtectionSpace::ServerType serverType)
{
    switch (serverType) {
    case ProtectionSpace::ServerType::HTTP:
    case ProtectionSpace::ServerType::ProxyHTTP:
        return "http"_s;
    case ProtectionSpace::ServerType::HTTPS:
    case ProtectionSpace::ServerType::ProxyHTTPS:
        return "https"_s;
    case ProtectionSpace::ServerType::FTP:
    case ProtectionSpace::ServerType::ProxyFTP:
        return "ftp"_s;
    case ProtectionSpace::ServerType::FTPS:
    case ProtectionSpace::ServerType::ProxySOCKS:
        break;
    }
    RELEASE_ASSERT_NOT_REACHED();
}

static ASCIILiteral authTypeFromProtectionSpaceAuthenticationScheme(ProtectionSpace::AuthenticationScheme scheme)
{
    switch (scheme) {
    case ProtectionSpace::AuthenticationScheme::Default:
    case ProtectionSpace::AuthenticationScheme::HTTPBasic:
        return "Basic"_s;
    case ProtectionSpace::AuthenticationScheme::HTTPDigest:
        return "Digest"_s;
    case ProtectionSpace::AuthenticationScheme::NTLM:
        return "NTLM"_s;
    case ProtectionSpace::AuthenticationScheme::Negotiate:
        return "Negotiate"_s;
    case ProtectionSpace::AuthenticationScheme::HTMLForm:
    case ProtectionSpace::AuthenticationScheme::ClientCertificateRequested:
    case ProtectionSpace::AuthenticationScheme::ServerTrustEvaluationRequested:
        ASSERT_NOT_REACHED();
        break;
    case ProtectionSpace::AuthenticationScheme::ClientCertificatePINRequested:
        return "Certificate PIN"_s;
    case ProtectionSpace::AuthenticationScheme::OAuth:
        return "OAuth"_s;
    case ProtectionSpace::AuthenticationScheme::Unknown:
        return "unknown"_s;
    }

    RELEASE_ASSERT_NOT_REACHED();
}

static String buildVaultCredentialKey(const ProtectionSpace& protectionSpace)
{
    StringBuilder builder;
    builder.append(schemeFromProtectionSpaceServerType(protectionSpace.serverType()));
    builder.append("://"_s);
    builder.append(protectionSpace.host().convertToASCIILowercase());
    builder.append(':');
    builder.append(protectionSpace.port());
    builder.append('|');
    builder.append(authTypeFromProtectionSpaceAuthenticationScheme(protectionSpace.authenticationScheme()));
    builder.append('|');
    builder.append(protectionSpace.realm());
    return builder.toString();
}

void NetworkStorageSession::getCredentialFromPersistentStorage(const ProtectionSpace& protectionSpace, GCancellable* cancellable, Function<void (Credential&&)>&& completionHandler)
{
    ASSERT(!m_isInMemoryCookieStore);

    if (m_sessionID.isEphemeral()) {
        completionHandler({ });
        return;
    }

    if (cancellable && g_cancellable_is_cancelled(cancellable)) {
        completionHandler({ });
        return;
    }

    const String& realm = protectionSpace.realm();
    if (realm.isEmpty() || protectionSpace.host().isEmpty()) {
        completionHandler({ });
        return;
    }

    CString keyUtf8 = buildVaultCredentialKey(protectionSpace).utf8();
    uint8_t* userPtr = nullptr;
    size_t userLen = 0;
    uint8_t* passPtr = nullptr;
    size_t passLen = 0;

    int32_t rc = Z_Vault_GetCredential(
        reinterpret_cast<const uint8_t*>(keyUtf8.data()),
        keyUtf8.length(),
        &userPtr,
        &userLen,
        &passPtr,
        &passLen);

    if (rc < 0) {
        std::fprintf(stderr, "[ZAWRA-VAULT] Z_Vault_GetCredential failed (%d) for key %s\n", rc, keyUtf8.data());
        Z_Vault_FreeBuffer(userPtr, userLen);
        Z_Vault_FreeBuffer(passPtr, passLen);
        completionHandler({ });
        return;
    }

    if (rc == 0) {
        Z_Vault_FreeBuffer(userPtr, userLen);
        Z_Vault_FreeBuffer(passPtr, passLen);
        completionHandler({ });
        return;
    }

    String user = (userPtr && userLen > 0)
        ? String::fromUTF8(unsafeMakeSpan(reinterpret_cast<const char*>(userPtr), userLen))
        : emptyString();
    String password = (passPtr && passLen > 0)
        ? String::fromUTF8(unsafeMakeSpan(reinterpret_cast<const char*>(passPtr), passLen))
        : emptyString();

    Z_Vault_FreeBuffer(userPtr, userLen);
    Z_Vault_FreeBuffer(passPtr, passLen);

    if (user.isEmpty()) {
        completionHandler({ });
        return;
    }

    completionHandler(Credential(std::move(user), std::move(password), CredentialPersistence::Permanent));
}

void NetworkStorageSession::saveCredentialToPersistentStorage(const ProtectionSpace& protectionSpace, const Credential& credential)
{
    ASSERT(!m_isInMemoryCookieStore);

    if (m_sessionID.isEphemeral())
        return;

    if (credential.isEmpty())
        return;

    const String& realm = protectionSpace.realm();
    if (realm.isEmpty() || protectionSpace.host().isEmpty())
        return;

    CString keyUtf8 = buildVaultCredentialKey(protectionSpace).utf8();
    CString userUtf8 = credential.user().utf8();
    CString passUtf8 = credential.password().utf8();

    static const uint8_t emptyByte = 0;
    const uint8_t* userData = userUtf8.data() ? reinterpret_cast<const uint8_t*>(userUtf8.data()) : &emptyByte;
    const uint8_t* passData = passUtf8.data() ? reinterpret_cast<const uint8_t*>(passUtf8.data()) : &emptyByte;

    int32_t rc = Z_Vault_StoreCredential(
        reinterpret_cast<const uint8_t*>(keyUtf8.data()),
        keyUtf8.length(),
        userData,
        userUtf8.length(),
        passData,
        passUtf8.length());

    if (rc < 0)
        std::fprintf(stderr, "[ZAWRA-VAULT] Z_Vault_StoreCredential failed (%d) for key %s\n", rc, keyUtf8.data());
}

HTTPCookieAcceptPolicy NetworkStorageSession::effectiveCookieAcceptPolicy() const
{
    if (m_isTrackingPreventionEnabled && m_thirdPartyCookieBlockingMode == ThirdPartyCookieBlockingMode::All
        && m_cookieAcceptPolicy == HTTPCookieAcceptPolicy::AlwaysAccept)
        return HTTPCookieAcceptPolicy::ExclusivelyFromMainDocumentDomain;
    return m_cookieAcceptPolicy;
}

void NetworkStorageSession::setCookieAcceptPolicy(HTTPCookieAcceptPolicy policy)
{
    m_cookieAcceptPolicy = policy;
}

HTTPCookieAcceptPolicy NetworkStorageSession::cookieAcceptPolicy() const
{
    return effectiveCookieAcceptPolicy();
}

void NetworkStorageSession::setTrackingPreventionEnabled(bool enabled)
{
    // Effective policy is derived in effectiveCookieAcceptPolicy(), so
    // toggling tracking prevention only flips the stored flag here; the
    // requested policy in m_cookieAcceptPolicy is preserved and restored
    // automatically when tracking prevention is turned back off.
    m_isTrackingPreventionEnabled = enabled;
}

bool NetworkStorageSession::insertCookie(const Cookie& cookie, const URL& origin, const URL& firstParty)
{
    double now = nowMilliseconds();

    size_t existingIndex = notFound;
    for (size_t i = 0; i < m_cookies.size(); ++i) {
        if (cookieKeyMatches(m_cookies[i], cookie)) {
            existingIndex = i;
            break;
        }
    }
    bool hasExisting = existingIndex != notFound;

    if (cookieIsExpired(cookie, now)) {
        if (hasExisting) {
            Cookie oldCookie = m_cookies[existingIndex];
            m_cookies.removeAt(existingIndex);
            cookiesDidChange(&oldCookie, nullptr);
            saveCookiesToPersistentStorage();
        }
        return false;
    }

    if (!origin.isEmpty()) {
        if (!cookieDomainMatchesHost(cookie, origin.host()))
            return false;

        String domain = normalizedCookieDomain(cookie.domain);
        String originHost = origin.host().toString().convertToASCIILowercase();
        if (PublicSuffixStore::singleton().isPublicSuffix(domain) && domain != originHost)
            return false;

        if (!firstParty.isEmpty()) {
            auto policy = effectiveCookieAcceptPolicy();
            if (policy == HTTPCookieAcceptPolicy::Never)
                return false;
            bool sameRegistrableDomain = RegistrableDomain { origin } == RegistrableDomain { firstParty };
            if (policy == HTTPCookieAcceptPolicy::ExclusivelyFromMainDocumentDomain && !sameRegistrableDomain)
                return false;
            if (policy == HTTPCookieAcceptPolicy::OnlyFromMainDocumentDomain && !sameRegistrableDomain && !hasExisting)
                return false;
        }
    }

    std::optional<Cookie> oldCookie;
    if (hasExisting) {
        oldCookie = m_cookies[existingIndex];
        m_cookies[existingIndex] = cookie;
    } else
        m_cookies.append(cookie);

    cookiesDidChange(oldCookie ? &*oldCookie : nullptr, &cookie);
    saveCookiesToPersistentStorage();
    return true;
}

void NetworkStorageSession::purgeExpiredCookies()
{
    double now = nowMilliseconds();
    bool purgedAny = false;
    for (size_t i = m_cookies.size(); i > 0; --i) {
        if (cookieIsExpired(m_cookies[i - 1], now)) {
            Cookie oldCookie = m_cookies[i - 1];
            m_cookies.removeAt(i - 1);
            cookiesDidChange(&oldCookie, nullptr);
            purgedAny = true;
        }
    }
    if (purgedAny)
        saveCookiesToPersistentStorage();
}

static bool httpOnlyCookieExists(const Vector<Cookie>& cookies, const Cookie& candidate)
{
    for (auto& cookie : cookies) {
        if (cookie.name == candidate.name && cookie.path == candidate.path
            && normalizedCookieDomain(cookie.domain) == normalizedCookieDomain(candidate.domain)
            && cookie.httpOnly)
            return true;
    }
    return false;
}

void NetworkStorageSession::setCookiesFromDOM(const URL& firstParty, const SameSiteInfo&, const URL& url, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, ApplyTrackingPrevention applyTrackingPrevention, RequiresScriptTrackingPrivacy requiresScriptTrackingPrivacy, const String& value, ShouldRelaxThirdPartyCookieBlocking relaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker) const
{
    if (applyTrackingPrevention == ApplyTrackingPrevention::Yes && shouldBlockCookies(firstParty, url, frameID, pageID, relaxThirdPartyCookieBlocking, isKnownCrossSiteTracker))
        return;

    auto cappedLifetime = clientSideCookieCap(RegistrableDomain { firstParty }, requiresScriptTrackingPrivacy, pageID);

    for (auto& cookieString : value.split('\n')) {
        auto parsedCookie = CookieUtil::parseSetCookie(cookieString, url);
        if (!parsedCookie)
            continue;

        // Make sure the cookie is not httpOnly since such cookies should not be set from JavaScript.
        if (parsedCookie->httpOnly)
            continue;

        // Make sure we do not overwrite httpOnly cookies from JavaScript.
        if (httpOnlyCookieExists(m_cookies, *parsedCookie))
            continue;

        // Cap lifetime of persistent, client-side cookies to a week.
        if (cappedLifetime && parsedCookie->expires) {
            double capMilliseconds = cappedLifetime->seconds() * 1000.0;
            double timeIntervalSinceNow = *parsedCookie->expires - nowMilliseconds();
            if (timeIntervalSinceNow > capMilliseconds)
                parsedCookie->expires = nowMilliseconds() + capMilliseconds;
        }

        double now = nowMilliseconds();
        bool inserted = const_cast<NetworkStorageSession*>(this)->insertCookie(*parsedCookie, url, firstParty);
        if (!m_isInMemoryCookieStore && !m_sessionID.isEphemeral()
            && (inserted || cookieIsExpired(*parsedCookie, now)))
            ZSB::storeCookie(*parsedCookie);
    }
}

bool NetworkStorageSession::setCookieFromDOM(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, ApplyTrackingPrevention applyTrackingPrevention, RequiresScriptTrackingPrivacy, const Cookie& cookie, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker) const
{
    if (applyTrackingPrevention == ApplyTrackingPrevention::Yes && shouldBlockCookies(firstParty, url, frameID, pageID, shouldRelaxThirdPartyCookieBlocking, isKnownCrossSiteTracker))
        return false;

    UNUSED_PARAM(sameSiteInfo);

    // Ensure DOM can't overwrite http-only cookies.
    if (httpOnlyCookieExists(m_cookies, cookie))
        return false;

    double now = nowMilliseconds();
    bool inserted = const_cast<NetworkStorageSession*>(this)->insertCookie(cookie, url, firstParty);
    if (!m_isInMemoryCookieStore && !m_sessionID.isEphemeral()
        && (inserted || cookieIsExpired(cookie, now)))
        ZSB::storeCookie(cookie);
    return inserted;
}

void NetworkStorageSession::setCookies(const Vector<Cookie>& cookies, const URL& url, const URL& firstParty)
{
    purgeExpiredCookies();
    double now = nowMilliseconds();
    for (auto& cookie : cookies) {
        bool inserted = insertCookie(cookie, url, firstParty);
        if (!m_isInMemoryCookieStore && !m_sessionID.isEphemeral()
            && (inserted || cookieIsExpired(cookie, now)))
            ZSB::storeCookie(cookie);
    }
}

void NetworkStorageSession::setCookie(const Cookie& cookie)
{
    purgeExpiredCookies();
    URL origin(URL(), makeString("https://"_s, normalizedCookieDomain(cookie.domain), cookie.path));
    bool inserted = insertCookie(cookie, origin, origin);
    if (!m_isInMemoryCookieStore && !m_sessionID.isEphemeral()
        && (inserted || cookieIsExpired(cookie, nowMilliseconds())))
        ZSB::storeCookie(cookie);
}

void NetworkStorageSession::setCookie(const Cookie& cookie, const URL&, const URL&)
{
    setCookie(cookie);
}

void NetworkStorageSession::replaceCookies(const Vector<Cookie>& cookies)
{
    ASSERT(!m_isInMemoryCookieStore);

    m_cookies.clear();
    for (auto& cookie : cookies) {
        auto existingIt = std::find_if(m_cookies.begin(), m_cookies.end(), [&](const Cookie& existing) {
            return cookieKeyMatches(existing, cookie);
        });
        if (existingIt != m_cookies.end())
            *existingIt = cookie;
        else
            m_cookies.append(cookie);
    }

    // Emit one change notification at the end (mirrors the former jar
    // signal behavior of replaceCookies()).
    cookiesDidChange(nullptr, nullptr);
    saveCookiesToPersistentStorage();
}

void NetworkStorageSession::deleteCookie(const Cookie& cookie, CompletionHandler<void()>&& completionHandler)
{
    size_t cookieIndex = notFound;
    for (size_t i = 0; i < m_cookies.size(); ++i) {
        if (cookieKeyMatches(m_cookies[i], cookie)) {
            cookieIndex = i;
            break;
        }
    }
    if (cookieIndex != notFound) {
        Cookie oldCookie = m_cookies[cookieIndex];
        m_cookies.removeAt(cookieIndex);
        cookiesDidChange(&oldCookie, nullptr);
        saveCookiesToPersistentStorage();
    }
    ZSB::deleteCookie(URL({ }, makeString("https://"_s, normalizedCookieDomain(cookie.domain), cookie.path)), cookie.name);
    completionHandler();
}

void NetworkStorageSession::deleteCookie(const URL&, const URL& url, const String& name, CompletionHandler<void()>&& completionHandler) const
{
    auto* self = const_cast<NetworkStorageSession*>(this);
    Vector<Cookie> removedCookies;
    HashSet<String> removedDomains;
    for (size_t i = self->m_cookies.size(); i > 0; --i) {
        if (self->m_cookies[i - 1].name == name && cookieDomainMatchesHost(self->m_cookies[i - 1], url.host())) {
            Cookie oldCookie = self->m_cookies[i - 1];
            String normalizedDomain = normalizedCookieDomain(oldCookie.domain);
            if (!normalizedDomain.isEmpty())
                removedDomains.add(normalizedDomain);
            removedCookies.append(WTF::move(oldCookie));
            self->m_cookies.removeAt(i - 1);
        }
    }
    if (!removedCookies.isEmpty()) {
        for (auto& oldCookie : removedCookies)
            self->cookiesDidChange(&oldCookie, nullptr);
        self->saveCookiesToPersistentStorage();
    }
    if (removedDomains.isEmpty())
        ZSB::deleteCookie(url, name);
    else {
        for (const auto& removedDomain : removedDomains)
            ZSB::deleteCookie(URL({ }, makeString("https://"_s, removedDomain, "/"_s)), name);
    }
    completionHandler();
}

void NetworkStorageSession::deleteAllCookies(CompletionHandler<void()>&& completionHandler)
{
    ZSB::deleteAllCookies();
    bool hadCookies = !m_cookies.isEmpty();
    m_cookies.clear();

    if (hadCookies) {
        cookiesDidChange(nullptr, nullptr);
        saveCookiesToPersistentStorage();
    }

#if HAVE(COOKIE_CHANGE_LISTENER_API)
    for (auto& [host, observers] : m_cookieChangeObservers) {
        for (auto& observer : observers)
            observer.allCookiesDeleted();
    }
#endif

    completionHandler();
}

void NetworkStorageSession::deleteAllCookiesModifiedSince(WallTime timestamp, CompletionHandler<void()>&& completionHandler)
{
    if (timestamp == WallTime::fromRawSeconds(0))
        deleteAllCookies(WTF::move(completionHandler));
    else {
        g_warning("Deleting cookies modified since a given time span is not supported yet");
        completionHandler();
    }
}

void NetworkStorageSession::deleteCookiesForHostnames(std::span<const String> hostnames, IncludeHttpOnlyCookies includeHttpOnlyCookies, ScriptWrittenCookiesOnly, CompletionHandler<void()>&& completionHandler)
{
    for (const auto& hostname : hostnames) {
        Vector<Cookie> removedCookies;
        for (size_t i = m_cookies.size(); i > 0; --i) {
            auto& cookie = m_cookies[i - 1];
            if (includeHttpOnlyCookies == IncludeHttpOnlyCookies::No && cookie.httpOnly)
                continue;
            if (cookieDomainMatchesHost(cookie, hostname)) {
                removedCookies.append(cookie);
                m_cookies.removeAt(i - 1);
            }
        }
        for (auto& removed : removedCookies) {
            String domain = normalizedCookieDomain(removed.domain);
            if (!domain.isEmpty() && !removed.name.isEmpty())
                ZSB::deleteCookie(URL({ }, makeString("https://"_s, domain, "/"_s)), removed.name);
            cookiesDidChange(&removed, nullptr);
        }
    }
    saveCookiesToPersistentStorage();
    completionHandler();
}

void NetworkStorageSession::getHostnamesWithCookies(HashSet<String>& hostnames)
{
    purgeExpiredCookies();
    for (auto& cookie : m_cookies) {
        String domain = normalizedCookieDomain(cookie.domain);
        if (!domain.isEmpty())
            hostnames.add(domain);
    }
}

Vector<Cookie> NetworkStorageSession::getAllCookies()
{
    purgeExpiredCookies();
    return m_cookies;
}

Vector<Cookie> NetworkStorageSession::getCookies(const URL& url)
{
    Vector<Cookie> cookies;
    double now = nowMilliseconds();
    bool isHTTPS = url.protocolIs("https"_s);
    for (auto& cookie : m_cookies) {
        if (cookieIsExpired(cookie, now))
            continue;
        if (!cookieDomainMatchesHost(cookie, url.host()))
            continue;
        if (!cookiePathMatches(cookie, url.path()))
            continue;
        if (cookie.secure && !isHTTPS)
            continue;
        cookies.append(cookie);
    }
    return cookies;
}

void NetworkStorageSession::hasCookies(const RegistrableDomain& domain, CompletionHandler<void(bool)>&& completionHandler) const
{
    for (auto& cookie : m_cookies) {
        if (RegistrableDomain::uncheckedCreateFromHost(normalizedCookieDomain(cookie.domain)) == domain) {
            completionHandler(true);
            return;
        }
    }
    completionHandler(false);
}

std::optional<Vector<Cookie>> NetworkStorageSession::lookupCookies(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, bool forHTTPHeader, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, ApplyTrackingPrevention applyTrackingPrevention, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker, IncludeSecureCookies includeSecureCookies, bool* didAccessSecureCookies) const
{
    if (applyTrackingPrevention == ApplyTrackingPrevention::Yes && shouldBlockCookies(firstParty, url, frameID, pageID, shouldRelaxThirdPartyCookieBlocking, isKnownCrossSiteTracker))
        return std::nullopt;

    Vector<Cookie> result;
    double now = nowMilliseconds();
    bool isHTTPS = url.protocolIs("https"_s);
    bool accessedSecureCookies = false;

    for (auto& cookie : m_cookies) {
        if (cookieIsExpired(cookie, now))
            continue;
        if (!cookieDomainMatchesHost(cookie, url.host()))
            continue;
        if (!cookiePathMatches(cookie, url.path()))
            continue;
        if (!forHTTPHeader && cookie.httpOnly)
            continue;
        if (cookie.secure) {
            if (!isHTTPS)
                continue;
            accessedSecureCookies = true;
            if (includeSecureCookies == IncludeSecureCookies::No)
                continue;
        }
        if (!sameSiteInfo.isSameSite) {
            switch (cookie.sameSite) {
            case Cookie::SameSitePolicy::Strict:
                continue;
            case Cookie::SameSitePolicy::Lax:
                if (!(sameSiteInfo.isTopSite && sameSiteInfo.isSafeHTTPMethod))
                    continue;
                break;
            case Cookie::SameSitePolicy::None:
                break;
            }
        }
        result.append(cookie);
    }

    // Longest path first (RFC 6265 section 5.4 sort), stable for equal paths.
    std::stable_sort(result.begin(), result.end(), [](const Cookie& a, const Cookie& b) {
        return a.path.length() > b.path.length();
    });

    if (didAccessSecureCookies)
        *didAccessSecureCookies = accessedSecureCookies;

    return result;
}

std::pair<String, bool> NetworkStorageSession::lookupCookiesHeaders(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, bool forHTTPHeader, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, ApplyTrackingPrevention applyTrackingPrevention, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker, IncludeSecureCookies includeSecureCookies) const
{
    bool didAccessSecureCookies = false;
    auto cookies = lookupCookies(
        firstParty,
        sameSiteInfo,
        url,
        forHTTPHeader,
        frameID,
        pageID,
        applyTrackingPrevention,
        shouldRelaxThirdPartyCookieBlocking,
        isKnownCrossSiteTracker,
        includeSecureCookies,
        &didAccessSecureCookies);

    if (!cookies || cookies->isEmpty())
        return { { }, didAccessSecureCookies };

    StringBuilder builder;
    bool first = true;
    for (auto& cookie : *cookies) {
        if (!first)
            builder.append("; "_s);
        first = false;
        builder.append(cookie.name);
        builder.append('=');
        builder.append(cookie.value);
    }

    return { builder.toString(), didAccessSecureCookies };
}

bool NetworkStorageSession::getRawCookies(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, ApplyTrackingPrevention applyTrackingPrevention, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, Vector<Cookie>& rawCookies) const
{
    rawCookies.clear();

    auto cookies = lookupCookies(
        firstParty,
        sameSiteInfo,
        url,
        true,
        frameID,
        pageID,
        applyTrackingPrevention,
        shouldRelaxThirdPartyCookieBlocking,
        IsKnownCrossSiteTracker::No,
        IncludeSecureCookies::Yes);

    if (!cookies || cookies->isEmpty())
        return false;

    rawCookies = WTF::move(*cookies);
    return true;
}

Vector<Cookie> NetworkStorageSession::domCookiesForHost(const URL& url)
{
    Vector<Cookie> cookies;
    double now = nowMilliseconds();
    for (auto& cookie : m_cookies) {
        if (cookie.httpOnly)
            continue;
        if (cookieIsExpired(cookie, now))
            continue;
        if (cookieDomainMatchesHost(cookie, url.host()))
            cookies.append(cookie);
    }
    return cookies;
}

std::pair<String, bool> NetworkStorageSession::cookiesForDOM(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, IncludeSecureCookies includeSecureCookies, ApplyTrackingPrevention applyTrackingPrevention, ShouldRelaxThirdPartyCookieBlocking relaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker) const
{
    // Never serve document.cookie from the BrowserDB mirror: that string is
    // raw stored Set-Cookie payloads and bypasses SameSite, expiry, path,
    // Secure and HttpOnly gating. Always go through the gated jar lookup.
    return lookupCookiesHeaders(
        firstParty,
        sameSiteInfo,
        url,
        false,
        frameID,
        pageID,
        applyTrackingPrevention,
        relaxThirdPartyCookieBlocking,
        isKnownCrossSiteTracker,
        includeSecureCookies
    );
}

std::optional<Vector<Cookie>> NetworkStorageSession::cookiesForDOMAsVector(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, IncludeSecureCookies includeSecureCookies, ApplyTrackingPrevention applyTrackingPrevention, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker, CookieStoreGetOptions&& options) const
{
    auto cookies = lookupCookies(
        firstParty,
        sameSiteInfo,
        url,
        false,
        frameID,
        pageID,
        applyTrackingPrevention,
        shouldRelaxThirdPartyCookieBlocking,
        isKnownCrossSiteTracker,
        includeSecureCookies);

    if (!cookies)
        return std::nullopt;

    Vector<Cookie> result;
    for (auto& cookie : *cookies) {
        if (!options.name.isNull() && options.name != cookie.name)
            continue;
        result.append(cookie);
    }

    return result;
}

std::pair<String, bool> NetworkStorageSession::cookieRequestHeaderFieldValue(const URL& firstParty, const SameSiteInfo& sameSiteInfo, const URL& url, std::optional<FrameIdentifier> frameID, std::optional<PageIdentifier> pageID, IncludeSecureCookies includeSecureCookies, ApplyTrackingPrevention applyTrackingPrevention, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker) const
{
    return lookupCookiesHeaders(
        firstParty,
        sameSiteInfo,
        url,
        true,
        frameID,
        pageID,
        applyTrackingPrevention,
        shouldRelaxThirdPartyCookieBlocking,
        isKnownCrossSiteTracker,
        includeSecureCookies);
}

std::pair<String, bool> NetworkStorageSession::cookieRequestHeaderFieldValue(const CookieRequestHeaderFieldProxy& headerFieldProxy) const
{
    return lookupCookiesHeaders(
        headerFieldProxy.firstParty,
        headerFieldProxy.sameSiteInfo,
        headerFieldProxy.url,
        true,
        headerFieldProxy.frameID,
        headerFieldProxy.pageID,
        ApplyTrackingPrevention::Yes,
        ShouldRelaxThirdPartyCookieBlocking::No,
        IsKnownCrossSiteTracker::No,
        headerFieldProxy.includeSecureCookies);
}

#if HAVE(COOKIE_CHANGE_LISTENER_API)
bool NetworkStorageSession::startListeningForCookieChangeNotifications(CookieChangeObserver& observer, const URL& url, const URL& firstParty, FrameIdentifier frameID, PageIdentifier pageID, ShouldRelaxThirdPartyCookieBlocking shouldRelaxThirdPartyCookieBlocking, IsKnownCrossSiteTracker isKnownCrossSiteTracker)
{
    if (shouldBlockCookies(firstParty, url, frameID, pageID, shouldRelaxThirdPartyCookieBlocking, isKnownCrossSiteTracker))
        return false;

    auto host = url.host().toString();
    auto& observers = m_cookieChangeObservers.ensure(host, [] {
        return WeakHashSet<CookieChangeObserver> { };
    }).iterator->value;
    observers.add(observer);
    return true;
}

void NetworkStorageSession::stopListeningForCookieChangeNotifications(CookieChangeObserver& observer, const HashSet<String>& hosts)
{
    for (auto& host : hosts) {
        auto it = m_cookieChangeObservers.find(host);
        if (it == m_cookieChangeObservers.end())
            continue;

        auto& observers = it->value;
        ASSERT(observers.contains(observer));
        observers.remove(observer);

        if (observers.isEmptyIgnoringNullReferences())
            m_cookieChangeObservers.remove(it);
    }
}
#endif

} // namespace WebCore

#endif // USE(SOUP)
