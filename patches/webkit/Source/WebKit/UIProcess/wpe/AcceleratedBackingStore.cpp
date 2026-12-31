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

#include "config.h"
#include "AcceleratedBackingStore.h"

#if ENABLE(WPE_PLATFORM) || USE(COORDINATED_GRAPHICS)
#include "AcceleratedBackingStoreMessages.h"
#include "AcceleratedSurfaceMessages.h"
#include "PageClient.h"
#include "ViewSnapshotStore.h"
#include "WebPageProxy.h"
#include "WebProcessProxy.h"
#include <WebCore/ShareableBitmap.h>
#include <wtf/RunLoop.h>
#include <wtf/TZoneMallocInlines.h>
#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#if ENABLE(WPE_PLATFORM)
#include <wpe/wpe-platform.h>
#include <wtf/glib/GUniquePtr.h>
#endif

#if OS(ANDROID)
#include <drm/drm_fourcc.h>
#elif USE(LIBDRM)
#include <drm_fourcc.h>
#elif OS(LINUX)
#include <drm/drm_fourcc.h>
#endif

#ifndef DRM_FORMAT_ARGB8888
#define DRM_FORMAT_ARGB8888 0x34325241
#endif

#if ENABLE(WPE_PLATFORM)
WTF_IGNORE_WARNINGS_IN_THIRD_PARTY_CODE_BEGIN
#include <skia/core/SkColorSpace.h>
#include <skia/core/SkPixmap.h>
#include <skia/core/SkStream.h>
#include <skia/encode/SkPngEncoder.h>
WTF_IGNORE_WARNINGS_IN_THIRD_PARTY_CODE_END
#endif

