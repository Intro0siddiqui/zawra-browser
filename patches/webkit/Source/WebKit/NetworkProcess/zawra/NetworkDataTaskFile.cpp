/*
 * Copyright (C) 2026 Zawra Project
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
#include "zawra/NetworkDataTaskFile.h"

#include "AuthenticationManager.h"
#include "Download.h"
#include "NetworkProcess.h"
#include "WebErrors.h"
#include "z_runtime.h"
#include <WebCore/HTTPHeaderNames.h>
#include <WebCore/HTTPParsers.h>
#include <WebCore/HTTPStatusCodes.h>
#include <WebCore/MIMETypeRegistry.h>
#include <WebCore/ResourceRequest.h>
#include <WebCore/SharedBuffer.h>
#include <algorithm>
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <pal/text/TextEncoding.h>
#include <string>
#include <string_view>
#include <utility>
#include <vector>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringToIntegerConversion.h>

namespace WebKit {
using namespace WebCore;

NetworkDataTaskFile::NetworkDataTaskFile(NetworkSession& session, NetworkDataTaskClient& client, const NetworkLoadParameters& parameters)
    : NetworkDataTask(session, client, parameters.request, parameters.storedCredentialsPolicy, parameters.shouldClearReferrerOnHTTPSToHTTPRedirect, parameters.isMainFrameNavigation, parameters.isInitiatedByDedicatedWorker)
    , m_shouldPreconnectOnly(parameters.shouldPreconnectOnly)
{
    if (parameters.request.url().protocolIsFile())
        m_filePath = parameters.request.url().fileSystemPath();
}

NetworkDataTaskFile::~NetworkDataTaskFile()
{
    invalidateAndCancel();
}

void NetworkDataTaskFile::cancel()
{
    m_isCancelled.store(true);
    m_state.store(State::Canceling);
    m_policySemaphore.signal();
    if (m_thread) {
        if (m_thread.get() != &Thread::currentSingleton())
            m_thread->waitForCompletion();
        m_thread = nullptr;
    }
    m_state.store(State::Completed);
}

void NetworkDataTaskFile::invalidateAndCancel()
{
    cancel();
}

NetworkDataTask::State NetworkDataTaskFile::state() const
{
    return m_state.load();
}

void NetworkDataTaskFile::setPendingDownloadLocation(const String& filename, SandboxExtension::Handle&& sandboxExtensionHandle, bool allowOverwrite)
{
    NetworkDataTask::setPendingDownloadLocation(filename, std::move(sandboxExtensionHandle), allowOverwrite);
    m_allowOverwriteDownload = allowOverwrite;
}

String NetworkDataTaskFile::suggestedFilename() const
{
    if (!m_suggestedFilename.isEmpty())
        return m_suggestedFilename;

    String suggestedFilename = m_response.suggestedFilename();
    if (!suggestedFilename.isEmpty())
        return suggestedFilename;

    return PAL::decodeURLEscapeSequences(m_response.url().lastPathComponent());
}

void NetworkDataTaskFile::resume()
{
    if (m_state.load() != State::Suspended)
        return;

    if (m_shouldPreconnectOnly == PreconnectOnly::Yes) {
        m_state.store(State::Completed);
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            if (m_isCancelled.load())
                return;
            if (RefPtr client = this->client())
                client->didCompleteWithError(ResourceError());
        });
        return;
    }

    m_state.store(State::Running);
    m_thread = Thread::create("ZawraFile"_s, [this, protectedThis = Ref { *this }] {
        startFetch();
    });
}

static bool parseSingleRange(const String& rangeHeader, int64_t fileSize, int64_t& rangeStart, int64_t& rangeEnd)
{
    // Single-range only: "bytes=<start>-<end>", "bytes=<start>-", "bytes=-<suffix-length>".
    if (!rangeHeader.startsWith("bytes="_s))
        return false;
    auto spec = rangeHeader.substring(6);
    if (spec.contains(','))
        return false;
    auto dashPosition = spec.find('-');
    if (dashPosition == notFound)
        return false;
    auto startString = spec.left(dashPosition);
    auto endString = spec.substring(dashPosition + 1);
    if (startString.isEmpty()) {
        auto suffixLength = parseInteger<int64_t>(endString);
        if (!suffixLength || *suffixLength <= 0)
            return false;
        rangeStart = std::max<int64_t>(0, fileSize - *suffixLength);
        rangeEnd = fileSize - 1;
        return true;
    }
    auto start = parseInteger<int64_t>(startString);
    if (!start)
        return false;
    rangeStart = *start;
    if (endString.isEmpty()) {
        rangeEnd = fileSize - 1;
        return true;
    }
    auto end = parseInteger<int64_t>(endString);
    if (!end)
        return false;
    rangeEnd = std::min<int64_t>(*end, fileSize - 1);
    return rangeEnd >= rangeStart;
}

static void appendHtmlEscaped(std::string& out, std::string_view text)
{
    for (unsigned char ch : text) {
        switch (ch) {
        case '&':
            out.append("&amp;");
            break;
        case '<':
            out.append("&lt;");
            break;
        case '>':
            out.append("&gt;");
            break;
        case '"':
            out.append("&quot;");
            break;
        case '\'':
            out.append("&#39;");
            break;
        default:
            out.push_back(static_cast<char>(ch));
            break;
        }
    }
}

static void appendUrlPathSegmentEncoded(std::string& out, std::string_view text)
{
    static constexpr char hexDigits[] = "0123456789ABCDEF";
    for (unsigned char ch : text) {
        bool isUnreserved = (ch >= 'A' && ch <= 'Z')
            || (ch >= 'a' && ch <= 'z')
            || (ch >= '0' && ch <= '9')
            || ch == '-' || ch == '.' || ch == '_' || ch == '~';
        if (isUnreserved) {
            out.push_back(static_cast<char>(ch));
        } else {
            out.push_back('%');
            out.push_back(hexDigits[(ch >> 4) & 0x0F]);
            out.push_back(hexDigits[ch & 0x0F]);
        }
    }
}

struct DirectoryListingEntry {
    std::string name;
    bool isDir { false };
    bool isSymlink { false };
};

struct DirectoryListingContext {
    NetworkDataTaskFile* task { nullptr };
    std::vector<DirectoryListingEntry> entries;
};

static int32_t onDirectoryEntry(void* rawCtx, const char* namePtr, size_t nameLen, uint8_t isDir, uint8_t isSymlink)
{
    auto* ctx = static_cast<DirectoryListingContext*>(rawCtx);
    if (!ctx || !ctx->task || ctx->task->isCancelled())
        return 1;
    if (!namePtr || nameLen == 0)
        return 0;
    ctx->entries.push_back({ std::string(namePtr, nameLen), isDir != 0, isSymlink != 0 });
    return 0;
}

static std::string buildDirectoryListingHtml(std::string_view pathUtf8, std::vector<DirectoryListingEntry>& entries)
{
    std::sort(entries.begin(), entries.end(), [](const DirectoryListingEntry& a, const DirectoryListingEntry& b) {
        if (a.isDir != b.isDir)
            return a.isDir;
        return a.name < b.name;
    });

    std::string html;
    html.reserve(256 + entries.size() * 64);
    html.append("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Index of ");
    appendHtmlEscaped(html, pathUtf8);
    html.append("</title></head><body><h1>Index of ");
    appendHtmlEscaped(html, pathUtf8);
    html.append("</h1><ul>");
    if (pathUtf8 != "/")
        html.append("<li><a href=\"../\">../</a></li>");
    for (const auto& entry : entries) {
        html.append("<li><a href=\"");
        appendUrlPathSegmentEncoded(html, entry.name);
        if (entry.isDir)
            html.push_back('/');
        html.append("\">");
        appendHtmlEscaped(html, entry.name);
        if (entry.isDir)
            html.push_back('/');
        else if (entry.isSymlink)
            html.push_back('@');
        html.append("</a></li>");
    }
    html.append("</ul></body></html>");
    return html;
}

void NetworkDataTaskFile::startFetch()
{
    if (m_filePath.isEmpty()) {
        // Non-file, non-HTTP schemes reach this task only for file://
        // routing failures; fail like libsoup did for unsupported schemes.
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Unsupported URL scheme"_s));
        });
        return;
    }

    auto pathUtf8 = m_filePath.utf8();
    ZrtFileStat statInfo {};
    int32_t statStatus = zrt_fs_stat_path(pathUtf8.data(), pathUtf8.length(), &statInfo);
    if (statStatus != ZRT_OK) {
        if (!m_isCancelled.load())
            fprintf(stderr, "[ZAWRA-FILE] zrt_fs_stat_path failed for url=%s: status=%d\n", firstRequest().url().string().utf8().data(), statStatus);
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, statStatus] {
            finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, statStatus, firstRequest().url(), "Failed to stat file"_s));
        });
        return;
    }

    bool isDirectory = statInfo.is_dir != 0;
    bool isRegularFile = statInfo.is_regular != 0;

    // Reject FIFOs, symlinks, and other special files (devices, sockets) before
    // opening: opening/reading special files can block forever.
    if (!isDirectory && !isRegularFile) {
        fprintf(stderr, "[ZAWRA-FILE] Unsupported file type for url=%s (is_symlink=%u)\n", firstRequest().url().string().utf8().data(), statInfo.is_symlink);
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Unsupported file type"_s));
        });
        return;
    }

    int64_t fileSize = static_cast<int64_t>(statInfo.size);
    m_response.setURL(URL { firstRequest().url() });
    if (isDirectory) {
        m_response.setMimeType("text/html"_s);
        m_response.setTextEncodingName("UTF-8"_s);
        m_response.setExpectedContentLength(-1);
    } else {
        // Extension-based mime type only: querying GIO's content-type
        // attribute triggers listxattr(2) (killed by Hajr seccomp).
        String mimeType = MIMETypeRegistry::mimeTypeForPath(m_response.url().path());
        m_response.setMimeType(std::move(mimeType));
        if (m_response.mimeType().startsWith("text/"_s))
            m_response.setTextEncodingName("UTF-8"_s);
        m_response.setExpectedContentLength(fileSize);
    }

    struct ZrtFileGuard {
        ZrtFile* file { nullptr };
        ~ZrtFileGuard()
        {
            if (file)
                zrt_fs_close(file);
        }
    };
    ZrtFileGuard fileGuard;
    std::string directoryHtml;
    size_t directoryOffset = 0;

    if (isDirectory) {
        DirectoryListingContext listCtx;
        listCtx.task = this;
        int32_t listStatus = zrt_fs_list_dir(pathUtf8.data(), pathUtf8.length(), onDirectoryEntry, &listCtx);
        if (listStatus != ZRT_OK) {
            if (!m_isCancelled.load())
                fprintf(stderr, "[ZAWRA-FILE] zrt_fs_list_dir failed for url=%s: status=%d\n", firstRequest().url().string().utf8().data(), listStatus);
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, listStatus] {
                finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, listStatus, firstRequest().url(), "Failed to list directory"_s));
            });
            return;
        }
        if (m_isCancelled.load())
            return;
        directoryHtml = buildDirectoryListingHtml(std::string_view(pathUtf8.data(), pathUtf8.length()), listCtx.entries);
        m_response.setExpectedContentLength(static_cast<int64_t>(directoryHtml.size()));
    } else {
        int32_t openStatus = zrt_fs_open_read_nofollow(pathUtf8.data(), pathUtf8.length(), &fileGuard.file);
        if (openStatus != ZRT_OK || !fileGuard.file) {
            if (!m_isCancelled.load())
                fprintf(stderr, "[ZAWRA-FILE] zrt_fs_open_read_nofollow failed for url=%s: status=%d\n", firstRequest().url().string().utf8().data(), openStatus);
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, openStatus] {
                finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, openStatus, firstRequest().url(), "Failed to open file"_s));
            });
            return;
        }
    }

    int64_t remainingBytes = -1;
    if (!isDirectory) {
        String rangeHeader = firstRequest().httpHeaderField(HTTPHeaderName::Range);
        int64_t rangeStart = 0;
        int64_t rangeEnd = -1;
        if (!rangeHeader.isEmpty() && fileSize > 0 && parseSingleRange(rangeHeader, fileSize, rangeStart, rangeEnd)) {
            if (rangeStart >= fileSize) {
                m_response.setHTTPStatusCode(416);
                m_response.setHTTPStatusText("Requested Range Not Satisfiable"_s);
                m_response.addHTTPHeaderField(HTTPHeaderName::ContentRange, makeString("bytes */"_s, fileSize));
                m_response.setExpectedContentLength(0);
                remainingBytes = 0;
            } else {
                uint64_t seekPos = 0;
                int32_t seekStatus = zrt_fs_seek(fileGuard.file, rangeStart, &seekPos);
                if (seekStatus != ZRT_OK) {
                    if (m_isCancelled.load())
                        return;
                    fprintf(stderr, "[ZAWRA-FILE] zrt_fs_seek failed for url=%s offset=%" PRId64 ": status=%d\n", firstRequest().url().string().utf8().data(), rangeStart, seekStatus);
                    RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, seekStatus] {
                        finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, seekStatus, firstRequest().url(), "Failed to seek file stream"_s));
                    });
                    return;
                }
                remainingBytes = rangeEnd - rangeStart + 1;
                m_response.setHTTPStatusCode(206);
                m_response.setHTTPStatusText("Partial Content"_s);
                m_response.addHTTPHeaderField(HTTPHeaderName::ContentRange, makeString("bytes "_s, rangeStart, "-"_s, rangeEnd, "/"_s, fileSize));
                m_response.setExpectedContentLength(remainingBytes);
            }
        }
    }

    // Dispatch the response to the main thread and wait for the policy decision.
    m_policyAction.store(WebCore::PolicyAction::Ignore);
    RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, response = ResourceResponse(m_response)]() mutable {
        if (m_isCancelled.load()) {
            m_policySemaphore.signal();
            return;
        }
        didReceiveResponse(std::move(response), NegotiatedLegacyTLS::No, PrivateRelayed::No, std::nullopt, [this](WebCore::PolicyAction action) {
            m_policyAction.store(action);
            if (action == WebCore::PolicyAction::Download)
                beginDownloadOnMainThread();
            m_policySemaphore.signal();
        });
    });
    m_policySemaphore.wait();

    if (m_isCancelled.load() || m_state.load() == State::Canceling)
        return;

    WebCore::PolicyAction policy = m_policyAction.load();
    if (policy == WebCore::PolicyAction::Ignore)
        return;
    if (policy == WebCore::PolicyAction::Download && !m_isDownloadStarted) {
        // beginDownloadOnMainThread() failed to open the destination.
        return;
    }

    if (remainingBytes == 0) {
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            finishSuccessfullyOnMainThread();
        });
        return;
    }

    while (!m_isCancelled.load()) {
        size_t bytesRead = 0;
        if (isDirectory) {
            if (directoryOffset >= directoryHtml.size()) {
                bytesRead = 0;
            } else {
                size_t toCopy = std::min(m_readBuffer.size(), directoryHtml.size() - directoryOffset);
                std::memcpy(m_readBuffer.data(), directoryHtml.data() + directoryOffset, toCopy);
                directoryOffset += toCopy;
                bytesRead = toCopy;
            }
        } else {
            int32_t readStatus = zrt_fs_read(fileGuard.file, m_readBuffer.data(), m_readBuffer.size(), &bytesRead);
            if (readStatus != ZRT_OK) {
                if (m_isCancelled.load())
                    return;
                fprintf(stderr, "[ZAWRA-FILE] zrt_fs_read failed for url=%s: status=%d\n", firstRequest().url().string().utf8().data(), readStatus);
                RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, readStatus] {
                    finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, readStatus, firstRequest().url(), "Failed to read file stream"_s));
                });
                return;
            }
        }

        if (!bytesRead) {
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
                finishSuccessfullyOnMainThread();
            });
            return;
        }

        if (remainingBytes > 0) {
            bytesRead = std::min<size_t>(bytesRead, static_cast<size_t>(remainingBytes));
            remainingBytes -= static_cast<int64_t>(bytesRead);
        }

        std::span<const uint8_t> chunk(m_readBuffer.data(), bytesRead);

        if (m_isDownloadStarted) {
            if (!m_downloadDestinationFile.write(chunk)) {
                RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
                    if (m_download)
                        m_download->didFail(downloadDestinationError(m_response, "Cannot write destination file."_s), { });
                    m_downloadDestinationFile = { };
                    m_state.store(State::Completed);
                });
                return;
            }
            uint64_t written = static_cast<uint64_t>(bytesRead);
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, written] {
                if (m_download)
                    m_download->didReceiveData(written, 0, 0);
            });
        } else {
            auto data = SharedBuffer::create(chunk);
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, data = std::move(data)]() mutable {
                if (m_isCancelled.load())
                    return;
                if (RefPtr client = this->client())
                    client->didReceiveData(data.get());
            });
        }

        if (remainingBytes == 0) {
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
                finishSuccessfullyOnMainThread();
            });
            return;
        }
    }
}

