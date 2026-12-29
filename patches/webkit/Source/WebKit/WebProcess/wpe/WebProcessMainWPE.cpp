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

#include "config.h"
#include "WebProcessMain.h"

#include "AuxiliaryProcessMain.h"
#include "WebProcess.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <glib.h>
#include <skia/core/SkGraphics.h>

#if USE(GCRYPT)
#include <pal/crypto/gcrypt/Initialization.h>
#endif

#if USE(GSTREAMER)
#include <WebCore/GStreamerCommon.h>
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP) && OS(LINUX)
#include <condition_variable>
#include <mutex>
#include <pthread.h>
#include <thread>
#endif
#endif

#if USE(SYSPROF_CAPTURE)
#include <wtf/SystemTracing.h>
#endif

#if USE(SKIA_OPENTYPE_SVG)
WTF_IGNORE_WARNINGS_IN_THIRD_PARTY_CODE_BEGIN
#include <skia/modules/svg/SkSVGOpenTypeSVGDecoder.h>
WTF_IGNORE_WARNINGS_IN_THIRD_PARTY_CODE_END
#endif

namespace WebKit {
using namespace WebCore;

class WebProcessMainWPE final : public AuxiliaryProcessMainBase<WebProcess> {
public:
    bool platformInitialize() override
    {
#if USE(SYSPROF_CAPTURE)
        SysprofAnnotator::createIfNeeded("WebKit (Web)"_s);
#endif

#if USE(GCRYPT)
        PAL::GCrypt::initialize();
#endif

        SkGraphics::Init();

        // Bound Skia CPU-side caches directly (default Skia limits retain large
        // glyph/bitmap/surface caches inside WPEWebProcess). Runtime-tunable
        // via ZAWRA_SKIA_CACHE_MB (clamped 4..256 MB; default 16 MB).
        size_t resourceCacheBytes = 16u * 1024u * 1024u;
        if (const char* envCacheMb = std::getenv("ZAWRA_SKIA_CACHE_MB"); envCacheMb && envCacheMb[0] != '\0') {
            char* endPtr = nullptr;
            long parsedMb = std::strtol(envCacheMb, &endPtr, 10);
            if (endPtr != envCacheMb && *endPtr == '\0' && parsedMb >= 4 && parsedMb <= 256)
                resourceCacheBytes = static_cast<size_t>(parsedMb) * 1024u * 1024u;
            else
                fprintf(stderr, "[ZAWRA] WARNING: ignoring invalid ZAWRA_SKIA_CACHE_MB='%s' (expected 4..256)\n", envCacheMb);
        }
        SkGraphics::SetResourceCacheTotalByteLimit(resourceCacheBytes);
        SkGraphics::SetResourceCacheSingleAllocationByteLimit(4u * 1024u * 1024u);
        SkGraphics::SetFontCacheLimit(8u * 1024u * 1024u);
#if USE(SKIA_OPENTYPE_SVG)
        SkGraphics::SetOpenTypeSVGDecoderFactory(SkSVGOpenTypeSVGDecoder::Make);
#endif

#if ENABLE(DEVELOPER_MODE)
        if (g_getenv("WEBKIT_PAUSE_WEB_PROCESS_ON_LAUNCH"))
            WTF::sleep(30_s);
#endif

        // Required for GStreamer initialization.
        // FIXME: This should be probably called in other processes as well.
        g_set_prgname("WPEWebProcess");

#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP) && USE(GSTREAMER) && OS(LINUX)
        startGStreamerGLibThread();
#endif

        return true;
    }

    void platformFinalize() override
    {
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP) && USE(GSTREAMER) && OS(LINUX)
        stopGStreamerGLibThread();
#endif
#if USE(GSTREAMER)
        deinitializeGStreamer();
#endif
    }

private:
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP) && USE(GSTREAMER) && OS(LINUX)
    void startGStreamerGLibThread()
    {
        if (m_gstThread.joinable())
            return;

        m_gstStopRequested = false;
        m_gstReady = false;
        m_gstThread = std::thread([this]() {
            pthread_setname_np(pthread_self(), "ZawraGstGLib");
            GMainContext* defaultContext = g_main_context_default();
            g_main_context_push_thread_default(defaultContext);
            GMainLoop* loop = g_main_loop_new(defaultContext, FALSE);
            if (!loop) {
                fprintf(stderr, "[ZAWRA-ERROR] ZawraGstGLib: g_main_loop_new() returned nullptr\n");
                {
                    std::lock_guard<std::mutex> lock(m_gstMutex);
                    m_gstReady = true;
                }
                m_gstCv.notify_all();
                g_main_context_pop_thread_default(defaultContext);
                return;
            }

            bool stopImmediately = false;
            {
                std::lock_guard<std::mutex> lock(m_gstMutex);
                m_gstMainLoop = loop;
                m_gstReady = true;
                stopImmediately = m_gstStopRequested;
            }
            m_gstCv.notify_all();

            if (!stopImmediately) {
#ifndef NDEBUG
                fprintf(stderr, "[ZAWRA] ZawraGstGLib: starting isolated GMainLoop for GStreamer bus watches\n");
#endif
                g_main_loop_run(loop);
#ifndef NDEBUG
                fprintf(stderr, "[ZAWRA] ZawraGstGLib: isolated GMainLoop exited cleanly\n");
#endif
            }

            {
                std::lock_guard<std::mutex> lock(m_gstMutex);
                m_gstMainLoop = nullptr;
            }
            g_main_loop_unref(loop);
            g_main_context_pop_thread_default(defaultContext);
        });

        std::unique_lock<std::mutex> lock(m_gstMutex);
        m_gstCv.wait(lock, [this]() { return m_gstReady; });
    }

    void stopGStreamerGLibThread()
    {
        if (!m_gstThread.joinable())
            return;

        {
            std::lock_guard<std::mutex> lock(m_gstMutex);
            m_gstStopRequested = true;
            if (m_gstMainLoop)
                g_main_loop_quit(m_gstMainLoop);
        }
        m_gstThread.join();
    }

    std::mutex m_gstMutex;
    std::condition_variable m_gstCv;
    GMainLoop* m_gstMainLoop { nullptr };
    bool m_gstReady { false };
    bool m_gstStopRequested { false };
    std::thread m_gstThread;
#endif
};

extern "C" int Z_Init_Subsystems(const char* profile_path);
extern "C" void hajr_trace_set_process_kind(uint8_t);

int WebProcessMain(int argc, char** argv)
{
    hajr_trace_set_process_kind(2);
    // Resolve profile directory via ZAWRA_PROFILE_DIR / ZAWRA_PROFILE / $HOME/.zawra/profile (fallback /tmp/zawra-profile)
    if (int rc = Z_Init_Subsystems(nullptr); rc != 0)
        fprintf(stderr, "[ZAWRA] ERROR: Z_Init_Subsystems(WEB) failed (rc=%d)\n", rc);
    return AuxiliaryProcessMain<WebProcessMainWPE>(argc, argv);
}

} // namespace WebKit
