#include "config.h"
#include "ZawraStorageBridge.h"
#include "ZawraUrlSanitizer.h"
#include <cstdio>
#include <cstring>
#include <span>
#include <utility>
// ZSB = ZawraStorageBridge
#include <wtf/text/CString.h>
#include <wtf/DateMath.h>
#include <wtf/WallTime.h>
#include <wtf/ASCIICType.h>

static void checkZsbResult(const char* op, int32_t rc)
{
    if (rc != 0)
        fprintf(stderr, "[ZAWRA-STORAGE] %s failed with rc=%d\n", op, rc);
}

extern "C" {
    // Length-based: keys/values may contain embedded NUL (U+0000).
    int32_t Z_LocalStorage_Put(uint64_t hi, uint64_t lo, const char* key, size_t key_len, const char* value, size_t value_len);
    int32_t Z_LocalStorage_Get(uint64_t hi, uint64_t lo, const char* key, size_t key_len, char* out_buf, size_t out_buf_len, size_t* out_len_used);
    int32_t Z_LocalStorage_Get_Dynamic(uint64_t hi, uint64_t lo, const char* key, size_t key_len, char** out_ptr, size_t* out_len);
    int32_t Z_LocalStorage_GetAll_Dynamic(uint64_t origin_hash_hi, uint64_t origin_hash_lo, char** out_ptr, size_t* out_len);
    void Z_Free_Buffer(uint8_t* ptr, size_t len);
    int32_t Z_LocalStorage_Delete(uint64_t hi, uint64_t lo, const char* key, size_t key_len);
    int32_t Z_LocalStorage_Clear(uint64_t hi, uint64_t lo);
    int32_t Z_Storage_Flush();

    void Z_Hash_String(const char* input, uint64_t* out_hi, uint64_t* out_lo);
    int32_t Z_Cookie_Put(uint64_t hi, uint64_t lo, const char* name, const char* value, const char* path, const char* domain, uint64_t expiry, uint8_t flags);
    int32_t Z_Cookie_GetForDomain(uint64_t hi, uint64_t lo, const char* path, char* out_buf, size_t out_buf_len);
    int32_t Z_History_Put(uint64_t hi, uint64_t lo, const char* url, const char* title, uint64_t timestamp);
    int32_t Z_Bookmark_Put(uint64_t hi, uint64_t lo, const char* url, const char* title, const char* folder);
    int32_t Z_Bookmark_Delete(uint64_t hi, uint64_t lo);
    int32_t Z_Bookmark_GetAll(char* out_buf, size_t out_buf_len);
    int32_t Z_Cookie_DeleteForDomain(uint64_t hi, uint64_t lo);
    int32_t Z_Cookie_Delete(uint64_t hi, uint64_t lo, const char* name);
    int32_t Z_Cookie_DeleteAll();
    int32_t Z_History_Increment(uint64_t hi, uint64_t lo, int64_t delta);
    int32_t Z_Storage_Wipe();
}

