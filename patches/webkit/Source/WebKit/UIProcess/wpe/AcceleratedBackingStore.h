/*
 * Copyright (C) 2023 Igalia S.L.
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
 * THIS SOFTWARE IS PROVIDED BY APPLE COMPUTER, INC. ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE COMPUTER, INC. OR
 * CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 * EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 * PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 * PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
 * OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#pragma once

#if ENABLE(WPE_PLATFORM) || USE(COORDINATED_GRAPHICS)
#include "FenceMonitor.h"
#include "MessageReceiver.h"
#include "RendererBufferDescription.h"
#include "RendererBufferIdentifier.h"
#include <WebCore/DMABufBufferAttributes.h>
#include <WebCore/IntRect.h>
#include <WebCore/IntSize.h>
#include <WebCore/ShareableBitmap.h>
#include <wtf/HashMap.h>
#include <wtf/RefCounted.h>
#include <wtf/TZoneMalloc.h>
#if ENABLE(WPE_PLATFORM)
#include <wtf/glib/GRefPtr.h>
#endif
#include <wtf/WorkQueue.h>
#include <wtf/unix/UnixFileDescriptor.h>
#include <atomic>
#include <memory>

#if ENABLE(WPE_PLATFORM)
typedef struct _WPEBuffer WPEBuffer;
typedef struct _WPEView WPEView;
#endif

#if ENABLE(WPE_PLATFORM) && OS(ANDROID)
typedef struct AHardwareBuffer AHardwareBuffer;
#endif

namespace WebCore {
class ShareableBitmapHandle;
}

namespace WTF {
class UnixFileDescriptor;
}

namespace WebKit {

class ViewSnapshot;
class WebPageProxy;
class WebProcessProxy;

class AcceleratedBackingStore final : public IPC::MessageReceiver, public RefCounted<AcceleratedBackingStore> {
    WTF_MAKE_TZONE_ALLOCATED(AcceleratedBackingStore);
    WTF_MAKE_NONCOPYABLE(AcceleratedBackingStore);
public:
    using Rects = Vector<WebCore::IntRect, 1>;

    static Ref<AcceleratedBackingStore> create(WebPageProxy&);
#if ENABLE(WPE_PLATFORM)
    static Ref<AcceleratedBackingStore> create(WebPageProxy&, WPEView*);
#endif
    ~AcceleratedBackingStore();

    void ref() const final { RefCounted::ref(); }
    void deref() const final { RefCounted::deref(); }

    void updateSurfaceID(uint64_t, WebProcessProxy* targetProcess = nullptr);

    Expected<Ref<ViewSnapshot>, String> takeSnapshot(std::optional<WebCore::IntRect>&&);

    RendererBufferDescription bufferDescription() const;

private:
    explicit AcceleratedBackingStore(WebPageProxy&);
#if ENABLE(WPE_PLATFORM)
    AcceleratedBackingStore(WebPageProxy&, WPEView*);
#endif

    // IPC::MessageReceiver.
    void didReceiveMessage(IPC::Connection&, IPC::Decoder&) override;

    void didCreateDMABufBuffer(RendererBufferIdentifier, WebCore::DMABufBufferAttributes&&, RendererBufferFormat::Usage);
    void didCreateSHMBuffer(RendererBufferIdentifier, WebCore::ShareableBitmapHandle&&);
#if ENABLE(WPE_PLATFORM) && OS(ANDROID)
    void didCreateAndroidBuffer(RendererBufferIdentifier, RefPtr<AHardwareBuffer>&&);
#endif
    void didChangeBufferConfiguration(uint32_t bufferCount);
    void didDestroyBuffer(RendererBufferIdentifier);
    void frame(RendererBufferIdentifier, Rects&&, WTF::UnixFileDescriptor&&);
    void deliverVideoDMABufFrame(WebCore::DMABufBufferAttributes&&, uint32_t colorModel, uint32_t colorRange, float destX, float destY, float destW, float destH);
    void frameDone();
    void renderPendingBuffer();
#if ENABLE(WPE_PLATFORM)
    void bufferRendered();
    void bufferReleased(WPEBuffer*);
    void toplevelChanged();
    void notifyBufferConfigurationIfNeeded();
#endif

    bool hasZawraFrameSink() const;
    bool deliverZawraFrame(RendererBufferIdentifier);
    void releaseZawraBuffer(RendererBufferIdentifier);

    struct ZawraBuffer {
        enum class Type : uint8_t {
            DMABuf,
            SHM,
        };
        Type type { Type::SHM };
        uint32_t width { 0 };
        uint32_t height { 0 };
        uint32_t stride { 0 };
        uint32_t format { 0 };
        uint64_t modifier { 0 };
        uint32_t planeCount { 0 };
        std::array<WTF::UnixFileDescriptor, 4> dmabufFDs;
        std::array<uint32_t, 4> offsets { 0, 0, 0, 0 };
        std::array<uint32_t, 4> strides { 0, 0, 0, 0 };
        RefPtr<WebCore::ShareableBitmap> shmBitmap;
    };

    WeakPtr<WebPageProxy> m_webPage;
#if ENABLE(WPE_PLATFORM)
    GRefPtr<WPEView> m_wpeView;
#endif
    FenceMonitor m_fenceMonitor;
    uint64_t m_surfaceID { 0 };
    WeakPtr<WebProcessProxy> m_legacyMainFrameProcess;
#if ENABLE(WPE_PLATFORM)
    GRefPtr<WPEBuffer> m_pendingBuffer;
    GRefPtr<WPEBuffer> m_committedBuffer;
#endif
    Rects m_pendingDamageRects;
#if ENABLE(WPE_PLATFORM)
    HashMap<RendererBufferIdentifier, GRefPtr<WPEBuffer>> m_buffers;
    HashMap<WPEBuffer*, RendererBufferIdentifier> m_bufferIDs;
#endif
    std::optional<RendererBufferIdentifier> m_pendingZawraBufferID;
    std::optional<RendererBufferIdentifier> m_committedZawraBufferID;
    HashMap<RendererBufferIdentifier, ZawraBuffer> m_zawraBuffers;
    std::optional<unsigned> m_targetBufferCount;
    uint64_t m_surfaceGeneration { 0 };
    RefPtr<WorkQueue> m_zawraFenceQueue;
    std::shared_ptr<std::atomic<AcceleratedBackingStore*>> m_aliveSelf;
};

} // namespace WebKit

#endif // ENABLE(WPE_PLATFORM) || USE(COORDINATED_GRAPHICS)