namespace WebKit {

WTF_MAKE_TZONE_ALLOCATED_IMPL(AcceleratedBackingStore);

Ref<AcceleratedBackingStore> AcceleratedBackingStore::create(WebPageProxy& webPage)
{
    return adoptRef(*new AcceleratedBackingStore(webPage));
}

#if ENABLE(WPE_PLATFORM)
Ref<AcceleratedBackingStore> AcceleratedBackingStore::create(WebPageProxy& webPage, WPEView* view)
{
    return adoptRef(*new AcceleratedBackingStore(webPage, view));
}
#endif

AcceleratedBackingStore::AcceleratedBackingStore(WebPageProxy& webPage)
    : m_webPage(webPage)
    , m_fenceMonitor([this] {
        if (!m_webPage)
            return;
#if ENABLE(WPE_PLATFORM)
        if (m_pendingBuffer || m_pendingZawraBufferID)
            renderPendingBuffer();
#else
        if (m_pendingZawraBufferID)
            renderPendingBuffer();
#endif
    })
    , m_legacyMainFrameProcess(webPage.legacyMainFrameProcess())
    , m_aliveSelf(std::make_shared<std::atomic<AcceleratedBackingStore*>>(this))
{
}

#if ENABLE(WPE_PLATFORM)
AcceleratedBackingStore::AcceleratedBackingStore(WebPageProxy& webPage, WPEView* view)
    : m_webPage(webPage)
    , m_wpeView(view)
    , m_fenceMonitor([this] {
        if (m_webPage && (m_pendingBuffer || m_pendingZawraBufferID))
            renderPendingBuffer();
    })
    , m_legacyMainFrameProcess(webPage.legacyMainFrameProcess())
    , m_aliveSelf(std::make_shared<std::atomic<AcceleratedBackingStore*>>(this))
{
    if (m_wpeView) {
        g_signal_connect(m_wpeView.get(), "buffer-rendered", G_CALLBACK(+[](WPEView*, WPEBuffer*, gpointer userData) {
            auto& backingStore = *static_cast<AcceleratedBackingStore*>(userData);
            backingStore.bufferRendered();
        }), this);
        g_signal_connect(m_wpeView.get(), "buffer-released", G_CALLBACK(+[](WPEView*, WPEBuffer* buffer, gpointer userData) {
            auto& backingStore = *static_cast<AcceleratedBackingStore*>(userData);
            backingStore.bufferReleased(buffer);
        }), this);
        g_signal_connect(m_wpeView.get(), "notify::toplevel", G_CALLBACK(+[](WPEView* view, GParamSpec*, gpointer userData) {
            auto& backingStore = *static_cast<AcceleratedBackingStore*>(userData);
            backingStore.toplevelChanged();
        }), this);
    }
}
#endif

AcceleratedBackingStore::~AcceleratedBackingStore()
{
    if (m_aliveSelf)
        m_aliveSelf->store(nullptr, std::memory_order_release);
    if (m_surfaceID) {
        if (RefPtr legacyMainFrameProcess = m_legacyMainFrameProcess.get())
            legacyMainFrameProcess->removeMessageReceiver(Messages::AcceleratedBackingStore::messageReceiverName(), m_surfaceID);
    }
#if ENABLE(WPE_PLATFORM)
    if (m_wpeView)
        g_signal_handlers_disconnect_by_data(m_wpeView.get(), this);
#endif
}

void AcceleratedBackingStore::deliverVideoDMABufFrame(WebCore::DMABufBufferAttributes&& dmaBufAttributes, uint32_t colorModel, uint32_t colorRange, float destX, float destY, float destW, float destH)
{
    static bool loggedFirst = false;
    if (!loggedFirst) {
        loggedFirst = true;
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] FIRST DeliverVideoDMABufFrame received: surfaceID=%llu %dx%d fourcc=0x%08x mod=0x%016llx planes=%zu colorModel=%u colorRange=%u rect=(%.1f,%.1f %.1fx%.1f)\n",
            static_cast<unsigned long long>(m_surfaceID),
            dmaBufAttributes.size.width(), dmaBufAttributes.size.height(),
            dmaBufAttributes.fourcc.value,
            static_cast<unsigned long long>(dmaBufAttributes.modifier),
            dmaBufAttributes.fds.size(),
            colorModel, colorRange, destX, destY, destW, destH);
    }
    if (!hasZawraFrameSink()) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverVideoDMABufFrame: no Zawra frame sink attached; dropping video frame\n");
        return;
    }

    auto* pageClient = m_webPage ? m_webPage->pageClient() : nullptr;
    if (!pageClient) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverVideoDMABufFrame: null ZawraPageClient; dropping video frame\n");
        return;
    }

    const uint32_t width = dmaBufAttributes.size.width() > 0 ? static_cast<uint32_t>(dmaBufAttributes.size.width()) : 0;
    const uint32_t height = dmaBufAttributes.size.height() > 0 ? static_cast<uint32_t>(dmaBufAttributes.size.height()) : 0;
    const uint32_t count = static_cast<uint32_t>(dmaBufAttributes.fds.size());
    if (width == 0 || height == 0 || count == 0 || count > 4
        || dmaBufAttributes.offsets.size() != count || dmaBufAttributes.strides.size() != count) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverVideoDMABufFrame: rejecting invalid video DMA-BUF %ux%u planes=%u\n",
            width, height, count);
        return;
    }

    int rawFds[4] = { -1, -1, -1, -1 };
    uint32_t planeOffsets[4] = { 0, 0, 0, 0 };
    uint32_t planeStrides[4] = { 0, 0, 0, 0 };
    for (uint32_t i = 0; i < count; ++i) {
        if (!dmaBufAttributes.fds[i] || dmaBufAttributes.strides[i] == 0) {
            std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverVideoDMABufFrame: invalid plane %u (fd=%d stride=%u)\n",
                i, dmaBufAttributes.fds[i].value(), dmaBufAttributes.strides[i]);
            for (uint32_t j = 0; j < i; ++j) {
                if (rawFds[j] >= 0)
                    ::close(rawFds[j]);
            }
            return;
        }
        rawFds[i] = dmaBufAttributes.fds[i].release();
        planeOffsets[i] = dmaBufAttributes.offsets[i];
        planeStrides[i] = dmaBufAttributes.strides[i];
    }

    if (!pageClient->deliverZawraDmaBufMultiPlaneFrame(
        width,
        height,
        dmaBufAttributes.fourcc.value,
        count,
        dmaBufAttributes.modifier,
        colorModel,
        colorRange,
        rawFds,
        planeOffsets,
        planeStrides,
        destX,
        destY,
        destW,
        destH)) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverVideoDMABufFrame: pageClient rejected video DMA-BUF frame (%ux%u fourcc=0x%08x planes=%u)\n",
            width, height, dmaBufAttributes.fourcc.value, count);
    }
}

bool AcceleratedBackingStore::hasZawraFrameSink() const
{
    if (!m_webPage)
        return false;
    auto* pageClient = m_webPage->pageClient();
    return pageClient && pageClient->hasZawraFrameSink();
}