void NetworkDataTaskFile::beginDownloadOnMainThread()
{
    ASSERT(isDownload());

    if (m_response.httpStatusCode() >= httpStatus400BadRequest) {
        if (RefPtr client = this->client())
            client->didCompleteWithError(downloadNetworkError(m_response.url(), m_response.httpStatusText()));
        m_state.store(State::Completed);
        return;
    }

    m_downloadDestinationFile = FileSystem::openFile(m_pendingDownloadLocation, FileSystem::FileOpenMode::Truncate, FileSystem::FileAccessPermission::All, { }, !m_allowOverwriteDownload);
    if (!m_downloadDestinationFile) {
        if (RefPtr client = this->client())
            client->didCompleteWithError(downloadDestinationError(m_response, "Cannot write destination file."_s));
        m_state.store(State::Completed);
        return;
    }

    auto& downloadManager = m_session->networkProcess().downloadManager();
    Ref download = Download::create(downloadManager, *m_pendingDownloadID, *this, *m_session, suggestedFilename());
    downloadManager.dataTaskBecameDownloadTask(*m_pendingDownloadID, download.copyRef());
    download->didCreateDestination(m_pendingDownloadLocation);
    m_download = download.ptr();
    m_isDownloadStarted = true;
}

void NetworkDataTaskFile::finishWithErrorOnMainThread(ResourceError&& error)
{
    if (m_isDownloadStarted) {
        if (m_download)
            m_download->didFail(std::move(error), { });
        m_downloadDestinationFile = { };
        m_state.store(State::Completed);
        return;
    }
    if (m_state.load() == State::Completed)
        return;
    m_state.store(State::Completed);
    if (RefPtr client = this->client())
        client->didCompleteWithError(std::move(error));
}

void NetworkDataTaskFile::finishSuccessfullyOnMainThread()
{
    if (m_state.load() == State::Completed)
        return;
    m_state.store(State::Completed);

    if (m_isDownloadStarted) {
        m_downloadDestinationFile = { };
        if (m_download)
            m_download->didFinish();
        return;
    }

    if (RefPtr client = this->client())
        client->didCompleteWithError(ResourceError());
}

} // namespace WebKit
