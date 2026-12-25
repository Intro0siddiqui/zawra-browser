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

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <gio/gio.h>
#include <limits>
#include <memory>
#include <utility>
#include <wtf/HashMap.h>
#include <wtf/Lock.h>
#include <wtf/NeverDestroyed.h>
#include <wtf/glib/RunLoopSourcePriority.h>

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
#include <z_runtime.h>
#endif

extern "C" {
typedef void (*ZawraFdWatchCallback)(int32_t fd, uint32_t revents, void* userdata);
uint64_t zawra_wtf_run_loop_watch_fd(void* runLoopPtr, int32_t fd, uint32_t events, ZawraFdWatchCallback callback, void* userdata);
bool zawra_wtf_run_loop_unwatch_fd(void* runLoopPtr, uint64_t watchId);
}

namespace WTF {

namespace {

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
constexpr const char kZrtSocketLogTag[] = "WTF::GSocketMonitor";

constexpr uint32_t kZrEventReadable = ZR_EVENT_READABLE;
constexpr uint32_t kZrEventWritable = ZR_EVENT_WRITABLE;
constexpr uint32_t kZrEventError = ZR_EVENT_ERROR;
constexpr uint32_t kZrEventHangup = ZR_EVENT_HANGUP;

void logSocketMessage(uint32_t level, const char* msg)
{
    if (!msg)
        return;
    zrt_log_write(level, kZrtSocketLogTag, sizeof(kZrtSocketLogTag) - 1, msg, std::strlen(msg));
    if (level >= ZRT_LOG_WARN)
        WTFLogAlways("%s: %s", kZrtSocketLogTag, msg);
}
#else
constexpr uint32_t kZrEventReadable = 1u;
constexpr uint32_t kZrEventWritable = 2u;
constexpr uint32_t kZrEventError = 4u;
constexpr uint32_t kZrEventHangup = 8u;
#endif

uint32_t ioConditionToZrMask(GIOCondition condition)
{
    uint32_t mask = 0;
    if (condition & G_IO_IN)
        mask |= kZrEventReadable;
    if (condition & G_IO_OUT)
        mask |= kZrEventWritable;
    if (condition & G_IO_ERR)
        mask |= kZrEventError;
    if (condition & (G_IO_HUP | G_IO_NVAL))
        mask |= kZrEventHangup;
    return mask;
}

GIOCondition zrMaskToIoCondition(uint32_t revents)
{
    unsigned condition = 0;
    if (revents & kZrEventReadable)
        condition |= G_IO_IN;
    if (revents & kZrEventWritable)
        condition |= G_IO_OUT;
    if (revents & kZrEventError)
        condition |= G_IO_ERR;
    if (revents & kZrEventHangup)
        condition |= G_IO_HUP;
    return static_cast<GIOCondition>(condition);
}

struct WatchEntry {
    GSocketMonitor* monitor { nullptr };
    RunLoop* runLoop { nullptr };
    uintptr_t token { 0 };
    uint64_t watchId { 0 };
    GRefPtr<GCancellable> cancellable;
    bool shouldCancelOnStop { false };
    std::shared_ptr<Function<gboolean(GIOCondition)>> callback;
    bool active { false };
    bool isExecutingCallback { false };
};

Lock& watchMapLock()
{
    static Lock lock;
    return lock;
}

HashMap<const GSocketMonitor*, std::shared_ptr<WatchEntry>>& activeWatches()
{
    static NeverDestroyed<HashMap<const GSocketMonitor*, std::shared_ptr<WatchEntry>>> map;
    return map;
}

HashMap<uintptr_t, std::shared_ptr<WatchEntry>>& watchesByToken()
{
    static NeverDestroyed<HashMap<uintptr_t, std::shared_ptr<WatchEntry>>> map;
    return map;
}

uintptr_t allocateWatchTokenLocked()
{
    static uintptr_t nextToken = 1;
    uintptr_t token = nextToken++;
    if (!token || nextToken == std::numeric_limits<uintptr_t>::max()) {
        if (!token)
            token = 1;
        nextToken = 1;
    }
    while (watchesByToken().contains(token)) {
        token = nextToken++;
        if (!token)
            token = 1;
    }
    return token;
}

void fdWatchCallback(int32_t, uint32_t revents, void* userdata)
{
    const uintptr_t token = reinterpret_cast<uintptr_t>(userdata);
    if (!token)
        return;

    std::shared_ptr<WatchEntry> entry;
    std::shared_ptr<Function<gboolean(GIOCondition)>> callbackToInvoke;
    GRefPtr<GCancellable> cancelledToFinish;
    std::shared_ptr<Function<gboolean(GIOCondition)>> callbackToDestroy;
    RunLoop* unwatchLoop = nullptr;
    uint64_t unwatchId = 0;
    bool shouldCancelOnStop = false;

    {
        Locker locker { watchMapLock() };
        auto it = watchesByToken().find(token);
        if (it == watchesByToken().end())
            return;

        entry = it->value;
        if (!entry || !entry->active || !entry->callback)
            return;

        if (entry->cancellable && g_cancellable_is_cancelled(entry->cancellable.get())) {
            unwatchLoop = entry->runLoop;
            unwatchId = entry->watchId;
            shouldCancelOnStop = entry->shouldCancelOnStop;
            cancelledToFinish = std::move(entry->cancellable);
            callbackToDestroy = std::move(entry->callback);
            entry->active = false;
            watchesByToken().remove(it);
            auto activeIt = activeWatches().find(entry->monitor);
            if (activeIt != activeWatches().end() && activeIt->value == entry)
                activeWatches().remove(activeIt);
        } else {
            entry->isExecutingCallback = true;
            callbackToInvoke = entry->callback;
        }
    }

    if (cancelledToFinish) {
        if (shouldCancelOnStop)
            g_cancellable_cancel(cancelledToFinish.get());
        if (unwatchId)
            zawra_wtf_run_loop_unwatch_fd(unwatchLoop, unwatchId);
        return;
    }

    const GIOCondition condition = zrMaskToIoCondition(revents);
    gboolean result = (*callbackToInvoke)(condition);
    callbackToInvoke.reset();

    {
        Locker locker { watchMapLock() };
        entry->isExecutingCallback = false;

        if (!entry->active) {
            // stop() (or a re-entrant start()) already deactivated and unwatched this entry.
            // Destroy the callback outside the lock since doing so may drop the last reference.
            callbackToDestroy = std::move(entry->callback);
        } else if (!result) {
            unwatchLoop = entry->runLoop;
            unwatchId = entry->watchId;
            shouldCancelOnStop = entry->shouldCancelOnStop;
            cancelledToFinish = std::move(entry->cancellable);
            callbackToDestroy = std::move(entry->callback);
            entry->active = false;
            watchesByToken().remove(entry->token);
            auto activeIt = activeWatches().find(entry->monitor);
            if (activeIt != activeWatches().end() && activeIt->value == entry)
                activeWatches().remove(activeIt);
        }
    }

    if (shouldCancelOnStop && cancelledToFinish)
        g_cancellable_cancel(cancelledToFinish.get());
    if (unwatchId)
        zawra_wtf_run_loop_unwatch_fd(unwatchLoop, unwatchId);
}

} // anonymous namespace

GSocketMonitor::~GSocketMonitor()
{
    bool isExecuting = m_isExecutingCallback;
    if (!isExecuting) {
        Locker locker { watchMapLock() };
        auto it = activeWatches().find(this);
        if (it != activeWatches().end() && it->value)
            isExecuting = it->value->isExecutingCallback;
    }
    RELEASE_ASSERT(!isExecuting);
    stop();
}

gboolean GSocketMonitor::socketSourceCallback(GSocket*, GIOCondition condition, GSocketMonitor* monitor)
{
    if (!monitor)
        return FALSE;

    if (monitor->m_cancellable && g_cancellable_is_cancelled(monitor->m_cancellable.get()))
        return FALSE;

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
        logSocketMessage(ZRT_LOG_ERROR, "GSocketMonitor::start() called with null GSocket");
#else
        WTFLogAlways("WTF::GSocketMonitor: start() called with null GSocket");
#endif
        return;
    }

