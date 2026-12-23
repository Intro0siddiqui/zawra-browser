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
#include "WebKitDirectoryInputStream.h"
#include <WebCore/HTTPHeaderNames.h>
#include <WebCore/HTTPParsers.h>
#include <WebCore/HTTPStatusCodes.h>
#include <WebCore/MIMETypeRegistry.h>
#include <WebCore/ResourceRequest.h>
#include <WebCore/SharedBuffer.h>
#include <cstdio>
#include <pal/text/TextEncoding.h>
#include <utility>
#include <wtf/glib/GUniquePtr.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringToIntegerConversion.h>

namespace WebKit {
using namespace WebCore;

NetworkDataTaskFile::NetworkDataTaskFile(NetworkSession& session, NetworkDataTaskClient& client, const NetworkLoadParameters& parameters)
    : NetworkDataTask(session, client, parameters.request, parameters.storedCredentialsPolicy, parameters.shouldClearReferrerOnHTTPSToHTTPRedirect, parameters.isMainFrameNavigation, parameters.isInitiatedByDedicatedWorker)
    , m_cancellable(adoptGRef(g_cancellable_new()))
    , m_shouldPreconnectOnly(parameters.shouldPreconnectOnly)
{
    if (parameters.request.url().protocolIsFile())
        m_file = adoptGRef(g_file_new_for_path(parameters.request.url().fileSystemPath().utf8().data()));
}

NetworkDataTaskFile::~NetworkDataTaskFile()
{
    invalidateAndCancel();
}

void NetworkDataTaskFile::cancel()
{
    m_isCancelled.store(true);
    m_state.store(State::Canceling);
    if (m_cancellable)
        g_cancellable_cancel(m_cancellable.get());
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

void NetworkDataTaskFile::startFetch()
{
    if (!m_file) {
        // Non-file, non-HTTP schemes reach this task only for file://
        // routing failures; fail like libsoup did for unsupported schemes.
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Unsupported URL scheme"_s));
        });
        return;
    }

    // NOTE: explicit attribute list (not "*") - wildcard queries make GIO
    // call listxattr(2), which the Hajr seccomp filter kills (SIGSYS) in
    // the sealed network process.
    GUniqueOutPtr<GError> error;
    GRefPtr<GFileInfo> info = adoptGRef(g_file_query_info(m_file.get(), "standard::type,standard::size", G_FILE_QUERY_INFO_NONE, m_cancellable.get(), &error.outPtr()));
    if (!info && error && !g_error_matches(error.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED))
        fprintf(stderr, "[ZAWRA-FILE] g_file_query_info failed for url=%s: %s (code=%d)\n", firstRequest().url().string().utf8().data(), error->message ? error->message : "unknown", error->code);
    bool isDirectory = info && g_file_info_get_file_type(info.get()) == G_FILE_TYPE_DIRECTORY;
    bool isRegularFile = info && g_file_info_get_file_type(info.get()) == G_FILE_TYPE_REGULAR;

