#pragma once

// Zawra URL credential sanitisation.
//
// Shared by the WebCore storage bridge (history) and the WebKit network-cache
// bridge: a URL carrying RFC 3986 userinfo (`scheme://user:pass@host/`) must
// never be persisted to BrowserDB or printed to logs.
//
// The scanner drops only the userinfo component and its terminating '@';
// everything else is preserved byte for byte (no re-encoding, no
// normalisation). Strings without "://" are treated as non-URLs and returned
// unchanged, and URLs without userinfo are a no-op.

#include <cstdint>
#include <cstring>
#include <limits>
#include <optional>
#include <span>

#include <wtf/text/MakeString.h>
#include <wtf/text/WTFString.h>

namespace Zawra {

struct UserinfoRange {
    // Index just past "scheme://" (start of the userinfo component).
    size_t authorityStart;
    // Index of the '@' terminating the userinfo component.
    size_t at;
};

// Offset of the '@' terminating the userinfo of the authority that starts at
// `authorityStart`, or nullopt. The authority ends at the first '/', '?' or
// '#'. Per RFC 3986 the userinfo is everything before the *last* '@' in the
// authority, so `http://a@b@host/` drops `a@b`.
template<typename CharacterAt>
std::optional<size_t> userinfoEnd(size_t length, size_t authorityStart, CharacterAt characterAt)
{
    size_t authorityEnd = length;
    for (size_t i = authorityStart; i < length; ++i) {
        auto character = characterAt(i);
        if (character == '/' || character == '?' || character == '#') {
            authorityEnd = i;
            break;
        }
    }
    for (size_t i = authorityEnd; i > authorityStart; --i) {
        if (characterAt(i - 1) == '@')
            return i - 1;
    }
    return std::nullopt;
}

// Locate the userinfo component of the first `scheme://` URL in a sequence of
// `length` characters. Returns nullopt when there is no scheme separator or no
// userinfo.
template<typename CharacterAt>
std::optional<UserinfoRange> findUserinfo(size_t length, CharacterAt characterAt)
{
    constexpr auto notFound = std::numeric_limits<size_t>::max();
    size_t schemeSeparator = notFound;
    for (size_t i = 0; i + 3 <= length; ++i) {
        if (characterAt(i) == ':' && characterAt(i + 1) == '/' && characterAt(i + 2) == '/') {
            schemeSeparator = i;
            break;
        }
    }
    if (schemeSeparator == notFound)
        return std::nullopt;
    auto authorityStart = schemeSeparator + 3;
    auto at = userinfoEnd(length, authorityStart, characterAt);
    if (!at)
        return std::nullopt;
    return UserinfoRange { authorityStart, *at };
}

// Strip the userinfo component from a URL. Returns `url` unchanged (no
// allocation) when it has no userinfo or is not a URL.
inline String stripUrlUserinfo(const String& url)
{
    std::optional<UserinfoRange> range;
    if (url.is8Bit()) {
        auto characters = url.span8();
        range = findUserinfo(characters.size(), [&](size_t i) { return characters[i]; });
    } else {
        auto characters = url.span16();
        range = findUserinfo(characters.size(), [&](size_t i) { return characters[i]; });
    }
    if (!range)
        return url;
    return makeString(
        url.substring(0, static_cast<unsigned>(range->authorityStart)),
        url.substring(static_cast<unsigned>(range->at + 1)));
}

// True when `bytes` contains any `scheme://userinfo@host` URL.
//
// Serialized WebKit strings are either raw 8-bit bytes or native-endian
// UTF-16 code units, so both interpretations are probed; code units are read
// with memcpy to stay alignment- and endian-safe on arbitrary buffers. A
// false positive only costs one skipped cache record.
inline bool containsUrlWithUserinfo(std::span<const uint8_t> bytes)
{
    auto scan = [](size_t length, auto characterAt) {
        constexpr auto notFound = std::numeric_limits<size_t>::max();
        size_t offset = 0;
        while (offset + 3 <= length) {
            size_t schemeSeparator = notFound;
            for (size_t i = offset; i + 3 <= length; ++i) {
                if (characterAt(i) == ':' && characterAt(i + 1) == '/' && characterAt(i + 2) == '/') {
                    schemeSeparator = i;
                    break;
                }
            }
            if (schemeSeparator == notFound)
                return false;
            if (userinfoEnd(length, schemeSeparator + 3, characterAt))
                return true;
            offset = schemeSeparator + 3;
        }
        return false;
    };

    if (scan(bytes.size(), [&](size_t i) { return bytes[i]; }))
        return true;
    if (bytes.size() % 2)
        return false;
    return scan(bytes.size() / 2, [&](size_t i) {
        char16_t unit = 0;
        std::memcpy(&unit, bytes.data() + i * 2, sizeof(unit));
        return unit;
    });
}

} // namespace Zawra