    const int socketFd = g_socket_get_fd(socket);
    const uint32_t zrMask = ioConditionToZrMask(condition);
    if (socketFd < 0) {
        char buf[160];
        std::snprintf(buf, sizeof(buf), "GSocketMonitor::start() invalid socket fd=%d (condition=0x%x, zrMask=0x%x)",
            socketFd, static_cast<unsigned>(condition), zrMask);
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        logSocketMessage(ZRT_LOG_ERROR, buf);
#else
        WTFLogAlways("WTF::GSocketMonitor: %s", buf);
#endif
        return;
    }
    if (!zrMask) {
        char buf[160];
        std::snprintf(buf, sizeof(buf), "GSocketMonitor::start() empty ZR event mask for fd=%d (condition=0x%x)",
            socketFd, static_cast<unsigned>(condition));
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        logSocketMessage(ZRT_LOG_WARN, buf);
#else
        WTFLogAlways("WTF::GSocketMonitor: %s", buf);
#endif
    }

    GRefPtr<GCancellable> watchCancellable;
    bool shouldCancelOnStop = false;
    if (cancellable) {
        watchCancellable = cancellable;
        shouldCancelOnStop = false;
    } else {
        watchCancellable = adoptGRef(g_cancellable_new());
        if (!watchCancellable) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
            logSocketMessage(ZRT_LOG_ERROR, "g_cancellable_new() returned nullptr in GSocketMonitor::start()");
#else
            WTFLogAlways("WTF::GSocketMonitor: g_cancellable_new() returned nullptr in start()");
#endif
            return;
        }
        shouldCancelOnStop = true;
    }

    auto entry = std::make_shared<WatchEntry>();
    entry->monitor = this;
    entry->runLoop = &runLoop;
    entry->cancellable = watchCancellable;
    entry->shouldCancelOnStop = shouldCancelOnStop;
    entry->callback = std::make_shared<Function<gboolean(GIOCondition)>>(std::move(callback));
    entry->active = true;

    uintptr_t token = 0;
    {
        Locker locker { watchMapLock() };
        token = allocateWatchTokenLocked();
        entry->token = token;
        watchesByToken().set(token, entry);
        activeWatches().set(this, entry);
        m_cancellable = watchCancellable;
        m_shouldCancelOnStop = shouldCancelOnStop;
    }

    const uint64_t watchId = zawra_wtf_run_loop_watch_fd(&runLoop, socketFd, zrMask, fdWatchCallback, reinterpret_cast<void*>(token));
    if (!watchId) {
        char buf[192];
        std::snprintf(buf, sizeof(buf), "zawra_wtf_run_loop_watch_fd(fd=%d, condition=0x%x, zrMask=0x%x) failed (returned 0)",
            socketFd, static_cast<unsigned>(condition), zrMask);
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        logSocketMessage(ZRT_LOG_ERROR, buf);
#else
        WTFLogAlways("WTF::GSocketMonitor: %s", buf);
#endif
        std::shared_ptr<Function<gboolean(GIOCondition)>> callbackToDestroy;
        GRefPtr<GCancellable> cancellableToFinish;
        {
            Locker locker { watchMapLock() };
            entry->active = false;
            watchesByToken().remove(token);
            auto activeIt = activeWatches().find(this);
            if (activeIt != activeWatches().end() && activeIt->value == entry) {
                activeWatches().remove(activeIt);
                m_cancellable = nullptr;
            }
            cancellableToFinish = std::move(entry->cancellable);
            callbackToDestroy = std::move(entry->callback);
        }
        if (shouldCancelOnStop && cancellableToFinish)
            g_cancellable_cancel(cancellableToFinish.get());
        return;
    }

    bool shouldUnwatchImmediately = false;
    {
        Locker locker { watchMapLock() };
        if (entry->active)
            entry->watchId = watchId;
        else
            shouldUnwatchImmediately = true;
    }
    if (shouldUnwatchImmediately)
        zawra_wtf_run_loop_unwatch_fd(&runLoop, watchId);
}

