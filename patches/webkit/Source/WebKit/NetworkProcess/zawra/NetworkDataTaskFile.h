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

#pragma once

#include "NetworkDataTask.h"
#include "NetworkLoadParameters.h"
#include <WebCore/ResourceError.h>
#include <WebCore/ResourceResponse.h>
#include <wtf/FileSystem.h>
#include <wtf/RunLoop.h>
#include <wtf/Threading.h>
#include <wtf/glib/GRefPtr.h>
#include <wtf/threads/BinarySemaphore.h>
#include <array>
#include <atomic>

namespace WebKit {

class Download;

// Zawra-native replacement for the file:// handling that used to live in
// NetworkDataTaskSoup (libsoup served local files itself). Serves regular
// files and directory listings (via WebKitDirectoryInputStream) with
// single-range Range: support.
//
// Implementation note: file I/O runs on a dedicated worker thread using
// cross-platform z-runtime `zrt_fs_*` C ABI calls (`zrt_fs_stat_path`,
// `zrt_fs_open_read_nofollow`, `zrt_fs_seek`, `zrt_fs_read`, `zrt_fs_close`).
// The former main-loop design used GIO async file operations, whose
// thread-pool thread ("pool-0") calls getrandom(2) - a syscall the Hajr
// seccomp filter kills (SIGSYS) in the sealed network process. WTF::Thread
// worker threads (same mechanism as NetworkDataTaskZNet) are not affected.
// Directory listings still fall back to `g_file_enumerate_children` /
// `WebKitDirectoryInputStream` (and `m_cancellable`) until `zrt_fs_list_dir`
// is added to z-runtime.
class NetworkDataTaskFile final : public NetworkDataTask {
public:
    static Ref<NetworkDataTask> create(NetworkSession& session, NetworkDataTaskClient& client, const NetworkLoadParameters& parameters)
    {
        return adoptRef(*new NetworkDataTaskFile(session, client, parameters));
    }

    ~NetworkDataTaskFile();

    bool isCancelled() const { return m_isCancelled.load(); }
    void setCompleted() { m_state.store(State::Completed); }

private:
    NetworkDataTaskFile(NetworkSession&, NetworkDataTaskClient&, const NetworkLoadParameters&);

    void cancel() override;
    void resume() override;
    void invalidateAndCancel() override;
    State state() const override;

    void setPendingDownloadLocation(const String& filename, SandboxExtension::Handle&&, bool allowOverwrite) override;
    String suggestedFilename() const override;

    void startFetch();
    void beginDownloadOnMainThread();
    void finishWithErrorOnMainThread(WebCore::ResourceError&&);
    void finishSuccessfullyOnMainThread();

    String m_filePath;
    // Retained solely for the directory listing fallback (`g_file_enumerate_children`).
    GRefPtr<GCancellable> m_cancellable;
    WebCore::ResourceResponse m_response;
    std::atomic<State> m_state { State::Suspended };
    std::atomic<bool> m_isCancelled { false };
    PreconnectOnly m_shouldPreconnectOnly { PreconnectOnly::No };
    RefPtr<Thread> m_thread;
    WTF::BinarySemaphore m_policySemaphore;
    std::atomic<WebCore::PolicyAction> m_policyAction { WebCore::PolicyAction::Ignore };
    bool m_allowOverwriteDownload { false };
    bool m_isDownloadStarted { false };
    RefPtr<Download> m_download;
    FileSystem::FileHandle m_downloadDestinationFile;
    std::array<uint8_t, 64 * 1024> m_readBuffer;
};

} // namespace WebKit
