/*
 * Copyright (C) 2010 Apple Inc. All rights reserved.
 * Portions Copyright (c) 2010 Motorola Mobility, Inc. All rights reserved.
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
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#pragma once

#include <WebCore/CertificateSummary.h>
#include <WebCore/NotImplemented.h>
#include <cstdint>
#include <optional>
#include <utility>
#include <wtf/Vector.h>
#include <wtf/persistence/PersistentCoders.h>
#include <wtf/persistence/PersistentDecoder.h>
#include <wtf/persistence/PersistentEncoder.h>
#include <wtf/text/CString.h>

namespace WebCore {

class ResourceError;
class ResourceResponse;

// Bitmask values intentionally match GLib's GTlsCertificateFlags so the
// public GLib API edge shim can convert without remapping individual bits.
enum ZawraTLSCertificateFlags : uint32_t {
    ZawraTLSCertificateFlagNone = 0,
    ZawraTLSCertificateFlagUnknownCA = 1u << 0,
    ZawraTLSCertificateFlagBadIdentity = 1u << 1,
    ZawraTLSCertificateFlagNotActivated = 1u << 2,
    ZawraTLSCertificateFlagExpired = 1u << 3,
    ZawraTLSCertificateFlagRevoked = 1u << 4,
    ZawraTLSCertificateFlagInsecure = 1u << 5,
    ZawraTLSCertificateFlagGenericError = 1u << 6,
};

struct ZawraCertificateInfo {
    Vector<Vector<uint8_t>> derChain;
    Vector<CString> pemChain;
    CString privateKeyPEM;
    CString privateKeyPKCS11URI;
    std::optional<CertificateSummary> summary;

    bool isEmpty() const { return derChain.isEmpty() && pemChain.isEmpty(); }

    ZawraCertificateInfo isolatedCopy() const;

    bool operator==(const ZawraCertificateInfo& other) const
    {
        return derChain == other.derChain
            && pemChain == other.pemChain
            && privateKeyPEM == other.privateKeyPEM
            && privateKeyPKCS11URI == other.privateKeyPKCS11URI;
    }
};

class CertificateInfo {
public:
    CertificateInfo();
    explicit CertificateInfo(const WebCore::ResourceResponse&);
    explicit CertificateInfo(const WebCore::ResourceError&);
    CertificateInfo(ZawraCertificateInfo&&, uint32_t tlsErrors = 0);
    WEBCORE_EXPORT ~CertificateInfo();

    CertificateInfo isolatedCopy() const;

    const ZawraCertificateInfo& certificate() const { return m_certificate; }
    void setCertificate(ZawraCertificateInfo&& certificate) { m_certificate = std::move(certificate); }
    void setCertificate(const ZawraCertificateInfo& certificate) { m_certificate = certificate; }
    uint32_t tlsErrors() const { return m_tlsErrors; }
    void setTLSErrors(uint32_t tlsErrors) { m_tlsErrors = tlsErrors; }

    const Vector<uint8_t>* leafCertificateDER() const
    {
        return m_certificate.derChain.isEmpty() ? nullptr : &m_certificate.derChain[0];
    }

    bool containsNonRootSHA1SignedCertificate() const { notImplemented(); return false; }

    std::optional<CertificateSummary> summary() const;

    bool isEmpty() const { return m_certificate.isEmpty(); }

    bool operator==(const CertificateInfo& other) const
    {
        return m_tlsErrors == other.m_tlsErrors && m_certificate == other.m_certificate;
    }

private:
    ZawraCertificateInfo m_certificate;
    uint32_t m_tlsErrors { 0 };
};

} // namespace WebCore