void AcceleratedBackingStore::updateSurfaceID(uint64_t surfaceID, WebProcessProxy* targetProcess)
{
    RefPtr nextProcess = targetProcess ? targetProcess : (m_webPage ? &m_webPage->legacyMainFrameProcess() : nullptr);
    if (m_surfaceID == surfaceID && m_legacyMainFrameProcess.get() == nextProcess.get())
        return;

    ++m_surfaceGeneration;

    if (m_surfaceID) {
#if ENABLE(WPE_PLATFORM)
        if (m_pendingBuffer || m_pendingZawraBufferID) {
            frameDone();
            m_pendingBuffer = nullptr;
            m_pendingZawraBufferID.reset();
            m_pendingDamageRects = { };
        }
        m_buffers.clear();
        m_bufferIDs.clear();
#else
        if (m_pendingZawraBufferID) {
            frameDone();
            m_pendingZawraBufferID.reset();
            m_pendingDamageRects = { };
        }
#endif
        m_zawraBuffers.clear();
        m_committedZawraBufferID.reset();
        if (RefPtr legacyMainFrameProcess = m_legacyMainFrameProcess.get())
            legacyMainFrameProcess->removeMessageReceiver(Messages::AcceleratedBackingStore::messageReceiverName(), m_surfaceID);
    }

    m_surfaceID = surfaceID;
    if (m_surfaceID && nextProcess) {
        m_legacyMainFrameProcess = *nextProcess;
        if (RefPtr legacyMainFrameProcess = m_legacyMainFrameProcess.get()) {
            std::fprintf(stderr, "[ZAWRA-BACKING-STORE] updateSurfaceID(%llu): registered message receiver (process=%p)\n",
                static_cast<unsigned long long>(m_surfaceID),
                static_cast<void*>(legacyMainFrameProcess.get()));
            legacyMainFrameProcess->addMessageReceiver(Messages::AcceleratedBackingStore::messageReceiverName(), m_surfaceID, *this);
            // Unblock ThreadedCompositor if the new PSON WebProcess already sent
            // its first Frame before addMessageReceiver attached (harmless no-op
            // if ThreadedCompositor is still Idle/Scheduled).
            frameDone();
        } else {
            std::fprintf(stderr,
                "[ZAWRA-BACKING-STORE] updateSurfaceID(%llu): legacyMainFrameProcess is null; cannot register message receiver\n",
                static_cast<unsigned long long>(m_surfaceID));
        }
    } else {
        m_legacyMainFrameProcess = nullptr;
    }
}

void AcceleratedBackingStore::didChangeBufferConfiguration(uint32_t bufferCount)
{
    m_targetBufferCount = bufferCount;
}

#if ENABLE(WPE_PLATFORM)
void AcceleratedBackingStore::notifyBufferConfigurationIfNeeded()
{
    if (!m_wpeView) {
        m_targetBufferCount.reset();
        return;
    }

    if (!m_targetBufferCount || *m_targetBufferCount != m_buffers.size())
        return;

    m_targetBufferCount.reset();

    Vector<WPEBuffer*, 2> buffers;
    buffers.reserveInitialCapacity(m_buffers.size());
    for (auto& value : m_buffers.values())
        buffers.append(value.get());

    auto buffersSpan = buffers.mutableSpan();
    wpe_view_buffers_changed(m_wpeView.get(), buffersSpan.data(), buffersSpan.size());
}
#endif

void AcceleratedBackingStore::didCreateDMABufBuffer(RendererBufferIdentifier id, WebCore::DMABufBufferAttributes&& dmaBufAttributes, RendererBufferFormat::Usage usage)
{
#if ENABLE(WPE_PLATFORM)
    if (m_wpeView) {
        Vector<int> fileDescriptors;
        fileDescriptors.reserveInitialCapacity(dmaBufAttributes.fds.size());
        for (auto& fd : dmaBufAttributes.fds)
            fileDescriptors.append(fd.release());
        GRefPtr<WPEBuffer> buffer = adoptGRef(WPE_BUFFER(wpe_buffer_dma_buf_new(wpe_view_get_display(m_wpeView.get()), dmaBufAttributes.size.width(), dmaBufAttributes.size.height(), dmaBufAttributes.fourcc.value, dmaBufAttributes.fds.size(), fileDescriptors.mutableSpan().data(), dmaBufAttributes.offsets.mutableSpan().data(), dmaBufAttributes.strides.mutableSpan().data(), dmaBufAttributes.modifier)));
        g_object_set_data(G_OBJECT(buffer.get()), "wk-buffer-format-usage", GUINT_TO_POINTER(usage));
        m_bufferIDs.add(buffer.get(), id);
        m_buffers.add(id, WTF::move(buffer));

        notifyBufferConfigurationIfNeeded();
        return;
    }
#else
    UNUSED_PARAM(usage);
#endif

    if (!hasZawraFrameSink()) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] didCreateDMABufBuffer: no Zawra frame sink attached; dropping buffer\n");
        return;
    }
    const size_t rawPlanes = dmaBufAttributes.fds.size();
    const uint32_t planeCount = static_cast<uint32_t>(rawPlanes > 4 ? 4 : rawPlanes);

    ZawraBuffer zawraBuffer;
    zawraBuffer.type = ZawraBuffer::Type::DMABuf;
    zawraBuffer.width = dmaBufAttributes.size.width() > 0 ? static_cast<uint32_t>(dmaBufAttributes.size.width()) : 0;
    zawraBuffer.height = dmaBufAttributes.size.height() > 0 ? static_cast<uint32_t>(dmaBufAttributes.size.height()) : 0;
    zawraBuffer.stride = !dmaBufAttributes.strides.isEmpty() ? dmaBufAttributes.strides[0] : 0;
    zawraBuffer.format = dmaBufAttributes.fourcc.value;
    zawraBuffer.modifier = dmaBufAttributes.modifier;
    zawraBuffer.planeCount = planeCount;

    bool planesValid = planeCount > 0;
    for (uint32_t i = 0; i < planeCount; ++i) {
        zawraBuffer.dmabufFDs[i] = WTF::move(dmaBufAttributes.fds[i]);
        zawraBuffer.offsets[i] = i < dmaBufAttributes.offsets.size() ? dmaBufAttributes.offsets[i] : 0;
        zawraBuffer.strides[i] = i < dmaBufAttributes.strides.size() ? dmaBufAttributes.strides[i] : 0;
        if (!zawraBuffer.dmabufFDs[i] || zawraBuffer.strides[i] == 0)
            planesValid = false;
    }

    if (zawraBuffer.width > 0 && zawraBuffer.height > 0 && zawraBuffer.stride > 0 && planesValid) {
        m_zawraBuffers.set(id, WTF::move(zawraBuffer));
    } else {
        std::fprintf(stderr,
            "[ZAWRA-BACKING-STORE] didCreateDMABufBuffer: rejecting invalid buffer width=%u height=%u stride=%u planes=%u\n",
            zawraBuffer.width, zawraBuffer.height, zawraBuffer.stride, planeCount);
    }
}