void GSocketMonitor::stop()
{
    RunLoop* unwatchLoop = nullptr;
    uint64_t unwatchId = 0;
    bool shouldCancelOnStop = false;
    GRefPtr<GCancellable> cancellableToFinish;
    std::shared_ptr<Function<gboolean(GIOCondition)>> callbackToDestroy;

    {
        Locker locker { watchMapLock() };
        auto it = activeWatches().find(this);
        if (it == activeWatches().end())
            return;

        std::shared_ptr<WatchEntry> entry = std::move(it->value);
        activeWatches().remove(it);
        m_cancellable = nullptr;

        if (entry) {
            watchesByToken().remove(entry->token);
            entry->active = false;
            unwatchLoop = entry->runLoop;
            unwatchId = entry->watchId;
            shouldCancelOnStop = entry->shouldCancelOnStop;
            cancellableToFinish = std::move(entry->cancellable);
            // Don't destroy the callback while it's still executing on the stack.
            if (!entry->isExecutingCallback)
                callbackToDestroy = std::move(entry->callback);
        }
    }

    if (shouldCancelOnStop && cancellableToFinish)
        g_cancellable_cancel(cancellableToFinish.get());
    if (unwatchId)
        zawra_wtf_run_loop_unwatch_fd(unwatchLoop, unwatchId);
}

} // namespace WTF
