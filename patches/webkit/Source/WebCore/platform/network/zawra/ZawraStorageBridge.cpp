#include "config.h"
#include "ZawraStorageBridge.h"
#include "ZawraUrlSanitizer.h"
#include "HTTPParsers.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <optional>
#include <span>
#include <utility>
#include <vector>
// ZSB = ZawraStorageBridge
#include <wtf/ASCIICType.h>
#include <wtf/WallTime.h>
#include <wtf/text/CString.h>
#include <wtf/text/StringToIntegerConversion.h>

static void checkZsbResult(const char* op, int32_t rc)
{
    if (rc != 0)
        fprintf(stderr, "[ZAWRA-STORAGE] %s failed with rc=%d\n", op, rc);
}

extern "C" {
    // Length-based: keys/values may contain embedded NUL (U+0000).
    int32_t Z_LocalStorage_Put(uint64_t hi, uint64_t lo, const char* key, size_t key_len, const char* value, size_t value_len);
    int32_t Z_LocalStorage_Get_Dynamic(uint64_t hi, uint64_t lo, const char* key, size_t key_len, char** out_ptr, size_t* out_len);
    int32_t Z_LocalStorage_GetAll_Dynamic(uint64_t origin_hash_hi, uint64_t origin_hash_lo, char** out_ptr, size_t* out_len);
    void Z_Free_Buffer(uint8_t* ptr, size_t len);
    int32_t Z_LocalStorage_Delete(uint64_t hi, uint64_t lo, const char* key, size_t key_len);
    int32_t Z_LocalStorage_Clear(uint64_t hi, uint64_t lo);
    int32_t Z_Storage_Flush();
    uint8_t Z_Storage_IsWriterProcess();

    void Z_Hash_String(const char* input, uint64_t* out_hi, uint64_t* out_lo);
    int32_t Z_Cookie_Put(uint64_t hi, uint64_t lo, const char* name, const char* value, const char* path, const char* domain, uint64_t expiry, uint8_t flags);
    int32_t Z_Cookie_GetForDomain(uint64_t hi, uint64_t lo, const char* path, char* out_buf, size_t out_buf_len);
    int32_t Z_Cookie_GetForDomainEx(uint64_t hi, uint64_t lo, const char* path, uint8_t is_secure, uint8_t same_site_context, char* out_buf, size_t out_buf_len);
    int32_t Z_Cookie_GetAll(uint8_t** out_ptr, size_t* out_len);
    int32_t Z_History_Put(uint64_t hi, uint64_t lo, const char* url, const char* title, uint64_t timestamp);
    int32_t Z_History_Increment(uint64_t hi, uint64_t lo, int64_t delta);
    int32_t Z_Bookmark_Put(uint64_t hi, uint64_t lo, const char* url, const char* title, const char* folder);
    int32_t Z_Bookmark_Delete(uint64_t hi, uint64_t lo);
    int32_t Z_Bookmark_GetAll(char* out_buf, size_t out_buf_len);
    int32_t Z_Cookie_DeleteForDomain(uint64_t hi, uint64_t lo);
    int32_t Z_Cookie_Delete(uint64_t hi, uint64_t lo, const char* name);
    int32_t Z_Cookie_DeleteAll();
}

namespace {

constexpr size_t kFixedStorageBufSize = 131072;

static bool isStorageWriterProcess(const char* op)
{
    if (Z_Storage_IsWriterProcess() != 0)
        return true;
    static bool loggedNonWriter = false;
    if (!loggedNonWriter) {
        loggedNonWriter = true;
        fprintf(stderr, "[ZAWRA-STORAGE] skipping write '%s' in non-writer process (writes belong to NetworkProcess)\n", op);
    }
    return false;
}

static bool hasEmbeddedNul(const CString& s)
{
    return s.data() && std::memchr(s.data(), '\0', s.length()) != nullptr;
}

struct RustBuffer {
    char* ptr = nullptr;
    size_t len = 0;
    ~RustBuffer()
    {
        if (ptr)
            Z_Free_Buffer(reinterpret_cast<uint8_t*>(ptr), len);
    }
};

struct OwnedRustBytes {
    uint8_t* ptr = nullptr;
    size_t len = 0;
    ~OwnedRustBytes()
    {
        if (ptr)
            Z_Free_Buffer(ptr, len);
    }
};

} // namespace

