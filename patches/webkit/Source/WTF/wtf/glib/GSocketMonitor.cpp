/*
 * Copyright (C) 2015 Igalia S.L.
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
#include "GSocketMonitor.h"

#include <gio/gio.h>
#include <utility>
#include <wtf/glib/RunLoopSourcePriority.h>

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
#include <cstdio>
#include <cstring>
#include <z_runtime.h>
#endif

namespace WTF {

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
namespace {

constexpr const char kZrtSocketLogTag[] = "WTF::GSocketMonitor";

void zrtSocketLog(uint32_t level, const char* msg)
{
    if (!msg)
        return;
    zrt_log_write(level, kZrtSocketLogTag, sizeof(kZrtSocketLogTag) - 1, msg, std::strlen(msg));
    if (level >= ZRT_LOG_WARN)
        LOG_ERROR("%s: %s", kZrtSocketLogTag, msg);
}

uint32_t ioConditionToZrMask(GIOCondition condition)
{
    uint32_t mask = 0;
    if (condition & G_IO_IN)
        mask |= ZR_EVENT_READABLE;
    if (condition & G_IO_OUT)
        mask |= ZR_EVENT_WRITABLE;
    if (condition & G_IO_ERR)
        mask |= ZR_EVENT_ERROR;
    if (condition & (G_IO_HUP | G_IO_NVAL))
        mask |= ZR_EVENT_HANGUP;
    return mask;
}

} // anonymous namespace
#endif

GSocketMonitor::~GSocketMonitor()
{
    RELEASE_ASSERT(!m_isExecutingCallback);
    stop();
}

gboolean GSocketMonitor::socketSourceCallback(GSocket*, GIOCondition condition, GSocketMonitor* monitor)
{
    if (g_cancellable_is_cancelled(monitor->m_cancellable.get()))
        return G_SOURCE_REMOVE;

    monitor->m_isExecutingCallback = true;
    gboolean result = monitor->m_callback(condition);
    monitor->m_isExecutingCallback = false;

    if (monitor->m_shouldDestroyCallback) {
        // Destroying m_callback could also destroy this GSocketMonitor, so that has to be last.
        monitor->m_shouldDestroyCallback = false;
        monitor->m_callback = nullptr;
    }

    return result;
}

void GSocketMonitor::start(GSocket* socket, GIOCondition condition, RunLoop& runLoop, GCancellable* cancellable, Function<gboolean(GIOCondition)>&& callback)
{
    stop();

    if (!socket) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        zrtSocketLog(ZRT_LOG_ERROR, "GSocketMonitor::start() called with null GSocket");
#else
        LOG_ERROR("GSocketMonitor::start() called with null GSocket");
#endif
        return;
    }

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    int socketFd = g_socket_get_fd(socket);
    uint32_t zrMask = ioConditionToZrMask(condition);
    if (socketFd < 0) {
        char buf[160];
        std::snprintf(buf, sizeof(buf), "GSocketMonitor::start() invalid socket fd=%d (condition=0x%x, zrMask=0x%x)",
            socketFd, static_cast<unsigned>(condition), zrMask);
        zrtSocketLog(ZRT_LOG_ERROR, buf);
        return;
    }
    if (!zrMask) {
        char buf[160];
        std::snprintf(buf, sizeof(buf), "GSocketMonitor::start() empty ZR event mask for fd=%d (condition=0x%x)",
            socketFd, static_cast<unsigned>(condition));
        zrtSocketLog(ZRT_LOG_WARN, buf);
    }
#endif

    if (cancellable) {
        m_cancellable = cancellable;
        m_shouldCancelOnStop = false;
    } else {
        m_cancellable = adoptGRef(g_cancellable_new());
        if (!m_cancellable) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
            zrtSocketLog(ZRT_LOG_ERROR, "g_cancellable_new() returned nullptr in GSocketMonitor::start()");
#else
            LOG_ERROR("g_cancellable_new() returned nullptr in GSocketMonitor::start()");
#endif
            return;
        }
        m_shouldCancelOnStop = true;
    }

    // The socket GSource attaches to runLoop.mainContext() so that RunLoop::runGLibMainLoopIteration()
    // polls its FD through z-runtime's epoll reactor (zr_loop_poll) without duplicating a second
    // competing epoll registration for the same socket descriptor.
    m_source = adoptGRef(g_socket_create_source(socket, condition, m_cancellable.get()));
    if (!m_source) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        char buf[160];
        std::snprintf(buf, sizeof(buf), "g_socket_create_source(fd=%d, condition=0x%x) returned nullptr",
            socketFd, static_cast<unsigned>(condition));
        zrtSocketLog(ZRT_LOG_ERROR, buf);
#else
        LOG_ERROR("g_socket_create_source(condition=0x%x) returned nullptr", static_cast<unsigned>(condition));
#endif
        if (m_shouldCancelOnStop)
            g_cancellable_cancel(m_cancellable.get());
        m_cancellable = nullptr;
        return;
    }

    g_source_set_name(m_source.get(), "[WebKit] Socket monitor");
    m_callback = std::move(callback);
    g_source_set_callback(m_source.get(), reinterpret_cast<GSourceFunc>(reinterpret_cast<GCallback>(socketSourceCallback)), this, nullptr);
    g_source_set_priority(m_source.get(), RunLoopSourcePriority::RunLoopDispatcher);
    guint sourceId = g_source_attach(m_source.get(), runLoop.mainContext());
    if (!sourceId) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        char buf[160];
        std::snprintf(buf, sizeof(buf), "g_source_attach(fd=%d, condition=0x%x) failed (returned 0)",
            socketFd, static_cast<unsigned>(condition));
        zrtSocketLog(ZRT_LOG_ERROR, buf);
#else
        LOG_ERROR("g_source_attach(condition=0x%x) failed (returned 0)", static_cast<unsigned>(condition));
#endif
        g_source_destroy(m_source.get());
        m_source = nullptr;
        if (m_shouldCancelOnStop)
            g_cancellable_cancel(m_cancellable.get());
        m_cancellable = nullptr;
        m_callback = nullptr;
    }
}

void GSocketMonitor::stop()
{
    if (!m_source)
        return;

    if (m_shouldCancelOnStop)
        g_cancellable_cancel(m_cancellable.get());
    m_cancellable = nullptr;
    g_source_destroy(m_source.get());
    m_source = nullptr;

    // It's normal to stop the socket monitor from inside its callback.
    // Don't destroy the callback while it's still executing.
    if (m_isExecutingCallback)
        m_shouldDestroyCallback = true;
    else
        m_callback = nullptr;
}

} // namespace WTF
