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
    Cookie::SameSitePolicy sameSite = Cookie::SameSitePolicy::None;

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
            domain = attrDomain;
        } else if (equalLettersIgnoringASCIICase(attrName, "path"_s)) {
            if (attrValue.startsWith('/'))
                path = attrValue;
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
        } else if (equalLettersIgnoringASCIICase(attrName, "samesite"_s)) {
            if (attrEquals == notFound || equalLettersIgnoringASCIICase(attrValue, "lax"_s))
                sameSite = Cookie::SameSitePolicy::Lax;
            else if (equalLettersIgnoringASCIICase(attrValue, "strict"_s))
                sameSite = Cookie::SameSitePolicy::Strict;
            else if (equalLettersIgnoringASCIICase(attrValue, "none"_s))
                sameSite = Cookie::SameSitePolicy::None;
        }
    }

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
    return cookie;
}

} // namespace CookieUtil
} // namespace WebCore
