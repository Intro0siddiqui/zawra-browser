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

#include "config.h"

#if USE(SOUP)

#include "ZawraNetworkSession.h"

#include "AuthenticationChallenge.h"
#include "CertificateInfo.h"
#include "Logging.h"
#include "ResourceError.h"
#include <cstdio>
#include <filesystem>
#include <pal/crypto/CryptoDigest.h>
#include <wtf/FileSystem.h>
#include <wtf/HashSet.h>
#include <wtf/NeverDestroyed.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/text/Base64.h>
#include <wtf/text/CString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringToIntegerConversion.h>

namespace WebCore {

WTF_MAKE_TZONE_ALLOCATED_IMPL(ZawraNetworkSession);

static CString& initialAcceptLanguages()
{
    static NeverDestroyed<CString> storage;
    return storage.get();
}

class HostTLSCertificateSet {
public:
    void add(const ZawraCertificateInfo& certificate)
    {
        String certificateHash = computeCertificateHash(certificate);
        if (!certificateHash.isEmpty())
            m_certificates.add(certificateHash);
        else
            std::fprintf(stderr, "[ZAWRA-NET WARN] HostTLSCertificateSet::add: empty certificate chain; ignoring\n");
    }

    bool contains(const ZawraCertificateInfo& certificate) const
    {
        String certificateHash = computeCertificateHash(certificate);
        if (certificateHash.isEmpty())
            return false;
        return m_certificates.contains(certificateHash);
    }

private:
    static String computeCertificateHash(const ZawraCertificateInfo& certificate)
    {
        if (!certificate.derChain.isEmpty() && !certificate.derChain[0].isEmpty()) {
            auto digest = PAL::Crypto::CryptoDigest::create(PAL::Crypto::CryptoDigest::Algorithm::SHA_256);
            digest->addBytes(certificate.derChain[0].span());
            return base64EncodeToString(digest->computeHash());
        }

        if (!certificate.pemChain.isEmpty() && !certificate.pemChain[0].isNull()) {
            auto digest = PAL::Crypto::CryptoDigest::create(PAL::Crypto::CryptoDigest::Algorithm::SHA_256);
            digest->addBytes(std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(certificate.pemChain[0].data()), certificate.pemChain[0].length()));
            return base64EncodeToString(digest->computeHash());
        }

        return String();
    }

    HashSet<String> m_certificates;
};

ZawraNetworkSession::ZawraNetworkSession(PAL::SessionID sessionID)
    : m_sessionID(sessionID)
{
    if (!initialAcceptLanguages().isNull())
        m_acceptLanguages = initialAcceptLanguages();
}

ZawraNetworkSession::~ZawraNetworkSession() = default;

void ZawraNetworkSession::setHSTSPersistentStorage(const String& directory)
{
    if (m_sessionID.isEphemeral())
        return;

    if (!FileSystem::makeAllDirectories(directory)) {
        RELEASE_LOG_ERROR(Network, "Unable to create the HSTS storage directory \"%s\". Using a memory enforcer instead.", directory.utf8().data());
        return;
    }

    m_hstsStorageDirectory = directory;
    loadHSTSPoliciesFromPersistentStorage();
}

static String hstsStorageFilePath(const String& directory)
{
    CString storagePath = FileSystem::fileSystemRepresentation(directory);
    auto filename = (std::filesystem::path(storagePath.data()) / "hsts-storage.txt").u8string();
    return String::fromUTF8(std::span<const char>(reinterpret_cast<const char*>(filename.data()), filename.size()));
}

void ZawraNetworkSession::loadHSTSPoliciesFromPersistentStorage()
{
    if (m_hstsStorageDirectory.isEmpty())
        return;

    auto fileContent = FileSystem::readEntireFile(hstsStorageFilePath(m_hstsStorageDirectory));
    if (!fileContent)
        return;

    String content = String::fromUTF8(fileContent->span());
    double now = WallTime::now().secondsSinceEpoch().seconds();
    for (auto& line : content.split('\n')) {
        auto fields = line.split('\t');
        if (fields.size() != 4)
            continue;
        auto maxAge = parseInteger<int64_t>(fields[1]);
        auto created = parseInteger<int64_t>(fields[2]);
        if (!maxAge || !created || fields[0].isEmpty())
            continue;
        if (static_cast<double>(*created) + static_cast<double>(*maxAge) <= now)
            continue;
        HSTSPolicy policy;
        policy.domain = fields[0];
        policy.maxAge = *maxAge;
        policy.created = WallTime::fromRawSeconds(static_cast<double>(*created));
        policy.includeSubdomains = equalLettersIgnoringASCIICase(fields[3], "1"_s);
        m_hstsPolicies.set(policy.domain, WTF::move(policy));
    }
}

void ZawraNetworkSession::saveHSTSPoliciesToPersistentStorage() const
{
    if (m_hstsStorageDirectory.isEmpty())
        return;

    StringBuilder builder;
    for (auto& entry : m_hstsPolicies) {
        auto& policy = entry.value;
        builder.append(policy.domain);
        builder.append('\t');
        builder.append(String::number(policy.maxAge));
        builder.append('\t');
        builder.append(String::number(static_cast<int64_t>(policy.created.secondsSinceEpoch().seconds())));
        builder.append('\t');
        builder.append(policy.includeSubdomains ? '1' : '0');
        builder.append('\n');
    }
    CString utf8 = builder.toString().utf8();
    FileSystem::overwriteEntireFile(hstsStorageFilePath(m_hstsStorageDirectory),
        std::span<const uint8_t>(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.length()));
}