void AcceleratedBackingStore::didCreateSHMBuffer(RendererBufferIdentifier id, WebCore::ShareableBitmap::Handle&& handle)
{
    auto bitmap = WebCore::ShareableBitmap::create(WTF::move(handle), WebCore::SharedMemory::Protection::ReadOnly);
    if (!bitmap) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] didCreateSHMBuffer: failed to map ShareableBitmap handle\n");
        return;
    }

#if ENABLE(WPE_PLATFORM)
    if (m_wpeView) {
        auto size = bitmap->size();
        auto data = bitmap->span();
        auto stride = bitmap->bytesPerRow();
        GRefPtr<GBytes> bytes = adoptGRef(g_bytes_new_with_free_func(data.data(), data.size(), [](gpointer userData) {
            adoptRef(static_cast<WebCore::ShareableBitmap*>(userData));
        }, bitmap.leakRef()));

        GRefPtr<WPEBuffer> buffer = adoptGRef(WPE_BUFFER(wpe_buffer_shm_new(wpe_view_get_display(m_wpeView.get()), size.width(), size.height(), WPE_PIXEL_FORMAT_ARGB8888, bytes.get(), stride)));
        m_bufferIDs.add(buffer.get(), id);
        m_buffers.add(id, WTF::move(buffer));

        notifyBufferConfigurationIfNeeded();
        return;
    }
#endif

    if (!hasZawraFrameSink()) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] didCreateSHMBuffer: no Zawra frame sink attached; dropping buffer\n");
        return;
    }

    auto size = bitmap->size();
    ZawraBuffer zawraBuffer;
    zawraBuffer.type = ZawraBuffer::Type::SHM;
    zawraBuffer.width = size.width() > 0 ? static_cast<uint32_t>(size.width()) : 0;
    zawraBuffer.height = size.height() > 0 ? static_cast<uint32_t>(size.height()) : 0;
    zawraBuffer.stride = static_cast<uint32_t>(bitmap->bytesPerRow());
    zawraBuffer.format = DRM_FORMAT_ARGB8888;
    zawraBuffer.modifier = 0;
    zawraBuffer.shmBitmap = WTF::move(bitmap);

    if (zawraBuffer.width > 0 && zawraBuffer.height > 0 && zawraBuffer.stride > 0) {
        m_zawraBuffers.set(id, WTF::move(zawraBuffer));
    } else {
        std::fprintf(stderr,
            "[ZAWRA-BACKING-STORE] didCreateSHMBuffer: rejecting invalid SHM buffer width=%u height=%u stride=%u\n",
            zawraBuffer.width, zawraBuffer.height, zawraBuffer.stride);
    }
}

#if ENABLE(WPE_PLATFORM) && OS(ANDROID)
void AcceleratedBackingStore::didCreateAndroidBuffer(RendererBufferIdentifier id, RefPtr<AHardwareBuffer>&& hardwareBuffer)
{
    RELEASE_ASSERT(hardwareBuffer);

    auto buffer = adoptGRef(WPE_BUFFER(wpe_buffer_android_new(wpe_view_get_display(m_wpeView.get()), hardwareBuffer.get())));
    m_bufferIDs.add(buffer.get(), id);
    m_buffers.add(id, WTF::move(buffer));

    notifyBufferConfigurationIfNeeded();
}
#endif // ENABLE(WPE_PLATFORM) && OS(ANDROID)

