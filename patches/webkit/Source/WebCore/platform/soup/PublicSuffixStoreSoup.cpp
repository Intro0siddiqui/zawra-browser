/*
 * Copyright (C) 2015 Igalia S.L.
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

#include "config.h"
#include "config.h"
#include "PublicSuffixStore.h"

#include <libpsl.h>
#include <wtf/URL.h>
#include <wtf/glib/GUniquePtr.h>
#include <cstdlib>
#include <memory>
#include <wtf/text/CString.h>

// Public suffix lookups backed by libpsl's built-in suffix list
// (replaces soup_tld_domain_is_public_suffix / soup_tld_get_base_domain).

namespace WebCore {

bool PublicSuffixStore::platformIsPublicSuffix(StringView domain) const
{
    if (domain.isEmpty())
        return false;

    CString lowered = domain.convertToASCIILowercase().utf8();
    return psl_is_public_suffix(psl_builtin(), lowered.data());
}

static String permissiveTopPrivateDomain(StringView domain)
{
    auto position = domain.length();
    bool foundDot = false;

    /* If a domain does not have a known public suffix we can just assume
     * the last pair of segments is probably the suffix.
     * Currently this is only used for web-platform.test. */
    while (position-- > 0) {
        if (domain[position] == '.') {
            if (foundDot)
                return domain.substring(position + 1).toString();
            foundDot = true;
        }
    }

    return foundDot ? domain.toString() : String();
}

String PublicSuffixStore::platformTopPrivatelyControlledDomain(StringView domain) const
{
    // This function is expected to work with the format used by cookies, so skip any leading dots.
    unsigned position = 0;
    while (position < domain.length() && domain[position] == '.')
        position++;

    auto tldView = domain.substring(position);
    if (tldView.isEmpty())
        return String();

    if (URL::hostIsIPAddress(tldView))
        return domain.toString();

    const auto tldCString = tldView.utf8();
    // psl_registrable_domain returns a pointer to context-owned storage
    // (valid until the next libpsl call); copy it immediately, never free.
    const char* baseDomain = psl_registrable_domain(psl_builtin(), tldCString.data());
    if (baseDomain)
        return String::fromUTF8(baseDomain);

    // No registrable domain: libpsl returns NULL for public suffixes
    // themselves, single-label names, and invalid hostnames. Single-label
    // and public-suffix inputs have no registrable domain; anything else
    // falls back to the permissive last-two-labels heuristic (e.g.
    // web-platform.test), matching the former libsoup behavior.
    if (psl_is_public_suffix(psl_builtin(), tldCString.data()))
        return String();
    if (!tldView.contains('.'))
        return String();
    return permissiveTopPrivateDomain(tldView);
}

} // namespace WebCore
