#pragma once

// Zawra URL credential sanitisation — thin wrapper over Rust Z_NetHelper_*.
// Strips RFC 3986 userinfo (`scheme://user:pass@host/`) without re-encoding.
// Strings without "://" or without userinfo are returned unchanged (no allocation).

#include <cstddef>
#include <cstdint>
#include <span>

#include <wtf/text/MakeString.h>
#include <wtf/text/WTFString.h>

extern "C" {
bool Z_NetHelper_FindUserinfo8(const uint8_t* ptr, size_t len, size_t* out_auth_start, size_t* out_at);
bool Z_NetHelper_FindUserinfo16(const uint16_t* ptr, size_t len, size_t* out_auth_start, size_t* out_at);
bool Z_NetHelper_ContainsUrlUserinfo(const uint8_t* ptr, size_t len);
}

namespace Zawra {

// Strip the userinfo component from a URL. Returns `url` unchanged (no
// allocation) when it has no userinfo or is not a URL.
inline String stripUrlUserinfo(const String& url)
{
    size_t authStart = 0;
    size_t at = 0;
    bool found = false;
    if (url.is8Bit()) {
        auto s = url.span8();
        found = Z_NetHelper_FindUserinfo8(reinterpret_cast<const uint8_t*>(s.data()), s.size(), &authStart, &at);
    } else {
        auto s = url.span16();
        found = Z_NetHelper_FindUserinfo16(reinterpret_cast<const uint16_t*>(s.data()), s.size(), &authStart, &at);
    }
    if (!found)
        return url;
    return makeString(
        url.substring(0, static_cast<unsigned>(authStart)),
        url.substring(static_cast<unsigned>(at + 1)));
}

// True when `bytes` contains any `scheme://userinfo@host` URL (8-bit or UTF-16).
inline bool containsUrlWithUserinfo(std::span<const uint8_t> bytes)
{
    return Z_NetHelper_ContainsUrlUserinfo(bytes.data(), bytes.size());
}

} // namespace Zawra
