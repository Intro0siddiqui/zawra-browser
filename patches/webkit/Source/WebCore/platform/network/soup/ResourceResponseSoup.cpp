/*
 * Copyright (C) 2009 Gustavo Noronha Silva
 * Copyright (C) 2009 Collabora Ltd.
 *
 * This library is free software; you can redistribute it and/or
 * modify it under the terms of the GNU Lesser General Public
 * License as published by the Free Software Foundation; either
 * version 2 of the License, or (at your option) any later version.
 *
 * This library is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
 * Lesser General Public License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public License
 * along with this library; see the file COPYING.LIB.  If not, write to
 * the Free Software Foundation, Inc., 51 Franklin Street, Fifth Floor,
 * Boston, MA 02110-1301, USA.
 */

#include "config.h"

#if USE(SOUP)

#include "ResourceResponse.h"

#include "HTTPHeaderNames.h"
#include <wtf/text/StringBuilder.h>
#include <unicode/uset.h>

// Zawra-native ResourceResponse platform helpers. Responses are now built
// directly from transport status/headers (z-net, file task, custom schemes)
// instead of from a libsoup SoupMessage.

namespace WebCore {

void ResourceResponse::updateFromHeaders(const HTTPHeaderMap& headers)
{
    for (auto& field : headers)
        addHTTPHeaderField(field.key, field.value);
}

void ResourceResponse::copyToHeaders(HTTPHeaderMap& headers) const
{
    for (auto& field : httpHeaderFields())
        headers.set(field.key, field.value);
}

CertificateInfo ResourceResponse::platformCertificateInfo(std::span<const std::byte>) const
{
    return CertificateInfo(m_certificate.isolatedCopy(), m_tlsErrors);
}

static String sanitizeFilename(const String& filename)
{
    if (filename.isEmpty())
        return filename;

    // Trim leading/trailing whitespaces, path separators and dots
    auto result = filename.trim([](char16_t character) -> bool {
        return deprecatedIsSpaceOrNewline(character) || character == '/' || character == '\\' || character == '.';
    });

    if (result.isEmpty())
        return result;

    // Replace control, formatting and dangerous characters in filenames.
    static USet* illegalCharacterSet = nullptr;
    if (!illegalCharacterSet) {
        UErrorCode errorCode = U_ZERO_ERROR;
        String illegalCharacters = "[[\"~*/:<>?\\\\|][:Cc:][:Cf:]]"_s;
        illegalCharacterSet = uset_openPattern(StringView(illegalCharacters).upconvertedCharacters(), illegalCharacters.length(), &errorCode);
        ASSERT(U_SUCCESS(errorCode));
    }

    HashSet<uint16_t> illegalCharactersInFilename;
    for (unsigned i = 0; i < result.length(); ++i) {
        auto character = result[i];
        if (uset_contains(illegalCharacterSet, character))
            illegalCharactersInFilename.add(character);
    }
    for (auto character : illegalCharactersInFilename)
        result = makeStringByReplacingAll(result, character, '_');

    return result;
}

String ResourceResponse::platformSuggestedFilename() const
{
    String contentDisposition(httpHeaderField(HTTPHeaderName::ContentDisposition));
    if (contentDisposition.isEmpty())
        return { };

    if (contentDisposition.is8Bit())
        contentDisposition = String::fromUTF8WithLatin1Fallback(contentDisposition.span8());

    // Minimal RFC 6266 disposition-parameter parser (replaces
    // soup_message_headers_get_content_disposition): find the filename
    // parameter (case-insensitive) and decode its quoted or token value.
    String filename;
    auto lower = contentDisposition.convertToASCIILowercase();
    auto searchFrom = 0;
    while (true) {
        auto position = lower.find("filename="_s, searchFrom);
        if (position == notFound)
            break;
        // Parameter boundary: start of value or ';' before the parameter name.
        if (position > 0 && lower[position - 1] != ';' && lower[position - 1] != ' ') {
            searchFrom = position + 1;
            continue;
        }
        auto valueStart = position + 9; // strlen("filename=")
        if (valueStart < contentDisposition.length() && contentDisposition[valueStart] == '"') {
            StringBuilder builder;
            for (auto i = valueStart + 1; i < contentDisposition.length(); ++i) {
                auto character = contentDisposition[i];
                if (character == '\\' && i + 1 < contentDisposition.length())
                    builder.append(contentDisposition[++i]);
                else if (character == '"')
                    break;
                else
                    builder.append(character);
            }
            filename = builder.toString();
        } else {
            auto end = contentDisposition.find(';', valueStart);
            filename = contentDisposition.substring(valueStart, end == notFound ? contentDisposition.length() - valueStart : end - valueStart).trim(isASCIIWhitespace<char16_t>);
        }
        break;
    }
    return sanitizeFilename(filename);
}

} // namespace WebCore

#endif
