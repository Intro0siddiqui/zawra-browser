/*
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
#include "Cookie.h"

#include "HTTPParsers.h"
#include <wtf/text/MakeString.h>
#include "PublicSuffixStore.h"
#include <wtf/WallTime.h>
#include <wtf/text/StringToIntegerConversion.h>

// Zawra-native cookie parsing. This replaces the former libsoup-based
// Cookie(SoupCookie*) / Cookie::toSoupCookie() conversions with a direct
// Set-Cookie header parser producing WebCore::Cookie values.

namespace WebCore {
namespace CookieUtil {

// Both inputs are ASCII-lowercased before comparison (domain attributes are
// lowercased by the caller; hosts are normalized by WTF::URL).
static bool domainMatchesHost(StringView hostView, const String& domain)
{
    if (domain.isEmpty())
        return false;
    String host = hostView.toString().convertToASCIILowercase();
    if (host == domain)
        return true;
    return host.length() > domain.length() + 1
        && host[host.length() - domain.length() - 1] == '.'
        && host.right(domain.length()) == domain;
}

std::optional<Cookie> parseSetCookie(const String& cookieString, const URL& origin)
{
    if (cookieString.isEmpty() || origin.isEmpty())
        return std::nullopt;

    auto parts = cookieString.split(';');
    if (parts.isEmpty())
        return std::nullopt;

    auto firstPair = parts[0].trim(isASCIIWhitespace<char16_t>);
    auto equalsPosition = firstPair.find('=');
    if (equalsPosition == notFound)
        return std::nullopt;

    String name = firstPair.left(equalsPosition).trim(isASCIIWhitespace<char16_t>);
    if (name.isEmpty())
        return std::nullopt;

    String value = firstPair.substring(equalsPosition + 1).trim(isASCIIWhitespace<char16_t>);
    if (value.length() >= 2 && value[0] == '"' && value[value.length() - 1] == '"')
        value = value.substring(1, value.length() - 2);

    String domain = origin.host().toString().convertToASCIILowercase();
    String path = defaultPathForURL(origin);
    std::optional<double> expires;
    bool hasMaxAge = false;
    bool secure = false;
    bool httpOnly = false;
    // RFC 6265bis §5.7 step 17: cookies without a valid SameSite attribute
    // default to Lax behavior rather than None. (Verify WebCore/Cookie.h in
    // WebKit 2.54.4 before switching to SameSitePolicy::Default if present.)
    Cookie::SameSitePolicy sameSite = Cookie::SameSitePolicy::Lax;
    bool hasDomainAttribute = false;
    bool hasPathAttribute = false;
    bool sameSiteExplicitNone = false;
    bool partitioned = false;

    for (size_t i = 1; i < parts.size(); ++i) {
        auto attribute = parts[i].trim(isASCIIWhitespace<char16_t>);
        if (attribute.isEmpty())
            continue;

        auto attrEquals = attribute.find('=');
        String attrName = (attrEquals == notFound ? attribute : attribute.left(attrEquals)).trim(isASCIIWhitespace<char16_t>);
        String attrValue = attrEquals == notFound ? String() : attribute.substring(attrEquals + 1).trim(isASCIIWhitespace<char16_t>);

        if (equalLettersIgnoringASCIICase(attrName, "domain"_s)) {
            String attrDomain = attrValue.convertToASCIILowercase();
            while (!attrDomain.isEmpty() && attrDomain[0] == '.')
                attrDomain = attrDomain.substring(1);
            if (attrDomain.isEmpty())
                continue;
            if (!domainMatchesHost(origin.host(), attrDomain))
                return std::nullopt;
            if (PublicSuffixStore::singleton().isPublicSuffix(attrDomain) && attrDomain != origin.host().toString().convertToASCIILowercase())
                return std::nullopt;
            domain = makeString('.', attrDomain);
            hasDomainAttribute = true;
        } else if (equalLettersIgnoringASCIICase(attrName, "path"_s)) {
            if (attrValue.startsWith('/')) {
                path = attrValue;
                hasPathAttribute = true;
            }
        } else if (equalLettersIgnoringASCIICase(attrName, "expires"_s)) {
            if (!hasMaxAge) {
                if (auto expiry = parseHTTPDate(attrValue))
                    expires = expiry->secondsSinceEpoch().milliseconds();
            }
        } else if (equalLettersIgnoringASCIICase(attrName, "max-age"_s)) {
            if (auto maxAge = parseInteger<int64_t>(attrValue)) {
                hasMaxAge = true;
                double now = WallTime::now().secondsSinceEpoch().milliseconds();
                expires = now + static_cast<double>(*maxAge) * 1000.0;
            }
        } else if (equalLettersIgnoringASCIICase(attrName, "secure"_s)) {
            secure = true;
        } else if (equalLettersIgnoringASCIICase(attrName, "httponly"_s)) {
            httpOnly = true;
        } else if (equalLettersIgnoringASCIICase(attrName, "partitioned"_s)) {
            partitioned = true;
        } else if (equalLettersIgnoringASCIICase(attrName, "samesite"_s)) {
            if (attrEquals == notFound || equalLettersIgnoringASCIICase(attrValue, "lax"_s)) {
                sameSite = Cookie::SameSitePolicy::Lax;
                sameSiteExplicitNone = false;
            } else if (equalLettersIgnoringASCIICase(attrValue, "strict"_s)) {
                sameSite = Cookie::SameSitePolicy::Strict;
                sameSiteExplicitNone = false;
            } else if (equalLettersIgnoringASCIICase(attrValue, "none"_s)) {
                sameSite = Cookie::SameSitePolicy::None;
                sameSiteExplicitNone = true;
            }
        }
    }

    // RFC 6265bis §5.7 steps 19-21. Prefix matching is case-insensitive
    // for user agents (§5.4). Secure-context check is the https-origin
    // check used elsewhere in this layer (no SecurityOrigin is available
    // to this parser, only the origin URL).
    bool isSecureOrigin = origin.protocolIs("https"_s);

    // Step 19 applies to an explicit SameSite=None only; unset/invalid
    // SameSite now defaults to Lax above.
    if (sameSiteExplicitNone && !secure)
        return std::nullopt;

    // CHIPS: Partitioned cookies must carry the Secure attribute.
    if (partitioned && !secure)
        return std::nullopt;

    if (name.startsWithIgnoringASCIICase("__Secure-"_s) && !(secure && isSecureOrigin))
        return std::nullopt;

    // Step 21: Secure, host-only (no Domain attribute), an explicit
    // Path attribute, and path exactly "/".
    if (name.startsWithIgnoringASCIICase("__Host-"_s)
        && !(secure && isSecureOrigin && !hasDomainAttribute && hasPathAttribute && path == "/"_s))
        return std::nullopt;

    Cookie cookie;
    cookie.name = name;
    cookie.value = value;
    cookie.domain = domain;
    cookie.path = path;
    cookie.created = WallTime::now().secondsSinceEpoch().milliseconds();
    cookie.expires = expires;
    cookie.httpOnly = httpOnly;
    cookie.secure = secure;
    cookie.session = !expires.has_value();
    cookie.sameSite = sameSite;
    // NOTE: WebCore/Cookie.h (WebKit 2.54.4) is not in this snapshot; verify
    // whether Cookie exposes a `partitioned` or `partitionKey` field before
    // uncommenting the assignment below (libsoup-3.0 has no
    // `soup_cookie_get_partitioned`, and CookieSoup.cpp no longer uses libsoup).
    // cookie.partitioned = partitioned;
    UNUSED_PARAM(partitioned);
    return cookie;
}

} // namespace CookieUtil
} // namespace WebCore