void AcceleratedBackingStore::didDestroyBuffer(RendererBufferIdentifier id)
{
#if ENABLE(WPE_PLATFORM)
    if (m_wpeView) {
        if (auto buffer = m_buffers.take(id))
            m_bufferIDs.remove(buffer.get());

        notifyBufferConfigurationIfNeeded();
        return;
    }
#endif

    if (m_pendingZawraBufferID && *m_pendingZawraBufferID == id) {
        std::fprintf(stderr,
            "[ZAWRA-BACKING-STORE] didDestroyBuffer: destroying pending buffer; sending frameDone to avoid compositor stall\n");
        frameDone();
        m_pendingZawraBufferID.reset();
        m_pendingDamageRects = { };
    }
    if (m_committedZawraBufferID && *m_committedZawraBufferID == id)
        m_committedZawraBufferID.reset();
    m_zawraBuffers.remove(id);
}

void AcceleratedBackingStore::frame(RendererBufferIdentifier bufferID, Rects&& damageRects, WTF::UnixFileDescriptor&& renderingFenceFD)
{
#if ENABLE(WPE_PLATFORM)
    if (m_wpeView) {
        ASSERT(!m_pendingBuffer);
        auto* buffer = m_buffers.get(bufferID);
        if (!buffer) {
            frameDone();
            return;
        }

        m_pendingBuffer = buffer;
        m_pendingDamageRects = WTF::move(damageRects);
        if (wpe_display_use_explicit_sync(wpe_view_get_display(m_wpeView.get()))) {
            wpe_buffer_set_rendering_fence(m_pendingBuffer.get(), renderingFenceFD.release());
            renderPendingBuffer();
        } else
            m_fenceMonitor.addFileDescriptor(WTF::move(renderingFenceFD));
        return;
    }
#endif

    if (!hasZawraFrameSink() || !m_zawraBuffers.contains(bufferID)) {
        std::fprintf(stderr,
            "[ZAWRA-BACKING-STORE] frame: dropping frame (has_sink=%d, buffer_known=%d)\n",
            hasZawraFrameSink() ? 1 : 0, m_zawraBuffers.contains(bufferID) ? 1 : 0);
        frameDone();
        return;
    }

    if (m_pendingZawraBufferID) {
        std::fprintf(stderr,
            "[ZAWRA-BACKING-STORE] frame: displacing already-pending buffer; releasing and sending frameDone to avoid stall/leak\n");
        releaseZawraBuffer(*m_pendingZawraBufferID);
        frameDone();
    }
    if (m_committedZawraBufferID == std::nullopt) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] FIRST frame on surfaceID=%llu (process=%p bufferID=%llu)\n",
            static_cast<unsigned long long>(m_surfaceID),
            static_cast<void*>(m_legacyMainFrameProcess.get()),
            static_cast<unsigned long long>(bufferID.toUInt64()));
    }
    m_pendingZawraBufferID = bufferID;
    m_pendingDamageRects = WTF::move(damageRects);
    if (renderingFenceFD) {
        // Fast-path: if the Vulkan sync_file fence already signaled during IPC
        // transit, present immediately on the main thread with zero thread hop.
        struct pollfd pfd { renderingFenceFD.value(), POLLIN, 0 };
        int ready = 0;
        do {
            ready = ::poll(&pfd, 1, 0);
        } while (ready < 0 && errno == EINTR);
        if (ready > 0) {
            renderPendingBuffer();
        } else {
            // Wait asynchronously off the main thread and dispatch back to
            // RunLoop::mainSingleton() (z-runtime), avoiding GLib FenceMonitor
            // GMainContext stalls or cross-PSON stale-FD wedging.
            if (!m_zawraFenceQueue)
                m_zawraFenceQueue = WorkQueue::create("ZawraFenceWait"_s);
            auto alive = m_aliveSelf;
            const uint64_t generation = m_surfaceGeneration;
            m_zawraFenceQueue->dispatch([fd = WTF::move(renderingFenceFD), alive = WTF::move(alive), generation]() mutable {
                struct pollfd wpfd { fd.value(), POLLIN, 0 };
                int rc = 0;
                do {
                    rc = ::poll(&wpfd, 1, 500);
                } while (rc < 0 && errno == EINTR);
                if (rc == 0)
                    std::fprintf(stderr, "[ZAWRA-BACKING-STORE] WARN: rendering fence timed out after 500ms; presenting anyway\n");
                else if (rc < 0)
                    std::fprintf(stderr, "[ZAWRA-BACKING-STORE] WARN: rendering fence poll failed (errno=%d); presenting anyway\n", errno);
                RunLoop::mainSingleton().dispatch([alive = WTF::move(alive), generation]() {
                    if (auto* self = alive->load(std::memory_order_acquire)) {
                        if (self->m_surfaceGeneration == generation && self->m_pendingZawraBufferID)
                            self->renderPendingBuffer();
                    }
                });
            });
        }
    } else
        renderPendingBuffer();
}