    // Reject FIFOs and other special files (devices, sockets) before
    // g_file_read(): opening/reading them can block forever. A null info
    // (e.g. missing file) keeps the existing error path below.
    if (info && !isDirectory && !isRegularFile) {
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Unsupported file type"_s));
        });
        return;
    }

    if (info) {
        m_response.setURL(URL { firstRequest().url() });
        if (isDirectory) {
            m_response.setMimeType("text/html"_s);
            m_response.setExpectedContentLength(-1);
        } else {
            // Extension-based mime type only: querying GIO's content-type
            // attribute triggers listxattr(2) (killed by Hajr seccomp).
            String mimeType = MIMETypeRegistry::mimeTypeForPath(m_response.url().path());
            m_response.setMimeType(std::move(mimeType));
            if (m_response.mimeType().startsWith("text/"_s))
                m_response.setTextEncodingName("UTF-8"_s);
            m_response.setExpectedContentLength(g_file_info_get_size(info.get()));
        }
    }

    GRefPtr<GInputStream> inputStream;
    GUniqueOutPtr<GError> operationError;
    if (isDirectory) {
        GRefPtr<GFileEnumerator> enumerator = adoptGRef(g_file_enumerate_children(m_file.get(), "standard::name,standard::display-name,standard::type,standard::size,time::modified", G_FILE_QUERY_INFO_NONE, m_cancellable.get(), &operationError.outPtr()));
        if (enumerator)
            inputStream = webkitDirectoryInputStreamNew(std::move(enumerator), firstRequest().url().string().utf8());
    } else
        inputStream = adoptGRef(G_INPUT_STREAM(g_file_read(m_file.get(), m_cancellable.get(), &operationError.outPtr())));

    if (operationError) {
        if (!g_error_matches(operationError.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED))
            fprintf(stderr, "[ZAWRA-FILE] %s failed for url=%s: %s (code=%d)\n", isDirectory ? "g_file_enumerate_children" : "g_file_read", firstRequest().url().string().utf8().data(), operationError->message ? operationError->message : "unknown", operationError->code);
        ResourceError resourceError(String::fromLatin1(g_quark_to_string(operationError->domain)), operationError->code, firstRequest().url(), String::fromUTF8(operationError->message));
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, resourceError = std::move(resourceError)]() mutable {
            finishWithErrorOnMainThread(std::move(resourceError));
        });
        return;
    }
    if (!inputStream) {
        fprintf(stderr, "[ZAWRA-FILE] Failed to open input stream without GError for url=%s\n", firstRequest().url().string().utf8().data());
        RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
            finishWithErrorOnMainThread(ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Failed to open input stream"_s));
        });
        return;
    }

    int64_t remainingBytes = -1;
    if (!isDirectory && info) {
        String rangeHeader = firstRequest().httpHeaderField(HTTPHeaderName::Range);
        int64_t fileSize = g_file_info_get_size(info.get());
        int64_t rangeStart = 0;
        int64_t rangeEnd = -1;
        if (!rangeHeader.isEmpty() && fileSize > 0 && parseSingleRange(rangeHeader, fileSize, rangeStart, rangeEnd)) {
            if (rangeStart >= fileSize) {
                m_response.setHTTPStatusCode(416);
                m_response.setHTTPStatusText("Requested Range Not Satisfiable"_s);
                m_response.addHTTPHeaderField(HTTPHeaderName::ContentRange, makeString("bytes */"_s, fileSize));
                m_response.setExpectedContentLength(0);
                remainingBytes = 0;
            } else if (!G_IS_SEEKABLE(inputStream.get())) {
                fprintf(stderr, "[ZAWRA-FILE] Stream is not seekable for Range request url=%s offset=%" G_GINT64_FORMAT "; serving full content\n", firstRequest().url().string().utf8().data(), rangeStart);
            } else {
                GUniqueOutPtr<GError> seekError;
                if (!g_seekable_seek(G_SEEKABLE(inputStream.get()), rangeStart, G_SEEK_SET, m_cancellable.get(), &seekError.outPtr())) {
                    if (seekError && g_error_matches(seekError.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED))
                        return;
                    fprintf(stderr, "[ZAWRA-FILE] g_seekable_seek failed for url=%s offset=%" G_GINT64_FORMAT ": %s (code=%d)\n", firstRequest().url().string().utf8().data(), rangeStart, seekError && seekError->message ? seekError->message : "unknown", seekError ? seekError->code : 0);
                    ResourceError resourceError = seekError
                        ? ResourceError(String::fromLatin1(g_quark_to_string(seekError->domain)), seekError->code, firstRequest().url(), String::fromUTF8(seekError->message))
                        : ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Failed to seek file stream"_s);
                    RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, resourceError = std::move(resourceError)]() mutable {
                        finishWithErrorOnMainThread(std::move(resourceError));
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
        GUniqueOutPtr<GError> readError;
        gssize bytesRead = g_input_stream_read(inputStream.get(), m_readBuffer.data(), m_readBuffer.size(), m_cancellable.get(), &readError.outPtr());
        if (bytesRead < 0) {
            if (readError && g_error_matches(readError.get(), G_IO_ERROR, G_IO_ERROR_CANCELLED))
                return;
            fprintf(stderr, "[ZAWRA-FILE] g_input_stream_read failed for url=%s: %s (code=%d)\n", firstRequest().url().string().utf8().data(), readError && readError->message ? readError->message : "unknown", readError ? readError->code : 0);
            ResourceError resourceError = readError
                ? ResourceError(String::fromLatin1(g_quark_to_string(readError->domain)), readError->code, firstRequest().url(), String::fromUTF8(readError->message))
                : ResourceError("WebKitNetworkError"_s, 0, firstRequest().url(), "Failed to read file stream"_s);
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }, resourceError = std::move(resourceError)]() mutable {
                finishWithErrorOnMainThread(std::move(resourceError));
            });
            return;
        }
        if (!bytesRead) {
            RunLoop::mainSingleton().dispatch([this, protectedThis = Ref { *this }] {
                finishSuccessfullyOnMainThread();
            });
            return;
        }

        if (remainingBytes > 0) {
            bytesRead = std::min<gssize>(bytesRead, static_cast<gssize>(remainingBytes));
            remainingBytes -= bytesRead;
        }

        std::span<const uint8_t> chunk(m_readBuffer.data(), static_cast<size_t>(bytesRead));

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
