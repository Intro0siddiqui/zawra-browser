/*
 * Copyright (C) 2012 Igalia S.L.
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

#include "config.h"

#if USE(SOUP)

#include "CertificateInfo.h"

#include <ResourceError.h>
#include <ResourceResponse.h>
#include <utility>

namespace WebCore {

ZawraCertificateInfo ZawraCertificateInfo::isolatedCopy() const
{
    ZawraCertificateInfo copy;
    copy.derChain.reserveInitialCapacity(derChain.size());
    for (const auto& cert : derChain)
        copy.derChain.append(cert);

    copy.pemChain.reserveInitialCapacity(pemChain.size());
    for (const auto& pem : pemChain)
        copy.pemChain.append(pem.data());

    if (!privateKeyPEM.isNull())
        copy.privateKeyPEM = CString(privateKeyPEM.data());
    if (!privateKeyPKCS11URI.isNull())
        copy.privateKeyPKCS11URI = CString(privateKeyPKCS11URI.data());

    if (summary) {
        CertificateSummary summaryCopy;
        summaryCopy.subject = summary->subject.isolatedCopy();
        summaryCopy.validFrom = summary->validFrom;
        summaryCopy.validUntil = summary->validUntil;
        summaryCopy.dnsNames.reserveInitialCapacity(summary->dnsNames.size());
        for (const auto& dnsName : summary->dnsNames)
            summaryCopy.dnsNames.append(dnsName.isolatedCopy());
        summaryCopy.ipAddresses.reserveInitialCapacity(summary->ipAddresses.size());
        for (const auto& ipAddress : summary->ipAddresses)
            summaryCopy.ipAddresses.append(ipAddress.isolatedCopy());
        copy.summary = std::move(summaryCopy);
    }

    return copy;
}

CertificateInfo::CertificateInfo() = default;

CertificateInfo::CertificateInfo(const ResourceResponse& response)
    : m_certificate(response.certificate())
    , m_tlsErrors(response.tlsErrors())
{
}

CertificateInfo::CertificateInfo(const ResourceError& resourceError)
    : m_certificate(resourceError.certificate())
    , m_tlsErrors(resourceError.tlsErrors())
{
}

CertificateInfo::CertificateInfo(ZawraCertificateInfo&& certificate, uint32_t tlsErrors)
    : m_certificate(std::move(certificate))
    , m_tlsErrors(tlsErrors)
{
}

CertificateInfo::~CertificateInfo() = default;

CertificateInfo CertificateInfo::isolatedCopy() const
{
    if (isEmpty())
        return { };

    return CertificateInfo(m_certificate.isolatedCopy(), m_tlsErrors);
}

std::optional<CertificateSummary> CertificateInfo::summary() const
{
    if (isEmpty())
        return std::nullopt;

    return m_certificate.summary;
}

} // namespace WebCore

#endif