namespace WebCore {

void ZSB::hashString(const String& input, uint64_t& hi, uint64_t& lo)
{
    Z_Hash_String(input.utf8().data(), &hi, &lo);
}

static String normalizeDomainForHash(const String& domain)
{
    String normalized = domain.convertToASCIILowercase();
    while (!normalized.isEmpty() && normalized[0] == '.')
        normalized = normalized.substring(1);
    return normalized;
}

void ZSB::storeCookie(const URL& url, const String& cookieStr)
{
    if (!isStorageWriterProcess("storeCookie"))
        return;
    auto parts = cookieStr.split(';');
    if (parts.isEmpty())
        return;

    auto pair = parts[0];
    size_t eq = pair.find('=');
    if (eq == WTF::notFound)
        return;

    String name = pair.left(eq).trim(isASCIIWhitespace);
    String value = pair.substring(eq + 1).trim(isASCIIWhitespace);
    if (name.isEmpty())
        return;

    int64_t nowSecs = static_cast<int64_t>(WallTime::now().secondsSinceEpoch().value());
    int64_t expirySecs = 0;
    bool hasMaxAge = false;
    bool shouldDelete = false;
    uint8_t flags = 0;
    String cookiePath;
    String cookieDomain;

    for (size_t i = 1; i < parts.size(); ++i) {
        auto attr = parts[i].trim(isASCIIWhitespace);
        if (attr.isEmpty())
            continue;
        auto lower = attr.convertToASCIILowercase();
        if (lower.startsWith("expires="_s)) {
            if (!hasMaxAge) {
                if (auto parsedDate = parseHTTPDate(attr.substring(8).trim(isASCIIWhitespace))) {
                    int64_t ts = static_cast<int64_t>(parsedDate->secondsSinceEpoch().value());
                    if (ts <= nowSecs) {
                        shouldDelete = true;
                        expirySecs = 0;
                    } else {
                        expirySecs = ts;
                    }
                }
            }
        } else if (lower.startsWith("max-age="_s)) {
            if (auto maxAge = parseInteger<int64_t>(attr.substring(8).trim(isASCIIWhitespace))) {
                hasMaxAge = true;
                if (*maxAge <= 0) {
                    shouldDelete = true;
                    expirySecs = 0;
                } else {
                    shouldDelete = false;
                    if (*maxAge > std::numeric_limits<int64_t>::max() - nowSecs)
                        expirySecs = std::numeric_limits<int64_t>::max();
                    else
                        expirySecs = nowSecs + *maxAge;
                }
            }
        } else if (lower.startsWith("path="_s)) {
            cookiePath = attr.substring(5).trim(isASCIIWhitespace);
        } else if (lower.startsWith("domain="_s)) {
            cookieDomain = attr.substring(7).trim(isASCIIWhitespace);
        } else if (lower == "secure"_s) {
            flags |= 0x01;
        } else if (lower == "httponly"_s) {
            flags |= 0x02;
        } else if (lower.startsWith("samesite="_s)) {
            auto val = attr.substring(9).trim(isASCIIWhitespace).convertToASCIILowercase();
            if (val == "strict"_s)
                flags |= 0x04;
            else if (val == "lax"_s)
                flags |= 0x08;
        }
    }

    if (cookieDomain.isEmpty())
        cookieDomain = url.host().toString();
    if (cookiePath.isEmpty())
        cookiePath = "/"_s;

    uint64_t hi, lo;
    hashString(normalizeDomainForHash(cookieDomain), hi, lo);

    CString nameUtf8 = name.utf8();
    if (hasEmbeddedNul(nameUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] storeCookie rejected: name contains embedded NUL\n");
        return;
    }
    if (shouldDelete) {
        checkZsbResult("Z_Cookie_Delete", Z_Cookie_Delete(hi, lo, nameUtf8.data()));
        return;
    }

    CString valueUtf8 = value.utf8();
    CString pathUtf8 = cookiePath.utf8();
    CString domainUtf8 = cookieDomain.utf8();
    if (hasEmbeddedNul(valueUtf8) || hasEmbeddedNul(pathUtf8) || hasEmbeddedNul(domainUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] storeCookie rejected: cookie value/path/domain contains embedded NUL\n");
        return;
    }

    checkZsbResult("Z_Cookie_Put", Z_Cookie_Put(hi, lo,
        nameUtf8.data(), valueUtf8.data(),
        pathUtf8.data(), domainUtf8.data(),
        static_cast<uint64_t>(expirySecs), flags));
}

void ZSB::storeCookie(const Cookie& cookie)
{
    if (!isStorageWriterProcess("storeCookie(Cookie)"))
        return;
    if (cookie.name.isEmpty() || cookie.domain.isEmpty()) {
        fprintf(stderr, "[ZAWRA-STORAGE] storeCookie(Cookie) rejected: empty name=%d or domain=%d\n",
            cookie.name.isEmpty() ? 1 : 0, cookie.domain.isEmpty() ? 1 : 0);
        return;
    }

    uint64_t hi, lo;
    hashString(normalizeDomainForHash(cookie.domain), hi, lo);

    CString nameUtf8 = cookie.name.utf8();
    if (hasEmbeddedNul(nameUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] storeCookie(Cookie) rejected: name contains embedded NUL\n");
        return;
    }

    if (cookie.session) {
        constexpr int32_t kNsErrorNotFound = -2147023878;
        int32_t rc = Z_Cookie_Delete(hi, lo, nameUtf8.data());
        if (rc != kNsErrorNotFound)
            checkZsbResult("Z_Cookie_Delete", rc);
        return;
    }

    int64_t expirySecs = 0;
    if (cookie.expires) {
        double secs = *cookie.expires / 1000.0;
        constexpr double kMaxExpirySecs = static_cast<double>(std::numeric_limits<int64_t>::max() - 1024);
        if (!std::isfinite(secs) || secs < 0.0) {
            fprintf(stderr, "[ZAWRA-STORAGE] storeCookie(Cookie) received non-finite or negative expiry (%f); clamping to 0\n", secs);
            expirySecs = 0;
        } else if (secs > kMaxExpirySecs) {
            fprintf(stderr, "[ZAWRA-STORAGE] storeCookie(Cookie) expiry (%f) exceeds int64 safe bound; clamping\n", secs);
            expirySecs = std::numeric_limits<int64_t>::max() - 1024;
        } else {
            expirySecs = static_cast<int64_t>(secs);
        }
    }
    int64_t nowSecs = static_cast<int64_t>(WallTime::now().secondsSinceEpoch().value());
    if (cookie.expires && expirySecs <= nowSecs) {
        checkZsbResult("Z_Cookie_Delete", Z_Cookie_Delete(hi, lo, nameUtf8.data()));
        return;
    }

    uint8_t flags = 0;
    if (cookie.secure)
        flags |= 0x01;
    if (cookie.httpOnly)
        flags |= 0x02;
    switch (cookie.sameSite) {
    case Cookie::SameSitePolicy::Strict:
        flags |= 0x04;
        break;
    case Cookie::SameSitePolicy::Lax:
        flags |= 0x08;
        break;
    case Cookie::SameSitePolicy::None:
        break;
    }

    String cookiePath = cookie.path.isEmpty() ? "/"_s : cookie.path;
    CString valueUtf8 = cookie.value.utf8();
    CString pathUtf8 = cookiePath.utf8();
    CString domainUtf8 = cookie.domain.utf8();
    if (hasEmbeddedNul(valueUtf8) || hasEmbeddedNul(pathUtf8) || hasEmbeddedNul(domainUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] storeCookie(Cookie) rejected: cookie value/path/domain contains embedded NUL\n");
        return;
    }
    checkZsbResult("Z_Cookie_Put", Z_Cookie_Put(hi, lo,
        nameUtf8.data(), valueUtf8.data(),
        pathUtf8.data(), domainUtf8.data(),
        static_cast<uint64_t>(expirySecs), flags));
}

String ZSB::getCookies(const URL& url)
{
    uint64_t hi, lo;
    hashString(normalizeDomainForHash(url.host().toString()), hi, lo);
    // Z_Cookie_GetForDomainEx has no *_Dynamic variant; allocate on the heap
    // rather than placing 128 KiB on the stack.
    constexpr uint8_t kCookieSameSiteCtxSameSite = 2;
    constexpr int32_t kNsErrorNotFound = -2147023878;
    const uint8_t isSecure = url.protocolIs("https"_s) ? 1 : 0;
    CString pathUtf8 = url.path().utf8();
    if (hasEmbeddedNul(pathUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] getCookies rejected: path contains embedded NUL\n");
        return String();
    }
    std::vector<char> buf(kFixedStorageBufSize);
    int32_t rc = Z_Cookie_GetForDomainEx(hi, lo, pathUtf8.data(), isSecure, kCookieSameSiteCtxSameSite, buf.data(), buf.size());
    if (rc != 0) {
        if (rc != kNsErrorNotFound)
            checkZsbResult("Z_Cookie_GetForDomainEx", rc);
        return String();
    }
    return String::fromUTF8(buf.data());
}

Vector<Cookie> ZSB::loadAllCookies()
{
    Vector<Cookie> cookies;
    OwnedRustBytes buf;
    int32_t rc = Z_Cookie_GetAll(&buf.ptr, &buf.len);
    if (rc != 0) {
        fprintf(stderr, "[ZAWRA-STORAGE] Z_Cookie_GetAll failed with rc=%d\n", rc);
        return cookies;
    }
    if (!buf.ptr) {
        if (buf.len > 0)
            fprintf(stderr, "[ZAWRA-STORAGE] Z_Cookie_GetAll returned null buffer with non-zero len=%zu\n", buf.len);
        return cookies;
    }
    if (buf.len == 0)
        return cookies;

    size_t offset = 0;
    auto readU32LE = [&](uint32_t& out) -> bool {
        if (buf.len - offset < sizeof(uint32_t))
            return false;
        out = static_cast<uint32_t>(buf.ptr[offset])
            | (static_cast<uint32_t>(buf.ptr[offset + 1]) << 8)
            | (static_cast<uint32_t>(buf.ptr[offset + 2]) << 16)
            | (static_cast<uint32_t>(buf.ptr[offset + 3]) << 24);
        offset += sizeof(uint32_t);
        return true;
    };
    auto readI64LE = [&](int64_t& out) -> bool {
        if (buf.len - offset < sizeof(int64_t))
            return false;
        uint64_t raw = static_cast<uint64_t>(buf.ptr[offset])
            | (static_cast<uint64_t>(buf.ptr[offset + 1]) << 8)
            | (static_cast<uint64_t>(buf.ptr[offset + 2]) << 16)
            | (static_cast<uint64_t>(buf.ptr[offset + 3]) << 24)
            | (static_cast<uint64_t>(buf.ptr[offset + 4]) << 32)
            | (static_cast<uint64_t>(buf.ptr[offset + 5]) << 40)
            | (static_cast<uint64_t>(buf.ptr[offset + 6]) << 48)
            | (static_cast<uint64_t>(buf.ptr[offset + 7]) << 56);
        out = static_cast<int64_t>(raw);
        offset += sizeof(int64_t);
        return true;
    };
    auto readU8 = [&](uint8_t& out) -> bool {
        if (buf.len - offset < sizeof(uint8_t))
            return false;
        out = buf.ptr[offset++];
        return true;
    };
    auto readUTF8Field = [&](String& out) -> bool {
        uint32_t fieldLen = 0;
        if (!readU32LE(fieldLen))
            return false;
        if (buf.len - offset < fieldLen)
            return false;
        out = fieldLen == 0
            ? emptyString()
            : String::fromUTF8(std::span { buf.ptr + offset, static_cast<size_t>(fieldLen) });
        offset += fieldLen;
        return true;
    };

    double nowMs = WallTime::now().secondsSinceEpoch().milliseconds();
    while (offset < buf.len) {
        size_t recordStart = offset;
        int64_t expirySecs = 0;
        uint8_t flags = 0;
        String domain;
        String path;
        String name;
        String value;
        if (!readI64LE(expirySecs) || !readU8(flags)
            || !readUTF8Field(domain) || !readUTF8Field(path)
            || !readUTF8Field(name) || !readUTF8Field(value)) {
            fprintf(stderr, "[ZAWRA-STORAGE] Z_Cookie_GetAll truncated/corrupt record at offset=%zu (len=%zu, parsed=%zu)\n",
                recordStart, buf.len, cookies.size());
            break;
        }

        Cookie cookie;
        cookie.name = WTF::move(name);
        cookie.value = WTF::move(value);
        cookie.domain = WTF::move(domain);
        cookie.path = path.isEmpty() ? "/"_s : WTF::move(path);
        cookie.created = nowMs;
        if (expirySecs > 0) {
            cookie.expires = static_cast<double>(expirySecs) * 1000.0;
            cookie.session = false;
        } else {
            cookie.expires = std::nullopt;
            cookie.session = true;
        }
        cookie.secure = (flags & 0x01) != 0;
        cookie.httpOnly = (flags & 0x02) != 0;
        if (flags & 0x04)
            cookie.sameSite = Cookie::SameSitePolicy::Strict;
        else if (flags & 0x08)
            cookie.sameSite = Cookie::SameSitePolicy::Lax;
        else
            cookie.sameSite = Cookie::SameSitePolicy::None;

        cookies.append(WTF::move(cookie));
    }
    return cookies;
}

void ZSB::recordHistory(const URL& url, const String& title)
{
    if (!isStorageWriterProcess("recordHistory"))
        return;
    // Strip RFC 3986 userinfo before persisting to BrowserDB history/WAL.
    String safeUrl = Zawra::stripUrlUserinfo(url.string());
    uint64_t hi, lo;
    hashString(safeUrl, hi, lo);
    CString safeUrlUtf8 = safeUrl.utf8();
    CString titleUtf8 = title.utf8();
    if (hasEmbeddedNul(safeUrlUtf8) || hasEmbeddedNul(titleUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] recordHistory rejected: url/title contains embedded NUL\n");
        return;
    }
    uint64_t ts = static_cast<uint64_t>(WallTime::now().secondsSinceEpoch().value());
    checkZsbResult("Z_History_Put", Z_History_Put(hi, lo, safeUrlUtf8.data(), titleUtf8.data(), ts));
}

void ZSB::addBookmark(const URL& url, const String& title, const String& folder)
{
    if (!isStorageWriterProcess("addBookmark"))
        return;
    uint64_t hi, lo;
    CString urlUtf8 = url.string().utf8();
    CString titleUtf8 = title.utf8();
    CString folderUtf8 = folder.utf8();
    if (hasEmbeddedNul(urlUtf8) || hasEmbeddedNul(titleUtf8) || hasEmbeddedNul(folderUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] addBookmark rejected: url/title/folder contains embedded NUL\n");
        return;
    }
    hashString(url.string(), hi, lo);
    checkZsbResult("Z_Bookmark_Put", Z_Bookmark_Put(hi, lo, urlUtf8.data(), titleUtf8.data(), folderUtf8.data()));
}

void ZSB::removeBookmark(const URL& url)
{
    if (!isStorageWriterProcess("removeBookmark"))
        return;
    uint64_t hi, lo;
    hashString(url.string(), hi, lo);
    checkZsbResult("Z_Bookmark_Delete", Z_Bookmark_Delete(hi, lo));
}

String ZSB::getBookmarks()
{
    // Z_Bookmark_GetAll has no *_Dynamic variant matching its pipe-delimited
    // format (url|title|folder\n); heap-allocate to avoid a 128 KiB stack buffer.
    std::vector<char> buf(kFixedStorageBufSize);
    int32_t rc = Z_Bookmark_GetAll(buf.data(), buf.size());
    if (rc != 0) {
        checkZsbResult("Z_Bookmark_GetAll", rc);
        return String();
    }
    return String::fromUTF8(buf.data());
}

void ZSB::deleteCookiesForDomain(const String& domain)
{
    if (!isStorageWriterProcess("deleteCookiesForDomain"))
        return;
    uint64_t hi, lo;
    hashString(normalizeDomainForHash(domain), hi, lo);
    checkZsbResult("Z_Cookie_DeleteForDomain", Z_Cookie_DeleteForDomain(hi, lo));
}

void ZSB::deleteCookie(const URL& url, const String& name)
{
    if (!isStorageWriterProcess("deleteCookie"))
        return;
    uint64_t hi, lo;
    CString nameUtf8 = name.utf8();
    if (hasEmbeddedNul(nameUtf8)) {
        fprintf(stderr, "[ZAWRA-STORAGE] deleteCookie rejected: name contains embedded NUL\n");
        return;
    }
    hashString(normalizeDomainForHash(url.host().toString()), hi, lo);
    checkZsbResult("Z_Cookie_Delete", Z_Cookie_Delete(hi, lo, nameUtf8.data()));
}

void ZSB::deleteAllCookies()
{
    if (!isStorageWriterProcess("deleteAllCookies"))
        return;
    checkZsbResult("Z_Cookie_DeleteAll", Z_Cookie_DeleteAll());
}

void ZSB::incrementHistoryVisit(const URL& url)
{
    if (!isStorageWriterProcess("incrementHistoryVisit"))
        return;
    uint64_t hi, lo;
    hashString(url.string(), hi, lo);
    checkZsbResult("Z_History_Increment", Z_History_Increment(hi, lo, 1));
}

void ZSB::storeDataWithTTL(uint64_t originHashHi, uint64_t originHashLo, const String& key, const String& value, uint64_t ttl)
{
    if (!isStorageWriterProcess("storeDataWithTTL"))
        return;
    (void)ttl;
    auto keyUtf8 = key.utf8();
    auto valueUtf8 = value.utf8();
    checkZsbResult("Z_LocalStorage_Put", Z_LocalStorage_Put(originHashHi, originHashLo, keyUtf8.data(), keyUtf8.length(), valueUtf8.data(), valueUtf8.length()));
}

String ZSB::getData(uint64_t originHashHi, uint64_t originHashLo, const String& key)
{
    auto keyUtf8 = key.utf8();
    RustBuffer buf;
    // NS_OK (0) signals found (including empty value -> non-null emptyString());
    // any other return means not found (null String).
    if (Z_LocalStorage_Get_Dynamic(originHashHi, originHashLo, keyUtf8.data(), keyUtf8.length(), &buf.ptr, &buf.len) != 0)
        return String();
    return (!buf.ptr || !buf.len) ? emptyString() : String::fromUTF8(std::span { buf.ptr, buf.len });
}

HashMap<String, String> ZSB::getAllData(uint64_t originHashHi, uint64_t originHashLo)
{
    HashMap<String, String> items;
    RustBuffer buf;
    if (Z_LocalStorage_GetAll_Dynamic(originHashHi, originHashLo, &buf.ptr, &buf.len) != 0 || !buf.ptr || buf.len < sizeof(uint32_t))
        return items;

    // Binary format: u32le total_len, then (u32le klen, key, u32le vlen, value)*
    uint32_t totalLen = 0;
    std::memcpy(&totalLen, buf.ptr, sizeof(totalLen));
    const uint8_t* data = reinterpret_cast<const uint8_t*>(buf.ptr + sizeof(uint32_t));
    size_t remaining = std::min<size_t>(totalLen, buf.len - sizeof(uint32_t));
    auto readU32 = [&]() -> std::optional<uint32_t> {
        if (remaining < 4)
            return std::nullopt;
        uint32_t v = 0;
        std::memcpy(&v, data, 4);
        data += 4;
        remaining -= 4;
        return v;
    };
    while (remaining > 0) {
        auto klen = readU32();
        if (!klen || *klen > remaining)
            break;
        String key = String::fromUTF8(std::span { data, static_cast<size_t>(*klen) });
        data += *klen;
        remaining -= *klen;
        auto vlen = readU32();
        if (!vlen || *vlen > remaining)
            break;
        String value = String::fromUTF8(std::span { data, static_cast<size_t>(*vlen) });
        data += *vlen;
        remaining -= *vlen;
        items.add(std::move(key), std::move(value));
    }
    return items;
}

void ZSB::removeData(uint64_t originHashHi, uint64_t originHashLo, const String& key)
{
    if (!isStorageWriterProcess("removeData"))
        return;
    auto keyUtf8 = key.utf8();
    checkZsbResult("Z_LocalStorage_Delete", Z_LocalStorage_Delete(originHashHi, originHashLo, keyUtf8.data(), keyUtf8.length()));
}

void ZSB::clearData(uint64_t originHashHi, uint64_t originHashLo)
{
    if (!isStorageWriterProcess("clearData"))
        return;
    checkZsbResult("Z_LocalStorage_Clear", Z_LocalStorage_Clear(originHashHi, originHashLo));
}

void ZSB::flushStorage()
{
    if (!isStorageWriterProcess("flushStorage"))
        return;
    checkZsbResult("Z_Storage_Flush", Z_Storage_Flush());
}

} // namespace WebCore