#if ENABLE(WPE_PLATFORM)
static Expected<SkImageInfo, String> getImageInfoFromBuffer(const  GRefPtr<WPEBuffer>& buffer)
{
    auto width = wpe_buffer_get_width(buffer.get());
    auto height = wpe_buffer_get_height(buffer.get());

    if (WPE_IS_BUFFER_DMA_BUF(buffer.get())) {
        auto* dmaBuffer = WPE_BUFFER_DMA_BUF(buffer.get());
        SkAlphaType alphaType = kPremul_SkAlphaType;
        if (wpe_buffer_dma_buf_get_format(dmaBuffer) == DRM_FORMAT_XRGB8888)
            alphaType = kOpaque_SkAlphaType;
        return SkImageInfo::Make(width, height, kBGRA_8888_SkColorType, alphaType, SkColorSpace::MakeSRGB());
    }

    if (WPE_IS_BUFFER_SHM(buffer.get())) {
        SkAlphaType alphaType = kPremul_SkAlphaType;
        return SkImageInfo::Make(width, height, kBGRA_8888_SkColorType, alphaType, SkColorSpace::MakeSRGB());
    }
    return makeUnexpected("Failed to extract snapshot pixel information"_s);
}

static Expected<Ref<ViewSnapshot>, String> saveBufferSnapshot(const GRefPtr<WPEBuffer>& buffer, std::optional<WebCore::IntRect>&& clipRect)
{
    GUniqueOutPtr<GError> error;
    GBytes* pixels = wpe_buffer_import_to_pixels(buffer.get(), &error.outPtr());

    if (!pixels) {
        g_warning("Failed to read current WPEBuffer for snapshot: %s", error->message);
        return makeUnexpected("Failed to read current WPEBuffer for snapshot"_s);
    }

    gsize pixelsDataSize;
    const auto* pixelsData = g_bytes_get_data(pixels, &pixelsDataSize);
    GRefPtr<GBytes> bytes = adoptGRef(g_bytes_new(pixelsData, pixelsDataSize));

    auto info = getImageInfoFromBuffer(buffer);
    if (!info)
        return makeUnexpected(info.error());

    SkPixmap pixmap(info.value(), g_bytes_get_data(bytes.get(), nullptr), info->minRowBytes());

    if (clipRect) {
        SkIRect clippedRect = SkIRect::MakeXYWH(clipRect->x(), clipRect->y(), clipRect->width(), clipRect->height());
        SkImageInfo clippedInfo = info->makeWH(clipRect->width(), clipRect->height());
        SkPixmap clippedPixmap(info.value(), nullptr, clippedInfo.minRowBytes());
        if (!pixmap.extractSubset(&clippedPixmap, clippedRect))
            return makeUnexpected("Failed to extract clipped snapshot"_s);
        pixmap = clippedPixmap;
    }

    auto image = SkImages::RasterFromPixmap(pixmap, [](const void*, void* context) {
        g_bytes_unref(static_cast<GBytes*>(context));
    }, bytes.leakRef());

    if (!image)
        return makeUnexpected("Failed to create snapshot image"_s);

    return { ViewSnapshot::create(WTF::move(image)) };
}
#endif // ENABLE(WPE_PLATFORM)

Expected<Ref<ViewSnapshot>, String> AcceleratedBackingStore::takeSnapshot(std::optional<WebCore::IntRect>&& clipRect)
{
#if ENABLE(WPE_PLATFORM)
    if (!m_committedBuffer && !m_pendingBuffer) [[unlikely]]
        return makeUnexpected("No buffer to create snapshot from"_s);

    return saveBufferSnapshot(m_committedBuffer ? m_committedBuffer : m_pendingBuffer, WTF::move(clipRect));
#else
    UNUSED_PARAM(clipRect);
    std::fprintf(stderr, "[ZAWRA-BACKING-STORE] takeSnapshot: unavailable without ENABLE(WPE_PLATFORM)\n");
    return makeUnexpected("No buffer to create snapshot from"_s);
#endif
}

void AcceleratedBackingStore::renderPendingBuffer()
{
#if ENABLE(WPE_PLATFORM)
    if (m_wpeView) {
        if (!wpe_view_get_toplevel(m_wpeView.get()))
            return;

        // Rely on the layout of IntRect matching that of WPERectangle
        // to pass directly a pointer below instead of using copies.
        static_assert(sizeof(WebCore::IntRect) == sizeof(WPERectangle));

        ASSERT(m_pendingDamageRects.size() <= std::numeric_limits<guint>::max());
        const auto* rects = !m_pendingDamageRects.isEmpty() ? reinterpret_cast<const WPERectangle*>(m_pendingDamageRects.span().data()) : nullptr;

        GUniqueOutPtr<GError> error;
        if (!wpe_view_render_buffer(m_wpeView.get(), m_pendingBuffer.get(), rects, m_pendingDamageRects.size(), &error.outPtr())) {
            g_warning("Failed to render frame: %s", error->message);
            frameDone();
            m_pendingBuffer = nullptr;
        } else
            m_committedBuffer = WTF::move(m_pendingBuffer);
        m_pendingDamageRects = { };
        return;
    }
#endif

    if (!m_pendingZawraBufferID)
        return;

    auto bufferID = *m_pendingZawraBufferID;
    m_pendingZawraBufferID.reset();
    m_pendingDamageRects = { };

    if (!deliverZawraFrame(bufferID)) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] renderPendingBuffer: frame delivery failed; releasing buffer to avoid compositor stall\n");
    } else {
        m_committedZawraBufferID = bufferID;
    }

    frameDone();
    releaseZawraBuffer(bufferID);
}

