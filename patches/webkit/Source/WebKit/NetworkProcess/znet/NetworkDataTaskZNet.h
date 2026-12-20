#pragma once

#include "NetworkDataTask.h"
#include "NetworkLoadParameters.h"
#include <WebCore/Credential.h>
#include <WebCore/ResourceResponse.h>
#include <WebCore/ZawraNetworkProxySettings.h>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <wtf/FileSystem.h>
#include <wtf/HashMap.h>
#include <wtf/RunLoop.h>
#include <wtf/Threading.h>
#include <wtf/text/StringHash.h>

namespace WebKit {

struct StreamContext;

void applyZNetSessionProxySettings(uint64_t sessionId, const WebCore::ZawraNetworkProxySettings& settings);
class Download;

class NetworkDataTaskZNet final : public NetworkDataTask {
public:
    static Ref<NetworkDataTask> create(NetworkSession& session, NetworkDataTaskClient& client, const NetworkLoadParameters& parameters)
    {
        return adoptRef(*new NetworkDataTaskZNet(session, client, parameters));
    }

    ~NetworkDataTaskZNet();

    bool isCancelled() const { return m_isCancelled.load(); }
    void setCompleted() { m_state.store(State::Completed); }

private:
    NetworkDataTaskZNet(NetworkSession&, NetworkDataTaskClient&, const NetworkLoadParameters&);

    void cancel() override;
    void resume() override;
    void invalidateAndCancel() override;
    NetworkDataTask::State state() const override;

    void setPendingDownloadLocation(const String& filename, SandboxExtension::Handle&&, bool allowOverwrite) override;
    String suggestedFilename() const override;

    void startFetch(uint64_t sessionId);
    void completePolicyDecision(const std::shared_ptr<StreamContext>&, WebCore::PolicyAction);
    bool beginDownloadOnMainThread();
    void finishDownloadOnMainThread();
    void finishDownloadWithErrorOnMainThread(WebCore::ResourceError&&);

    bool handleAuthenticationChallenge(std::shared_ptr<StreamContext> context, const WebCore::ResourceResponse& response, bool isProxy);
    void applyCredentialAndRetry(std::shared_ptr<StreamContext> context, const WebCore::Credential& credential, const String& scheme, const HashMap<String, String, ASCIICaseInsensitiveHash>& challengeParameters, bool isProxy);

    std::atomic<State> m_state { State::Suspended };
    RefPtr<Thread> m_thread;
    std::atomic<bool> m_isCancelled { false };
    PreconnectOnly m_shouldPreconnectOnly { PreconnectOnly::No };
    std::mutex m_streamContextMutex;
    mutable std::mutex m_responseMutex;
    mutable std::mutex m_firstRequestMutex;
    mutable std::mutex m_downloadFileMutex;
    std::shared_ptr<StreamContext> m_streamContext;
    WebCore::Credential m_initialCredential;
    int m_authAttemptCount { 0 };
    bool m_hasCrossedOrigin { false };

    // Download state. m_response is written by the fetch thread before the
    // response is dispatched and read on the main thread (suggestedFilename /
    // download conversion), mirroring NetworkDataTaskFile.
    WebCore::ResourceResponse m_response;
    bool m_allowOverwriteDownload { false };
    bool m_isDownloadStarted { false };
    RefPtr<Download> m_download;
    FileSystem::FileHandle m_downloadDestinationFile;
};

} // namespace WebKit