void ZawraNetworkSession::getHostNamesWithHSTSCache(HashSet<String>& hostNames)
{
    for (auto& entry : m_hstsPolicies)
        hostNames.add(entry.value.domain);
}

void ZawraNetworkSession::deleteHSTSCacheForHostNames(const Vector<String>& hostNames)
{
    for (const auto& hostName : hostNames)
        m_hstsPolicies.remove(hostName);
    saveHSTSPoliciesToPersistentStorage();
}

void ZawraNetworkSession::clearHSTSCache(WallTime modifiedSince)
{
    Vector<String> keysToRemove;
    for (auto& entry : m_hstsPolicies) {
        if (entry.value.created >= modifiedSince)
            keysToRemove.append(entry.key);
    }
    for (auto& key : keysToRemove)
        m_hstsPolicies.remove(key);
    saveHSTSPoliciesToPersistentStorage();
}

bool ZawraNetworkSession::isHSTSHost(StringView host) const
{
    if (m_hstsPolicies.isEmpty() || host.isEmpty())
        return false;

    double now = WallTime::now().secondsSinceEpoch().seconds();
    auto isLive = [&](const HSTSPolicy& policy) {
        return policy.created.secondsSinceEpoch().seconds() + static_cast<double>(policy.maxAge) > now;
    };

    if (auto it = m_hstsPolicies.find<ASCIICaseInsensitiveStringViewHashTranslator>(host); it != m_hstsPolicies.end() && isLive(it->value))
        return true;

    // Include-subdomains policies apply to parent domains of the host.
    auto hostString = host.toString();
    while (true) {
        auto dotPosition = hostString.find('.', 1);
        if (dotPosition == notFound)
            break;
        auto parent = hostString.substring(dotPosition + 1);
        if (auto it = m_hstsPolicies.find<ASCIICaseInsensitiveStringViewHashTranslator>(parent); it != m_hstsPolicies.end() && it->value.includeSubdomains && isLive(it->value))
            return true;
        hostString = parent;
    }
    return false;
}

static inline bool stringIsNumeric(const std::string_view& str)
{
    return std::all_of(str.cbegin(), str.cend(), [](const auto c) {
        return WTF::isASCIIDigit(c);
    });
}

// Old versions of WebKit created this cache (libsoup cache files).
void ZawraNetworkSession::clearOldCache(const String& cacheDirectory)
{
    CString cachePath = FileSystem::fileSystemRepresentation(cacheDirectory);
    std::filesystem::path dirPath(cachePath.data());
    std::error_code ec;
    if (!std::filesystem::is_regular_file(dirPath / "soup.cache2", ec))
        return;

    for (const auto& entry : std::filesystem::directory_iterator(dirPath, ec)) {
        if (ec) {
            std::fprintf(stderr, "[ZAWRA-NET WARN] clearOldCache directory_iterator error path=%s err=%s\n", cachePath.data(), ec.message().c_str());
            break;
        }
        auto nameStr = entry.path().filename().string();
        std::string_view nameView(nameStr);
        if (!nameView.starts_with("soup.cache") && !stringIsNumeric(nameView))
            continue;

        std::error_code entryEc;
        if (entry.is_regular_file(entryEc) && !entryEc) {
            std::error_code rmEc;
            if (!std::filesystem::remove(entry.path(), rmEc) && rmEc)
                std::fprintf(stderr, "[ZAWRA-NET WARN] clearOldCache remove failed path=%s err=%s\n", entry.path().string().c_str(), rmEc.message().c_str());
        }
    }
}

void ZawraNetworkSession::setProxySettings(const ZawraNetworkProxySettings& settings)
{
    // Stored for API compatibility. z-net's transport does not yet consume
    // proxy settings (this was already true for HTTP/HTTPS loads, which
    // never went through the SoupSession after the z-net cutover).
    m_proxySettings = settings;
}

void ZawraNetworkSession::setInitialAcceptLanguages(const CString& languages)
{
    initialAcceptLanguages() = languages;
}

void ZawraNetworkSession::setAcceptLanguages(const CString& languages)
{
    m_acceptLanguages = languages;
}

void ZawraNetworkSession::setIgnoreTLSErrors(bool ignoreTLSErrors)
{
    m_ignoreTLSErrors = ignoreTLSErrors;
}

static StringView hostForComparison(const URL& requestURL)
{
    StringView host = requestURL.host();

    // If the host component of the URL is an IPv6 address, it will be
    // surrounded by [ ] brackets. We have to remove them because they're part
    // of the WTF::URL's host component and the string representation of the URL,
    // but not part of GUri or SoupURI's host and not part of the host passed to
    // allowSpecificHTTPSCertificateForHost.
    if (host[0] == '[' && host.length() >= 2 && host[host.length() - 1] == ']')
        return host.substring(1, host.length() - 2);

    return host;
}

std::optional<ResourceError> ZawraNetworkSession::checkTLSErrors(const URL& requestURL, const ZawraCertificateInfo& certificate, uint32_t tlsErrors)
{
    if (m_ignoreTLSErrors || !tlsErrors)
        return std::nullopt;

    auto it = m_allowedCertificates.find<ASCIICaseInsensitiveStringViewHashTranslator>(hostForComparison(requestURL));
    if (it != m_allowedCertificates.end() && it->value.contains(certificate))
        return std::nullopt;

    return ResourceError::tlsError(requestURL, tlsErrors, certificate);
}

void ZawraNetworkSession::allowSpecificHTTPSCertificateForHost(const CertificateInfo& certificateInfo, const String& host)
{
    m_allowedCertificates.add(host, HostTLSCertificateSet()).iterator->value.add(certificateInfo.certificate());
}

} // namespace WebCore

#endif