bool AcceleratedBackingStore::deliverZawraFrame(RendererBufferIdentifier bufferID)
{
    if (!m_webPage) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: m_webPage is null\n");
        return false;
    }
    auto* pageClient = m_webPage->pageClient();
    if (!pageClient || !pageClient->hasZawraFrameSink()) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: pageClient missing or has no Zawra frame sink\n");
        return false;
    }

    auto it = m_zawraBuffers.find(bufferID);
    if (it == m_zawraBuffers.end()) {
        std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: unknown bufferID\n");
        return false;
    }

    const auto& buffer = it->value;
    if (buffer.type == ZawraBuffer::Type::DMABuf) {
        if (buffer.planeCount == 0 || !buffer.dmabufFDs[0]) {
            std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: DMA-BUF buffer has invalid FD\n");
            return false;
        }

        // Duplicate unique plane FDs with FD_CLOEXEC so downstream Vulkan import
        // can take ownership and close them without invalidating m_zawraBuffers.
        constexpr uint32_t kDrmFormatNV12 = 0x3231564Eu;
        constexpr uint32_t kDrmFormatP010 = 0x30313050u;
        const bool useMultiPlane = buffer.planeCount > 1
            || buffer.offsets[0] != 0
            || buffer.format == kDrmFormatNV12
            || buffer.format == kDrmFormatP010;

        if (useMultiPlane) {
            int32_t dupFds[4] = { -1, -1, -1, -1 };
            uint32_t planeOffsets[4] = { 0, 0, 0, 0 };
            uint32_t planeStrides[4] = { 0, 0, 0, 0 };
            const uint32_t count = buffer.planeCount > 4 ? 4 : buffer.planeCount;
            bool dupOk = true;
            for (uint32_t i = 0; i < count; ++i) {
                const int srcFd = buffer.dmabufFDs[i].value();
                if (srcFd < 0) {
                    dupOk = false;
                    break;
                }
                int reusedDup = -1;
                for (uint32_t j = 0; j < i; ++j) {
                    if (buffer.dmabufFDs[j].value() == srcFd) {
                        reusedDup = dupFds[j];
                        break;
                    }
                }
                if (reusedDup >= 0) {
                    dupFds[i] = reusedDup;
                } else {
                    const int d = ::fcntl(srcFd, F_DUPFD_CLOEXEC, 0);
                    if (d < 0) {
                        dupOk = false;
                        break;
                    }
                    dupFds[i] = d;
                }
                planeOffsets[i] = buffer.offsets[i];
                planeStrides[i] = buffer.strides[i];
            }
            if (!dupOk) {
                for (uint32_t i = 0; i < count; ++i) {
                    if (dupFds[i] < 0)
                        continue;
                    bool seen = false;
                    for (uint32_t j = 0; j < i; ++j) {
                        if (dupFds[j] == dupFds[i]) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen)
                        ::close(dupFds[i]);
                }
                std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: fcntl(F_DUPFD_CLOEXEC) failed\n");
                return false;
            }
            return pageClient->deliverZawraDmaBufMultiPlaneFrame(
                buffer.width,
                buffer.height,
                buffer.format,
                count,
                buffer.modifier,
                0, // color_model: 0 = default BT.709
                0, // color_range: 0 = default ITU narrow
                dupFds,
                planeOffsets,
                planeStrides,
                0.0f,
                0.0f,
                0.0f,
                0.0f);
        }

        const int dupFd = ::fcntl(buffer.dmabufFDs[0].value(), F_DUPFD_CLOEXEC, 0);
        if (dupFd < 0) {
            std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: fcntl(F_DUPFD_CLOEXEC) failed for single-plane DMA-BUF\n");
            return false;
        }
        const bool ok = pageClient->deliverZawraDmaBufFrame(
            buffer.width,
            buffer.height,
            buffer.stride,
            buffer.format,
            dupFd,
            buffer.modifier);
        if (!ok)
            ::close(dupFd);
        return ok;
    }
    if (buffer.type == ZawraBuffer::Type::SHM) {
        if (!buffer.shmBitmap) {
            std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: SHM buffer has null bitmap\n");
            return false;
        }
        auto data = buffer.shmBitmap->span();
        return pageClient->deliverZawraShmFrame(
            buffer.width,
            buffer.height,
            buffer.stride,
            buffer.format,
            reinterpret_cast<const uint8_t*>(data.data()),
            data.size());
    }
    std::fprintf(stderr, "[ZAWRA-BACKING-STORE] deliverZawraFrame: unexpected buffer type %u\n", static_cast<unsigned>(buffer.type));
    return false;
}