namespace WebCore {

void ZSB::hashString(const String& input, uint64_t& hi, uint64_t& lo)
{
    Z_Hash_String(input.utf8().data(), &hi, &lo);
}

void ZSB::storeCookie(const URL& url, const String& cookieStr)
{
    uint64_t hi, lo;
    hashString(url.host().toString(), hi, lo);

    auto parts = cookieStr.split(';');
    if (parts.isEmpty()) return;
    
    auto kv = parts[0].split('=');
    if (kv.size() < 2) return;
    
    String name = kv[0].trim(isASCIIWhitespace);
    String value = kv[1].trim(isASCIIWhitespace);

    uint64_t expiry = 0;
    uint8_t flags = 0;
    String cookiePath;
    String cookieDomain;

    for (size_t i = 1; i < parts.size(); ++i) {
        auto attr = parts[i].trim(isASCIIWhitespace);
        if (attr.isEmpty()) continue;

        auto lowerAttr = attr.convertToASCIILowercase();
        if (lowerAttr.startsWith("expires="_s)) {
            auto val = attr.substring(8);
            bool ok = false;
            double ts = val.toDouble(&ok);
            if (ok && ts > 0)
                expiry = static_cast<uint64_t>(ts);
        } else if (lowerAttr.startsWith("max-age="_s)) {
            auto val = attr.substring(8);
            bool ok = false;
            double maxAge = val.toDouble(&ok);
            if (ok && maxAge > 0)
                expiry = static_cast<uint64_t>(WallTime::now().secondsSinceEpoch().value()) + static_cast<uint64_t>(maxAge);
        } else if (lowerAttr.startsWith("path="_s)) {
            cookiePath = attr.substring(5);
        } else if (lowerAttr.startsWith("domain="_s)) {
            cookieDomain = attr.substring(7);
        } else if (lowerAttr == "secure"_s) {
            flags |= 0x01;
        } else if (lowerAttr == "httponly"_s) {
            flags |= 0x02;
        } else if (lowerAttr.startsWith("samesite="_s)) {
            auto val = attr.substring(9).convertToASCIILowercase();
            if (val == "strict"_s)
                flags |= 0x04;
            else if (val == "lax"_s)
                flags |= 0x08;
            // "none" -> no flag
        }
    }

    checkZsbResult("Z_Cookie_Put", Z_Cookie_Put(hi, lo,
        name.utf8().data(),
        value.utf8().data(),
        cookiePath.utf8().data(),
        cookieDomain.utf8().data(),
        expiry,
        flags));
}

String ZSB::getCookies(const URL& url)
{
    uint64_t hi, lo;
    hashString(url.host().toString(), hi, lo);

    char buf[131072];
    if (Z_Cookie_GetForDomain(hi, lo, url.path().utf8().data(), buf, sizeof(buf)) == 0)
        return String::fromUTF8(buf);
    
    return String();
}

void ZSB::recordHistory(const URL& url, const String& title)
{
    // Never persist URL credentials: Z_History_Put writes straight into the
    // BrowserDB history table (and its WAL), so strip RFC 3986 userinfo from
    // both the stored URL and the hash used to key it.
    String safeUrl = Zawra::stripUrlUserinfo(url.string());
    uint64_t hi, lo;
    hashString(safeUrl, hi, lo);
    
    uint64_t ts = static_cast<uint64_t>(WallTime::now().secondsSinceEpoch().value());
    checkZsbResult("Z_History_Put", Z_History_Put(hi, lo, safeUrl.utf8().data(), title.utf8().data(), ts));
}

void ZSB::addBookmark(const URL& url, const String& title, const String& folder)
{
    uint64_t hi, lo;
    hashString(url.string(), hi, lo);
    checkZsbResult("Z_Bookmark_Put", Z_Bookmark_Put(hi, lo, url.string().utf8().data(), title.utf8().data(), folder.utf8().data()));
}

void ZSB::removeBookmark(const URL& url)
{
    uint64_t hi, lo;
    hashString(url.string(), hi, lo);
    checkZsbResult("Z_Bookmark_Delete", Z_Bookmark_Delete(hi, lo));
}

String ZSB::getBookmarks()
{
    char buf[131072];
    if (Z_Bookmark_GetAll(buf, sizeof(buf)) == 0)
        return String::fromUTF8(buf);
    return String();
}

void ZSB::deleteCookiesForDomain(const String& domain)
{
    uint64_t hi, lo;
    hashString(domain, hi, lo);
    checkZsbResult("Z_Cookie_DeleteForDomain", Z_Cookie_DeleteForDomain(hi, lo));
}


void ZSB::deleteCookie(const URL& url, const String& name)
{
    uint64_t hi, lo;
    hashString(url.host().toString(), hi, lo);
    checkZsbResult("Z_Cookie_Delete", Z_Cookie_Delete(hi, lo, name.utf8().data()));
}

void ZSB::deleteAllCookies()
{
    checkZsbResult("Z_Cookie_DeleteAll", Z_Cookie_DeleteAll());
}

void ZSB::incrementHistoryVisit(const URL& url)
{
    uint64_t hi, lo;
    hashString(url.string(), hi, lo);
    checkZsbResult("Z_History_Increment", Z_History_Increment(hi, lo, 1));
}

void ZSB::storeDataWithTTL(uint64_t originHashHi, uint64_t originHashLo, const String& key, const String& value, uint64_t ttl)
{
    (void)ttl;
    auto keyUtf8 = key.utf8();
    auto valueUtf8 = value.utf8();
    checkZsbResult("Z_LocalStorage_Put", Z_LocalStorage_Put(originHashHi, originHashLo, keyUtf8.data(), keyUtf8.length(), valueUtf8.data(), valueUtf8.length()));
}

String ZSB::getData(uint64_t originHashHi, uint64_t originHashLo, const String& key)
{
    auto keyUtf8 = key.utf8();
    char* buf = nullptr;
    size_t bufLen = 0;
    // NS_OK (0) signals found — including a legitimately empty value
    // (buf == nullptr, bufLen == 0 -> emptyString(), non-null); any other
    // return means not found (null String). Dynamically allocated so values
    // larger than 128 KiB are not truncated.
    if (Z_LocalStorage_Get_Dynamic(originHashHi, originHashLo, keyUtf8.data(), keyUtf8.length(), &buf, &bufLen) == 0) {
        if (!buf || !bufLen) {
            if (buf)
                Z_Free_Buffer(reinterpret_cast<uint8_t*>(buf), bufLen);
            return emptyString();
        }
        String result = String::fromUTF8(std::span { buf, bufLen });
        Z_Free_Buffer(reinterpret_cast<uint8_t*>(buf), bufLen);
        return result;
    }
    if (buf)
        Z_Free_Buffer(reinterpret_cast<uint8_t*>(buf), bufLen);
    return String();
}

HashMap<String, String> ZSB::getAllData(uint64_t originHashHi, uint64_t originHashLo)
{
    HashMap<String, String> items;
    char* buf = nullptr;
    size_t bufLen = 0;
    if (Z_LocalStorage_GetAll_Dynamic(originHashHi, originHashLo, &buf, &bufLen) == 0 && buf && bufLen >= sizeof(uint32_t)) {
        // Binary format: u32le total_len, then (u32le klen, key, u32le vlen, value)*
        uint32_t totalLen = 0;
        std::memcpy(&totalLen, buf, sizeof(totalLen));
        const uint8_t* data = reinterpret_cast<const uint8_t*>(buf + sizeof(uint32_t));
        size_t remaining = std::min<size_t>(totalLen, bufLen - sizeof(uint32_t));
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
    }
    if (buf)
        Z_Free_Buffer(reinterpret_cast<uint8_t*>(buf), bufLen);
    return items;
}

void ZSB::removeData(uint64_t originHashHi, uint64_t originHashLo, const String& key)
{
    auto keyUtf8 = key.utf8();
    checkZsbResult("Z_LocalStorage_Delete", Z_LocalStorage_Delete(originHashHi, originHashLo, keyUtf8.data(), keyUtf8.length()));
}

void ZSB::clearData(uint64_t originHashHi, uint64_t originHashLo)
{
    checkZsbResult("Z_LocalStorage_Clear", Z_LocalStorage_Clear(originHashHi, originHashLo));
}

void ZSB::flushStorage()
{
    checkZsbResult("Z_Storage_Flush", Z_Storage_Flush());
}

} // namespace WebCore