void AcceleratedBackingStore::releaseZawraBuffer(RendererBufferIdentifier bufferID)
{
    if (RefPtr legacyMainFrameProcess = m_legacyMainFrameProcess.get())
        legacyMainFrameProcess->send(Messages::AcceleratedSurface::ReleaseBuffer(bufferID, WTF::UnixFileDescriptor { }), m_surfaceID);
}

void AcceleratedBackingStore::frameDone()
{
    if (RefPtr legacyMainFrameProcess = m_legacyMainFrameProcess.get())
        legacyMainFrameProcess->send(Messages::AcceleratedSurface::FrameDone(), m_surfaceID);
}

#if ENABLE(WPE_PLATFORM)
void AcceleratedBackingStore::bufferRendered()
{
    frameDone();
}

void AcceleratedBackingStore::bufferReleased(WPEBuffer* buffer)
{
    if (auto id = m_bufferIDs.getOptional(buffer)) {
        auto releaseFence = UnixFileDescriptor { wpe_buffer_take_release_fence(buffer), UnixFileDescriptor::Adopt };

        if (RefPtr legacyMainFrameProcess = m_legacyMainFrameProcess.get())
            legacyMainFrameProcess->send(Messages::AcceleratedSurface::ReleaseBuffer(*id, WTF::move(releaseFence)), m_surfaceID);
    }
}

void AcceleratedBackingStore::toplevelChanged()
{
    if (!m_wpeView)
        return;

    if (!wpe_view_get_toplevel(m_wpeView.get()))
        return;

    if (!m_pendingBuffer || m_fenceMonitor.hasFileDescriptor())
        return;

    renderPendingBuffer();
}
#endif // ENABLE(WPE_PLATFORM)

RendererBufferDescription AcceleratedBackingStore::bufferDescription() const
{
    RendererBufferDescription description;
#if ENABLE(WPE_PLATFORM)
    if (m_wpeView) {
        auto* buffer = m_committedBuffer ? m_committedBuffer.get() : m_pendingBuffer.get();
        if (!buffer)
            return description;

        if (WPE_IS_BUFFER_DMA_BUF(buffer)) {
            auto* dmabuf = WPE_BUFFER_DMA_BUF(buffer);
            description.type = RendererBufferDescription::Type::DMABuf;
            description.fourcc = wpe_buffer_dma_buf_get_format(dmabuf);
            description.modifier = wpe_buffer_dma_buf_get_modifier(dmabuf);
            description.usage = static_cast<RendererBufferFormat::Usage>(GPOINTER_TO_UINT(g_object_get_data(G_OBJECT(buffer), "wk-buffer-format-usage")));
        } else if (WPE_IS_BUFFER_SHM(buffer)) {
            description.type = RendererBufferDescription::Type::SharedMemory;
            switch (wpe_buffer_shm_get_format(WPE_BUFFER_SHM(buffer))) {
            case WPE_PIXEL_FORMAT_ARGB8888:
#if USE(LIBDRM)
                description.fourcc = DRM_FORMAT_ARGB8888;
#endif
                break;
            }
            description.usage = RendererBufferFormat::Usage::Rendering;
        }
#if OS(ANDROID)
        else if (WPE_IS_BUFFER_ANDROID(buffer)) {
            auto* bufferAndroid = WPE_BUFFER_ANDROID(buffer);
            description.type = RendererBufferDescription::Type::AHardwareBuffer;
            description.fourcc = wpe_buffer_android_get_format(bufferAndroid);
        }
#endif // OS(ANDROID)

        return description;
    }
#endif // ENABLE(WPE_PLATFORM)

    auto activeID = m_committedZawraBufferID ? m_committedZawraBufferID : m_pendingZawraBufferID;
    if (!activeID)
        return description;
    auto it = m_zawraBuffers.find(*activeID);
    if (it == m_zawraBuffers.end())
        return description;
    const auto& zawraBuffer = it->value;
    description.type = zawraBuffer.type == ZawraBuffer::Type::DMABuf
        ? RendererBufferDescription::Type::DMABuf
        : RendererBufferDescription::Type::SharedMemory;
    description.fourcc = zawraBuffer.format;
    description.modifier = zawraBuffer.modifier;
    description.usage = RendererBufferFormat::Usage::Rendering;
    return description;
}

} // namespace WebKit

#endif // ENABLE(WPE_PLATFORM) || USE(COORDINATED_GRAPHICS)
