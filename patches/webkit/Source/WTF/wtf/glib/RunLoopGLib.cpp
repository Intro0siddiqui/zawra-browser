/*
 * Copyright (C) 2010 Apple Inc. All rights reserved.
 * Portions Copyright (c) 2010 Motorola Mobility, Inc. All rights reserved.
 * Copyright (C) 2025 Igalia S.L.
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
#include "Compiler.h"
#include <wtf/RunLoop.h>

#include <glib.h>
#include <wtf/BubbleSort.h>
#include <wtf/MainThread.h>
#include <wtf/SafeStrerror.h>
#include <wtf/glib/ActivityObserver.h>
#include <wtf/glib/RunLoopSourcePriority.h>

#if HAVE(TIMERFD)
#include <sys/timerfd.h>
#include <time.h>
#include <unistd.h>
#include <wtf/SystemTracing.h>
#endif

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <limits>
#include <wtf/HashMap.h>
#include <wtf/NeverDestroyed.h>

#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP) && !defined(ZAWRA_USE_ZRUNTIME_LOOP)
#error "ZAWRA_USE_PURE_ZRUNTIME_LOOP requires ZAWRA_USE_ZRUNTIME_LOOP to be enabled"
#endif

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
#include <cstdio>
#include <cstring>
#include <memory>
#include <wtf/Vector.h>
#include <z_runtime.h>
#endif

namespace WTF {

namespace {
constexpr int32_t kNoCycleTimeoutOverride = std::numeric_limits<int32_t>::min();
thread_local int32_t g_cycleTimeoutOverride = kNoCycleTimeoutOverride;

struct ScopedCycleTimeout {
    int32_t prev;
    explicit ScopedCycleTimeout(int32_t timeoutMs)
        : prev(g_cycleTimeoutOverride)
    {
        g_cycleTimeoutOverride = (timeoutMs < 0) ? -1 : timeoutMs;
    }
    ~ScopedCycleTimeout()
    {
        g_cycleTimeoutOverride = prev;
    }
};
} // anonymous namespace

extern "C" {
typedef void (*ZawraFdWatchCallback)(int32_t fd, uint32_t revents, void* userdata);
}

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
namespace {

constexpr const char kZrtLogTag[] = "WTF::RunLoopGLib";
constexpr uint64_t kZrtFirstWatchToken = 0x8000000000000001ULL;

void zrtLog(uint32_t level, const char* msg)
{
    if (!msg)
        return;
    zrt_log_write(level, kZrtLogTag, sizeof(kZrtLogTag) - 1, msg, std::strlen(msg));
    if (level >= ZRT_LOG_WARN)
        LOG_ERROR("%s: %s", kZrtLogTag, msg);
}

uint32_t pollEventsToZrMask(gushort events)
{
    uint32_t mask = 0;
    if (events & G_IO_IN)
        mask |= ZR_EVENT_READABLE;
    if (events & G_IO_OUT)
        mask |= ZR_EVENT_WRITABLE;
    return mask;
}

gushort zrMaskToPollRevents(uint32_t events, gushort requested)
{
    gushort revents = 0;
    if ((events & ZR_EVENT_READABLE) && (requested & G_IO_IN))
        revents |= G_IO_IN;
    if ((events & ZR_EVENT_WRITABLE) && (requested & G_IO_OUT))
        revents |= G_IO_OUT;
    if (events & ZR_EVENT_ERROR)
        revents |= G_IO_ERR;
    if (events & ZR_EVENT_HANGUP)
        revents |= G_IO_HUP;
    return revents;
}

gushort zrMaskToPollEvents(uint32_t mask)
{
    gushort events = 0;
    if (mask & ZR_EVENT_READABLE)
        events |= G_IO_IN;
    if (mask & ZR_EVENT_WRITABLE)
        events |= G_IO_OUT;
    if (mask & ZR_EVENT_ERROR)
        events |= G_IO_ERR;
    if (mask & ZR_EVENT_HANGUP)
        events |= G_IO_HUP;
    return events;
}

uint32_t pollReventsToZrMask(gushort revents)
{
    uint32_t mask = 0;
    if (revents & G_IO_IN)
        mask |= ZR_EVENT_READABLE;
    if (revents & G_IO_OUT)
        mask |= ZR_EVENT_WRITABLE;
    if (revents & G_IO_ERR)
        mask |= ZR_EVENT_ERROR;
    if (revents & (G_IO_HUP | G_IO_NVAL))
        mask |= ZR_EVENT_HANGUP;
    return mask;
}

gint64 zrtMonotonicTimeUs()
{
    uint64_t ns = zr_clock_now_ns();
    if (ns == 0)
        zrtLog(ZRT_LOG_WARN, "zr_clock_now_ns() returned 0; monotonic clock may be unavailable");
    return static_cast<gint64>(ns / 1000ULL);
}

struct ZrtRunLoopState {
    struct FdWatch {
        uint64_t id { 0 };
        int32_t fd { -1 };
        uint32_t events { 0 };
        ZawraFdWatchCallback callback { nullptr };
        void* userdata { nullptr };
    };

    struct PendingFdWatchCallback {
        uint64_t watchId { 0 };
        int32_t fd { -1 };
        uint32_t revents { 0 };
        ZawraFdWatchCallback callback { nullptr };
        void* userdata { nullptr };
    };

    std::shared_ptr<ZrLoop> loop;
    uint64_t nextToken { 1 };
    HashMap<int, uint64_t> fdTokens;
    HashMap<int, uint32_t> fdMasks;
    HashMap<uint64_t, FdWatch> fdWatches;
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    std::atomic<bool> workPending { false };
#else
    Vector<std::pair<int, gushort>> lastPollFDs;
#endif
    bool pollSyncDirty { true };

    ZrtRunLoopState()
        : loop(zr_loop_create(), [](ZrLoop* raw) {
            if (raw)
                zr_loop_destroy(raw);
        })
    {
        if (!loop) {
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
            zrtLog(ZRT_LOG_ERROR, "zr_loop_create() returned nullptr in pure z-runtime mode");
#else
            zrtLog(ZRT_LOG_ERROR, "zr_loop_create() returned nullptr; falling back to GLib poll");
#endif
        }
    }

    ~ZrtRunLoopState()
    {
        fdWatches.clear();
        loop.reset();
    }

    uint64_t allocateToken()
    {
        uint64_t token = nextToken++;
        if (token == 0 || token >= (kZrtFirstWatchToken - 1)) {
            nextToken = 2;
            token = 1;
        }
        return token;
    }

    static uint64_t allocateWatchToken()
    {
        static std::atomic<uint64_t> nextWatchToken { kZrtFirstWatchToken };
        uint64_t token = nextWatchToken.fetch_add(1, std::memory_order_relaxed);
        if (token < kZrtFirstWatchToken || token == std::numeric_limits<uint64_t>::max()) {
            uint64_t expected = token + 1;
            nextWatchToken.compare_exchange_strong(expected, kZrtFirstWatchToken + 1, std::memory_order_relaxed);
            token = kZrtFirstWatchToken;
        }
        return token;
    }

    uint32_t combinedWatchMaskForFd(int32_t fd, uint64_t* outWatchToken = nullptr) const
    {
        uint32_t mask = 0;
        uint64_t chosenToken = 0;
        for (const auto& entry : fdWatches) {
            if (entry.value.fd == fd) {
                mask |= entry.value.events;
                if (!chosenToken)
                    chosenToken = entry.key;
            }
        }
        if (outWatchToken)
            *outWatchToken = chosenToken;
        return mask;
    }

    uint64_t addFdWatch(int32_t fd, uint32_t events, ZawraFdWatchCallback callback, void* userdata)
    {
        if (!loop || fd < 0 || !callback || events == 0) {
            char buf[192];
            std::snprintf(buf, sizeof(buf), "addFdWatch rejected invalid args: loop=%d fd=%d events=0x%x hasCallback=%d",
                loop ? 1 : 0, fd, events, callback ? 1 : 0);
            zrtLog(ZRT_LOG_ERROR, buf);
            return 0;
        }

        uint64_t watchId = allocateWatchToken();
        uint32_t desiredMask = events | combinedWatchMaskForFd(fd);
        auto existingMask = fdMasks.find(fd);
        if (existingMask != fdMasks.end())
            desiredMask |= existingMask->value;

        auto existingToken = fdTokens.find(fd);
        if (existingToken != fdTokens.end()) {
            if (!zr_loop_mod_fd(loop.get(), fd, watchId, desiredMask)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_mod_fd(fd=%d, token=%llu, mask=0x%x) failed in addFdWatch",
                    fd, static_cast<unsigned long long>(watchId), desiredMask);
                zrtLog(ZRT_LOG_ERROR, buf);
                return 0;
            }
        } else {
            if (!zr_loop_add_fd(loop.get(), fd, watchId, desiredMask)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_add_fd(fd=%d, token=%llu, mask=0x%x) failed in addFdWatch",
                    fd, static_cast<unsigned long long>(watchId), desiredMask);
                zrtLog(ZRT_LOG_ERROR, buf);
                return 0;
            }
        }

        fdTokens.set(fd, watchId);
        fdMasks.set(fd, desiredMask);
        fdWatches.set(watchId, FdWatch { watchId, fd, events, callback, userdata });
        pollSyncDirty = true;
        return watchId;
    }

    bool removeFdWatch(uint64_t watchId)
    {
        auto it = fdWatches.find(watchId);
        if (it == fdWatches.end())
            return false;

        int32_t fd = it->value.fd;
        fdWatches.remove(it);
        pollSyncDirty = true;

        if (!loop)
            return true;

        uint64_t remainingToken = 0;
        uint32_t remainingMask = combinedWatchMaskForFd(fd, &remainingToken);
        if (remainingToken) {
            if (!zr_loop_mod_fd(loop.get(), fd, remainingToken, remainingMask)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_mod_fd(fd=%d, token=%llu, mask=0x%x) failed in removeFdWatch; invalidating cached mask",
                    fd, static_cast<unsigned long long>(remainingToken), remainingMask);
                zrtLog(ZRT_LOG_WARN, buf);
                fdMasks.remove(fd);
            } else {
                fdTokens.set(fd, remainingToken);
                fdMasks.set(fd, remainingMask);
            }
        } else {
            if (!zr_loop_remove_fd(loop.get(), fd)) {
                char buf[160];
                std::snprintf(buf, sizeof(buf), "zr_loop_remove_fd(fd=%d) returned false in removeFdWatch; retaining tracking for retry", fd);
                zrtLog(ZRT_LOG_WARN, buf);
            } else {
                fdTokens.remove(fd);
                fdMasks.remove(fd);
            }
        }
        return true;
    }

#if !defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    bool syncPollFDs(const GPollFD* pollFDs, gint numFDs)
    {
        if (!loop)
            return false;

        // Fast path: skip HashMap/Vector heap allocations when the GLib GPollFD set
        // and registered fdWatches are unchanged since the previous loop iteration.
        if (!pollSyncDirty && numFDs >= 0 && static_cast<size_t>(numFDs) == lastPollFDs.size()) {
            bool unchanged = true;
            for (gint i = 0; i < numFDs; ++i) {
                if (lastPollFDs[static_cast<size_t>(i)].first != pollFDs[i].fd
                    || lastPollFDs[static_cast<size_t>(i)].second != pollFDs[i].events) {
                    unchanged = false;
                    break;
                }
            }
            if (unchanged)
                return true;
        }

        HashMap<int, uint32_t> desiredFDs;
        for (gint i = 0; i < numFDs; ++i) {
            int fd = pollFDs[i].fd;
            if (fd < 0)
                continue;
            uint32_t mask = pollEventsToZrMask(pollFDs[i].events);
            auto addResult = desiredFDs.add(fd, mask);
            if (!addResult.isNewEntry)
                addResult.iterator->value |= mask;
        }
        for (const auto& entry : fdWatches) {
            if (!entry.value.callback || entry.value.events == 0)
                continue;
            auto addResult = desiredFDs.add(entry.value.fd, entry.value.events);
            if (!addResult.isNewEntry)
                addResult.iterator->value |= entry.value.events;
        }

        Vector<int> staleFDs;
        for (const auto& entry : fdTokens) {
            if (!desiredFDs.contains(entry.key))
                staleFDs.append(entry.key);
        }
        for (int staleFd : staleFDs) {
            if (!zr_loop_remove_fd(loop.get(), staleFd)) {
                char buf[160];
                std::snprintf(buf, sizeof(buf), "zr_loop_remove_fd(fd=%d) returned false; retaining tracking for retry", staleFd);
                zrtLog(ZRT_LOG_WARN, buf);
            } else {
                fdTokens.remove(staleFd);
                fdMasks.remove(staleFd);
            }
        }

        for (const auto& entry : desiredFDs) {
            int fd = entry.key;
            uint32_t mask = entry.value;
            uint64_t watchToken = 0;
            combinedWatchMaskForFd(fd, &watchToken);
            auto existingToken = fdTokens.find(fd);
            if (existingToken != fdTokens.end()) {
                uint64_t desiredToken = watchToken ? watchToken : existingToken->value;
                auto existingMask = fdMasks.find(fd);
                if (existingMask == fdMasks.end() || existingMask->value != mask || existingToken->value != desiredToken) {
                    if (!zr_loop_mod_fd(loop.get(), fd, desiredToken, mask)) {
                        char buf[192];
                        std::snprintf(buf, sizeof(buf), "zr_loop_mod_fd(fd=%d, token=%llu, mask=0x%x) returned false",
                            fd, static_cast<unsigned long long>(desiredToken), mask);
                        zrtLog(ZRT_LOG_ERROR, buf);
                        return false;
                    }
                    fdTokens.set(fd, desiredToken);
                    fdMasks.set(fd, mask);
                }
            } else {
                uint64_t token = watchToken ? watchToken : allocateToken();
                if (!zr_loop_add_fd(loop.get(), fd, token, mask)) {
                    char buf[192];
                    std::snprintf(buf, sizeof(buf), "zr_loop_add_fd(fd=%d, token=%llu, mask=0x%x) returned false",
                        fd, static_cast<unsigned long long>(token), mask);
                    zrtLog(ZRT_LOG_ERROR, buf);
                    return false;
                }
                fdTokens.set(fd, token);
                fdMasks.set(fd, mask);
            }
        }

        lastPollFDs.clear();
        if (numFDs > 0) {
            lastPollFDs.reserveCapacity(static_cast<size_t>(numFDs));
            for (gint i = 0; i < numFDs; ++i)
                lastPollFDs.append({ pollFDs[i].fd, pollFDs[i].events });
        }
        pollSyncDirty = false;
        return true;
    }
#endif // !defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
};

Lock& zrtStateLock()
{
    static Lock lock;
    return lock;
}

HashMap<const RunLoop*, std::unique_ptr<ZrtRunLoopState>>& zrtLoopStates()
{
    static NeverDestroyed<HashMap<const RunLoop*, std::unique_ptr<ZrtRunLoopState>>> states;
    return states;
}

ZrtRunLoopState* createZrtStateForLoop(const RunLoop* runLoop)
{
    Locker locker { zrtStateLock() };
    auto state = std::make_unique<ZrtRunLoopState>();
    auto* rawState = state.get();
    zrtLoopStates().set(runLoop, std::move(state));
    return rawState;
}

void destroyZrtStateForLoop(const RunLoop* runLoop)
{
    Locker locker { zrtStateLock() };
    zrtLoopStates().remove(runLoop);
}

std::shared_ptr<ZrLoop> zrtLoopHandleFor(const RunLoop* runLoop)
{
    Locker locker { zrtStateLock() };
    auto* state = zrtLoopStates().get(runLoop);
    return state ? state->loop : nullptr;
}

#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
struct PureTimerState {
    Lock lock;
    RunLoop::TimerBase* timer { nullptr };
    void (*fireFn)(RunLoop::TimerBase*) { nullptr };
    RefPtr<RunLoop> runLoop;
    ASCIILiteral description;
    uint64_t zrtTimerId { 0 };
    uint64_t generation { 0 };
    int32_t priority { RunLoopSourcePriority::RunLoopTimer };
    gint64 readyTimeUs { -1 };
    bool active { false };
    bool destroyed { false };
    bool isRepeating { false };
    Seconds interval { };
};

struct PureTimerCallbackEntry {
    std::shared_ptr<PureTimerState> state;
    uint64_t generation { 0 };
};

// Lock order: pureTimerLock() -> PureTimerState::lock (never reverse).
Lock& pureTimerLock()
{
    static Lock lock;
    return lock;
}

HashMap<const RunLoop::TimerBase*, std::shared_ptr<PureTimerState>>& pureTimerStates()
{
    static NeverDestroyed<HashMap<const RunLoop::TimerBase*, std::shared_ptr<PureTimerState>>> states;
    return states;
}

HashMap<uint64_t, PureTimerCallbackEntry>& pureTimerCallbacks()
{
    static NeverDestroyed<HashMap<uint64_t, PureTimerCallbackEntry>> callbacks;
    return callbacks;
}

std::shared_ptr<PureTimerState> pureTimerStateFor(const RunLoop::TimerBase* timer)
{
    Locker locker { pureTimerLock() };
    return pureTimerStates().get(timer);
}

static void onPureZrtTimerFired(uint64_t timerId, void*)
{
    std::shared_ptr<PureTimerState> state;
    uint64_t expectedGeneration = 0;
    {
        Locker registryLocker { pureTimerLock() };
        auto it = pureTimerCallbacks().find(timerId);
        if (it == pureTimerCallbacks().end())
            return;
        state = it->value.state;
        expectedGeneration = it->value.generation;
    }

    if (!state)
        return;

    RunLoop::TimerBase* timer = nullptr;
    void (*fireFn)(RunLoop::TimerBase*) = nullptr;
    RefPtr<RunLoop> runLoop;
    const char* name = nullptr;
    bool needsZeroIntervalRearm = false;
    int32_t rearmPriority = RunLoopSourcePriority::RunLoopTimer;

    {
        Locker registryLocker { pureTimerLock() };
        Locker stateLocker { state->lock };
        if (state->destroyed || !state->active || state->generation != expectedGeneration || state->zrtTimerId != timerId) {
            pureTimerCallbacks().remove(timerId);
            return;
        }
        timer = state->timer;
        fireFn = state->fireFn;
        runLoop = state->runLoop;
        name = state->description.characters();

        if (state->isRepeating && state->interval > 0_s) {
            gint64 nowUs = zrtMonotonicTimeUs();
            gint64 intervalUs = state->interval.microsecondsAs<gint64>();
            state->readyTimeUs = nowUs + std::min<gint64>(G_MAXINT64 - nowUs, intervalUs);
        } else if (state->isRepeating) {
            needsZeroIntervalRearm = true;
            rearmPriority = state->priority;
            state->zrtTimerId = 0;
            state->readyTimeUs = 0;
            pureTimerCallbacks().remove(timerId);
        } else {
            state->active = false;
            state->readyTimeUs = -1;
            state->zrtTimerId = 0;
            pureTimerCallbacks().remove(timerId);
        }
    }

    if (!timer || !fireFn || !runLoop)
        return;

    // RunLoop::notifyEvent is private in RunLoop.h; fire directly here to avoid
    // modifying RunLoop.h (which invalidates all WebKit TUs).
    (void)name;
    fireFn(timer);

    if (needsZeroIntervalRearm) {
        std::shared_ptr<ZrLoop> zrtLoop = zrtLoopHandleFor(runLoop.get());
        if (!zrtLoop)
            return;
        Locker registryLocker { pureTimerLock() };
        Locker stateLocker { state->lock };
        if (state->destroyed || !state->active || !state->isRepeating || state->generation != expectedGeneration || state->zrtTimerId != 0)
            return;
        uint64_t nextTimerId = zr_loop_add_timer_ex(zrtLoop.get(), 0, 0, rearmPriority, onPureZrtTimerFired, nullptr);
        if (!nextTimerId) {
            char buf[192];
            std::snprintf(buf, sizeof(buf), "zr_loop_add_timer_ex(0, 0) failed re-arming repeating timer '%s'", name ? name : "<unnamed>");
            zrtLog(ZRT_LOG_ERROR, buf);
            state->active = false;
            state->readyTimeUs = -1;
            return;
        }
        state->zrtTimerId = nextTimerId;
        state->readyTimeUs = 0;
        pureTimerCallbacks().set(nextTimerId, PureTimerCallbackEntry { state, expectedGeneration });
        if (!zr_loop_wake(zrtLoop.get()))
            zrtLog(ZRT_LOG_ERROR, "zr_loop_wake() returned false re-arming zero-interval repeating timer");
    }
}
#endif // defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)

} // anonymous namespace
#endif // defined(ZAWRA_USE_ZRUNTIME_LOOP)

typedef struct {
    GSource source;
    RunLoop* runLoop;
#if HAVE(TIMERFD)
    int timerFd;
    struct itimerspec timerFdSpec;
#endif
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    uint64_t zrtTimerId;
#endif
} RunLoopSource;

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
static void onZrtTimerFired(uint64_t timerId, void* userdata)
{
    auto* source = static_cast<GSource*>(userdata);
    if (!source || g_source_is_destroyed(source))
        return;
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(source);
    if (runLoopSource.zrtTimerId == timerId)
        runLoopSource.zrtTimerId = 0;
    g_source_set_ready_time(source, 0);
}
#endif

GSourceFuncs RunLoop::s_runLoopSourceFunctions = {
    // prepare
#if HAVE(TIMERFD)
    [](GSource* source, int* timeout) -> gboolean {
        auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(source);

        *timeout = -1;

        if (runLoopSource.timerFd > -1) {
            struct itimerspec timerFdSpec = { };
            int64_t readyTime = g_source_get_ready_time(source);

            if (readyTime > -1) {
                timerFdSpec.it_value.tv_sec = readyTime / G_USEC_PER_SEC;
                timerFdSpec.it_value.tv_nsec = (readyTime % G_USEC_PER_SEC) * 1000L;
            }

            if (timerFdSpec.it_interval.tv_sec != runLoopSource.timerFdSpec.it_interval.tv_sec
                || timerFdSpec.it_interval.tv_nsec != runLoopSource.timerFdSpec.it_interval.tv_nsec
                || timerFdSpec.it_value.tv_sec != runLoopSource.timerFdSpec.it_value.tv_sec
                || timerFdSpec.it_value.tv_nsec != runLoopSource.timerFdSpec.it_value.tv_nsec) {
                runLoopSource.timerFdSpec = timerFdSpec;
                timerfd_settime(runLoopSource.timerFd, TFD_TIMER_ABSTIME, &runLoopSource.timerFdSpec, nullptr);
            }
        }
        return FALSE;
    },
#else
    nullptr,
#endif
    nullptr, // check
    // dispatch
    [](GSource* source, GSourceFunc callback, gpointer userData) -> gboolean
    {
        gint64 readyTime = g_source_get_ready_time(source);
        if (readyTime == -1)
            return G_SOURCE_CONTINUE;

#if HAVE(TIMERFD) && USE(SYSPROF_CAPTURE)
        static const bool shouldEnableSourceDispatchSignposts = ([]() -> bool {
            bool shouldEnableSignposts = false;
            if (const char* envString = getenv("WEBKIT_ENABLE_SOURCE_DISPATCH_SIGNPOSTS")) {
                auto envStringView = StringView::fromLatin1(envString);
                if (envStringView == "1"_s)
                    shouldEnableSignposts = true;
            }
            return shouldEnableSignposts;
        })();

        if (shouldEnableSourceDispatchSignposts && readyTime > 0) {
            gint64 lateness = g_get_monotonic_time() - readyTime;
            WTFEmitSignpost(source, RunLoopSourceDispatch, "[%s] lateness=%" G_GINT64_FORMAT "µs", g_source_get_name(source), lateness);
        }
#endif

        g_source_set_ready_time(source, -1);
        const char* name = g_source_get_name(source);
        auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(source);
        runLoopSource.runLoop->notifyEvent(RunLoop::Event::WillDispatch, name);
        auto returnValue = callback(userData);
        runLoopSource.runLoop->notifyEvent(RunLoop::Event::DidDispatch, name);
        return returnValue;
    },
    // finalize
#if HAVE(TIMERFD)
    [](GSource* source) -> void {
        auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(source);
        if (runLoopSource.timerFd > -1) {
            close(runLoopSource.timerFd);
            runLoopSource.timerFd = -1;
        }
    },
#else
    nullptr,
#endif
    nullptr, // closure_callback
    nullptr, // closure_marshall
};

RunLoop::RunLoop()
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    createZrtStateForLoop(this);
#else
    m_mainContext = g_main_context_get_thread_default();
    if (!m_mainContext)
        m_mainContext = isMainThread() ? g_main_context_default() : adoptGRef(g_main_context_new());
    ASSERT(m_mainContext);

    m_source = adoptGRef(g_source_new(&RunLoop::s_runLoopSourceFunctions, sizeof(RunLoopSource)));
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(m_source.get());
    runLoopSource.runLoop = this;
#if HAVE(TIMERFD)
    runLoopSource.timerFd = -1;
#endif
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    runLoopSource.zrtTimerId = 0;
    createZrtStateForLoop(this);
#endif
    g_source_set_priority(m_source.get(), RunLoopSourcePriority::RunLoopDispatcher);
    g_source_set_name(m_source.get(), "[WebKit] RunLoop work");
    g_source_set_can_recurse(m_source.get(), TRUE);
    g_source_set_callback(m_source.get(), [](gpointer userData) -> gboolean {
        static_cast<RunLoop*>(userData)->performWork();
        return G_SOURCE_CONTINUE;
    }, this, nullptr);
    if (!g_source_attach(m_source.get(), m_mainContext.get()))
        LOG_ERROR("RunLoop::RunLoop() - g_source_attach() failed for RunLoop work source");
#endif
}

RunLoop::~RunLoop()
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    destroyZrtStateForLoop(this);
#else
    g_source_destroy(m_source.get());
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    destroyZrtStateForLoop(this);
#endif
#endif
    m_shouldStop = true;
}

void RunLoop::runGLibMainLoopIteration(MayBlock mayBlock)
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    gint timeoutInMilliseconds = -1;
    if (mayBlock == MayBlock::No)
        timeoutInMilliseconds = 0;
    else if (g_cycleTimeoutOverride > 0)
        timeoutInMilliseconds = g_cycleTimeoutOverride;

    bool workAlreadyPending = false;
    std::shared_ptr<ZrLoop> pollLoop;
    size_t eventCapacity = 16;
    Vector<ZrtRunLoopState::PendingFdWatchCallback> pendingWatchCallbacks;
    {
        Locker locker { zrtStateLock() };
        if (auto* zrtState = zrtLoopStates().get(this)) {
            workAlreadyPending = zrtState->workPending.load(std::memory_order_acquire);
            if (workAlreadyPending)
                timeoutInMilliseconds = 0;
            if (zrtState->loop) {
                pollLoop = zrtState->loop;
                eventCapacity = std::max<size_t>(zrtState->fdWatches.size(), 16);
            }
        }
    }

    notifyActivity(Activity::BeforeWaiting);

    if (pollLoop) {
        Vector<ZrReadyEvent> readyEvents;
        readyEvents.resize(eventCapacity);
        int32_t readyCount = zr_loop_poll(pollLoop.get(), readyEvents.mutableSpan().data(), readyEvents.size(), timeoutInMilliseconds);
        if (readyCount < 0) {
            static std::atomic<uint32_t> pollErrorCount { 0 };
            const uint32_t count = ++pollErrorCount;
            const int savedErrno = errno;
            if (count <= 5 || (count % 10000) == 0) {
                char buf[256];
                std::snprintf(buf, sizeof(buf), "zr_loop_poll(pure, timeoutMs=%d) failed with rc=%d errno=%d (%s) [count=%u]",
                    timeoutInMilliseconds, readyCount, savedErrno, safeStrerror(savedErrno).data(), count);
                zrtLog(ZRT_LOG_ERROR, buf);
            }
            if (savedErrno == EBADF || savedErrno == EINVAL)
                m_shouldStop = true;
            else
                usleep(10000);
        } else if (readyCount > 0) {
            Locker locker { zrtStateLock() };
            if (auto* zrtState = zrtLoopStates().get(this)) {
                for (int32_t r = 0; r < readyCount; ++r) {
                    const auto& ev = readyEvents[r];
                    bool matched = false;
                    for (const auto& entry : zrtState->fdWatches) {
                        if (entry.value.fd != ev.fd || !entry.value.callback)
                            continue;
                        matched = true;
                        if (((entry.value.events | ZR_EVENT_ERROR | ZR_EVENT_HANGUP) & ev.events) == 0)
                            continue;
                        pendingWatchCallbacks.append(ZrtRunLoopState::PendingFdWatchCallback {
                            entry.key,
                            entry.value.fd,
                            ev.events,
                            entry.value.callback,
                            entry.value.userdata,
                        });
                    }
                    if (!matched) {
                        char buf[192];
                        std::snprintf(buf, sizeof(buf), "zr_loop_poll(pure) returned orphan fd=%d events=0x%x; removing stale fd",
                            ev.fd, ev.events);
                        zrtLog(ZRT_LOG_WARN, buf);
                        if (!zr_loop_remove_fd(pollLoop.get(), ev.fd)) {
                            char errBuf[192];
                            std::snprintf(errBuf, sizeof(errBuf), "zr_loop_remove_fd(fd=%d) returned false during orphan reap (errno=%d %s)",
                                ev.fd, errno, safeStrerror(errno).data());
                            zrtLog(ZRT_LOG_ERROR, errBuf);
                        } else {
                            zrtState->fdTokens.remove(ev.fd);
                            zrtState->fdMasks.remove(ev.fd);
                            zrtState->pollSyncDirty = true;
                        }
                    }
                }
            }
        }
    } else {
        zrtLog(ZRT_LOG_ERROR, "runGLibMainLoopIteration(pure): ZrtRunLoopState loop handle is null");
    }

    notifyActivity(Activity::AfterWaiting);

    for (const auto& pending : pendingWatchCallbacks) {
        bool stillRegistered = false;
        {
            Locker locker { zrtStateLock() };
            if (auto* zrtState = zrtLoopStates().get(this))
                stillRegistered = zrtState->fdWatches.contains(pending.watchId);
        }
        if (stillRegistered && pending.callback) {
            notifyEvent(Event::WillDispatch, "[Zawra] fd watch");
            pending.callback(pending.fd, pending.revents, pending.userdata);
            notifyEvent(Event::DidDispatch, "[Zawra] fd watch");
        }
    }

    bool shouldPerformWork = false;
    {
        Locker locker { zrtStateLock() };
        if (auto* zrtState = zrtLoopStates().get(this))
            shouldPerformWork = zrtState->workPending.exchange(false, std::memory_order_acq_rel);
    }
    if (shouldPerformWork) {
        notifyEvent(Event::WillDispatch, "[WebKit] RunLoop work");
        performWork();
        notifyEvent(Event::DidDispatch, "[WebKit] RunLoop work");
    }
#else
    gint maxPriority = 0;
    g_main_context_prepare(m_mainContext.get(), &maxPriority);

    m_pollFDs.resize(s_pollFDsCapacity);

    gint timeoutInMilliseconds = 0;
    gint numFDs = 0;
    while ((numFDs = g_main_context_query(m_mainContext.get(), maxPriority, &timeoutInMilliseconds, m_pollFDs.mutableSpan().data(), m_pollFDs.size())) > static_cast<int>(m_pollFDs.size()))
        m_pollFDs.grow(numFDs);

    if (mayBlock == MayBlock::No)
        timeoutInMilliseconds = 0;
    else if (g_cycleTimeoutOverride > 0)
        timeoutInMilliseconds = (timeoutInMilliseconds < 0) ? g_cycleTimeoutOverride : std::min<gint>(timeoutInMilliseconds, g_cycleTimeoutOverride);

    notifyActivity(Activity::BeforeWaiting);

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    bool hasFdWatches = false;
    {
        Locker locker { zrtStateLock() };
        if (auto* zrtState = zrtLoopStates().get(this))
            hasFdWatches = !zrtState->fdWatches.isEmpty();
    }
    Vector<ZrtRunLoopState::PendingFdWatchCallback> pendingWatchCallbacks;
#endif

    if (numFDs || timeoutInMilliseconds
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        || hasFdWatches
#endif
    ) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        bool polledWithZrt = false;
        std::shared_ptr<ZrLoop> pollLoop;
        size_t eventCapacity = 16;
        {
            Locker locker { zrtStateLock() };
            if (auto* zrtState = zrtLoopStates().get(this); zrtState && zrtState->loop) {
                for (gint i = 0; i < numFDs; ++i)
                    m_pollFDs[i].revents = 0;
                if (zrtState->syncPollFDs(m_pollFDs.mutableSpan().data(), numFDs)) {
                    pollLoop = zrtState->loop;
                    eventCapacity = std::max<size_t>(
                        std::max<size_t>(static_cast<size_t>(std::max<gint>(numFDs, 0)), zrtState->fdWatches.size()),
                        16);
                }
            }
        }
        if (pollLoop) {
            Vector<ZrReadyEvent> readyEvents;
            readyEvents.resize(eventCapacity);
            int32_t readyCount = zr_loop_poll(pollLoop.get(), readyEvents.mutableSpan().data(), readyEvents.size(), timeoutInMilliseconds);
            if (readyCount < 0) {
                char buf[256];
                std::snprintf(buf, sizeof(buf), "zr_loop_poll(numFDs=%d, timeoutMs=%d) failed with rc=%d errno=%d (%s); falling back to GLib poll",
                    numFDs, timeoutInMilliseconds, readyCount, errno, safeStrerror(errno).data());
                zrtLog(ZRT_LOG_ERROR, buf);
            } else {
                Vector<bool> matchedEvents(static_cast<size_t>(readyCount));
                for (int32_t r = 0; r < readyCount; ++r) {
                    const auto& ev = readyEvents[r];
                    for (gint i = 0; i < numFDs; ++i) {
                        if (m_pollFDs[i].fd == ev.fd) {
                            m_pollFDs[i].revents |= zrMaskToPollRevents(ev.events, m_pollFDs[i].events);
                            matchedEvents[static_cast<size_t>(r)] = true;
                        }
                    }
                }
                {
                    Locker locker { zrtStateLock() };
                    if (auto* zrtState = zrtLoopStates().get(this)) {
                        for (int32_t r = 0; r < readyCount; ++r) {
                            const auto& ev = readyEvents[r];
                            for (const auto& entry : zrtState->fdWatches) {
                                if (entry.value.fd != ev.fd || !entry.value.callback)
                                    continue;
                                matchedEvents[static_cast<size_t>(r)] = true;
                                if (((entry.value.events | ZR_EVENT_ERROR | ZR_EVENT_HANGUP) & ev.events) == 0)
                                    continue;
                                pendingWatchCallbacks.append(ZrtRunLoopState::PendingFdWatchCallback {
                                    entry.key,
                                    entry.value.fd,
                                    ev.events,
                                    entry.value.callback,
                                    entry.value.userdata,
                                });
                            }
                            if (!matchedEvents[static_cast<size_t>(r)]) {
                                char buf[192];
                                std::snprintf(buf, sizeof(buf), "zr_loop_poll returned orphan fd=%d events=0x%x; removing stale fd from epoll",
                                    ev.fd, ev.events);
                                zrtLog(ZRT_LOG_WARN, buf);
                                if (!zr_loop_remove_fd(pollLoop.get(), ev.fd)) {
                                    char errBuf[192];
                                    std::snprintf(errBuf, sizeof(errBuf), "zr_loop_remove_fd(fd=%d) returned false during orphan reap (errno=%d %s)",
                                        ev.fd, errno, safeStrerror(errno).data());
                                    zrtLog(ZRT_LOG_ERROR, errBuf);
                                } else {
                                    zrtState->fdTokens.remove(ev.fd);
                                    zrtState->fdMasks.remove(ev.fd);
                                    zrtState->pollSyncDirty = true;
                                }
                            }
                        }
                    }
                }
                polledWithZrt = true;
            }
        }
        if (!polledWithZrt) {
            Vector<ZrtRunLoopState::FdWatch> fallbackWatches;
            {
                Locker locker { zrtStateLock() };
                if (auto* zrtState = zrtLoopStates().get(this)) {
                    for (const auto& entry : zrtState->fdWatches) {
                        if (entry.value.fd >= 0 && entry.value.callback)
                            fallbackWatches.append(entry.value);
                    }
                }
            }
            Vector<GPollFD> combinedFDs;
            combinedFDs.reserveInitialCapacity(static_cast<size_t>(std::max<gint>(numFDs, 0)) + fallbackWatches.size());
            for (gint i = 0; i < numFDs; ++i)
                combinedFDs.append(m_pollFDs[i]);
            for (const auto& watch : fallbackWatches) {
                GPollFD pfd { };
                pfd.fd = watch.fd;
                pfd.events = static_cast<gushort>(zrMaskToPollEvents(watch.events) | G_IO_ERR | G_IO_HUP);
                pfd.revents = 0;
                combinedFDs.append(pfd);
            }
            gint fallbackTimeout = timeoutInMilliseconds;
            if (combinedFDs.isEmpty() && fallbackTimeout < 0)
                fallbackTimeout = 100;
            auto* pollFunction = g_main_context_get_poll_func(m_mainContext.get());
            auto result = (*pollFunction)(combinedFDs.mutableSpan().data(), static_cast<guint>(combinedFDs.size()), fallbackTimeout);
            if (result < 0 && errno != EINTR)
                LOG_ERROR("RunLoop::runGLibMainLoopIteration() - GLib fallback polling failed. Error message: %s", safeStrerror(errno).data());
            else if (result > 0) {
                for (gint i = 0; i < numFDs; ++i)
                    m_pollFDs[i].revents = combinedFDs[i].revents;
                for (size_t w = 0; w < fallbackWatches.size(); ++w) {
                    const gushort revents = combinedFDs[static_cast<size_t>(std::max<gint>(numFDs, 0)) + w].revents;
                    if (!revents)
                        continue;
                    const uint32_t zrRevents = pollReventsToZrMask(revents);
                    if (!zrRevents)
                        continue;
                    const auto& watch = fallbackWatches[w];
                    pendingWatchCallbacks.append(ZrtRunLoopState::PendingFdWatchCallback {
                        watch.id,
                        watch.fd,
                        zrRevents,
                        watch.callback,
                        watch.userdata,
                    });
                }
            }
        }
#else
        auto* pollFunction = g_main_context_get_poll_func(m_mainContext.get());
        auto result = (*pollFunction)(m_pollFDs.mutableSpan().data(), numFDs, timeoutInMilliseconds);
        if (result < 0 && errno != EINTR)
            LOG_ERROR("RunLoop::runGLibMainLoopIteration() - polling failed, ignoring. Error message: %s", safeStrerror(errno).data());
#endif
    }
    notifyActivity(Activity::AfterWaiting);

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    for (const auto& pending : pendingWatchCallbacks) {
        bool stillRegistered = false;
        {
            Locker locker { zrtStateLock() };
            if (auto* zrtState = zrtLoopStates().get(this))
                stillRegistered = zrtState->fdWatches.contains(pending.watchId);
        }
        if (stillRegistered && pending.callback)
            pending.callback(pending.fd, pending.revents, pending.userdata);
    }
#endif

    g_main_context_check(m_mainContext.get(), maxPriority, m_pollFDs.mutableSpan().data(), numFDs);
    g_main_context_dispatch(m_mainContext.get());
#endif // defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
}

void RunLoop::runGLibMainLoop()
{
#if !defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    g_main_context_push_thread_default(m_mainContext.get());
#endif
    notifyActivity(Activity::Entry);

    while (!m_shouldStop)
        runGLibMainLoopIteration(MayBlock::Yes);

    notifyActivity(Activity::Exit);
#if !defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    g_main_context_pop_thread_default(m_mainContext.get());
#endif
}

void RunLoop::run()
{
    Ref runLoop = RunLoop::currentSingleton();

    ++runLoop->m_nestedLoopLevel;
    runLoop->m_shouldStop = false;

    runLoop->runGLibMainLoop();

    --runLoop->m_nestedLoopLevel;
    if (runLoop->m_nestedLoopLevel > 0)
        runLoop->m_shouldStop = false;
}

void RunLoop::stop()
{
    m_shouldStop = true;
    wakeUp();
}

void RunLoop::wakeUp()
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    std::shared_ptr<ZrLoop> loop;
    {
        Locker locker { zrtStateLock() };
        if (auto* zrtState = zrtLoopStates().get(this)) {
            zrtState->workPending.store(true, std::memory_order_release);
            loop = zrtState->loop;
        }
    }
    if (loop) {
        if (!zr_loop_wake(loop.get())) {
            static std::atomic<bool> loggedOnce { false };
            if (!loggedOnce.exchange(true))
                zrtLog(ZRT_LOG_ERROR, "zr_loop_wake() returned false during pure RunLoop::wakeUp() (suppressing repeats)");
        }
    }
#else
    g_source_set_ready_time(m_source.get(), 0);
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    if (std::shared_ptr<ZrLoop> loop = zrtLoopHandleFor(this)) {
        if (!zr_loop_wake(loop.get())) {
            static std::atomic<bool> loggedOnce { false };
            if (!loggedOnce.exchange(true))
                zrtLog(ZRT_LOG_ERROR, "zr_loop_wake() returned false during RunLoop::wakeUp() (suppressing repeats)");
        }
    }
#endif
#endif
}

RunLoop::CycleResult RunLoop::cycle(RunLoopMode)
{
    Ref runLoop = RunLoop::currentSingleton();
    MayBlock mayBlock = (g_cycleTimeoutOverride == kNoCycleTimeoutOverride || g_cycleTimeoutOverride == 0)
        ? MayBlock::No
        : MayBlock::Yes;
    runLoop->runGLibMainLoopIteration(mayBlock);
    return CycleResult::Continue;
}

extern "C" __attribute__((visibility("default"))) void zawra_wtf_run_loop_cycle_timeout(int32_t maxTimeoutMs)
{
    ScopedCycleTimeout scope(maxTimeoutMs);
    RunLoop::currentSingleton().cycle();
}

#if !defined(ZAWRA_USE_ZRUNTIME_LOOP)
namespace {

constexpr uint32_t kZrEventReadable = 1u;
constexpr uint32_t kZrEventWritable = 2u;
constexpr uint32_t kZrEventError = 4u;
constexpr uint32_t kZrEventHangup = 8u;
constexpr uint64_t kFallbackFirstWatchId = 0x8000000000000001ULL;

struct FallbackFdWatchSource {
    GSource source;
    gpointer tag;
    uint64_t id;
    int32_t fd;
    ZawraFdWatchCallback callback;
    void* userdata;
};

GIOCondition zrEventsToGioCondition(uint32_t events)
{
    gushort cond = 0;
    if (events & kZrEventReadable)
        cond |= G_IO_IN;
    if (events & kZrEventWritable)
        cond |= G_IO_OUT;
    if (events & kZrEventError)
        cond |= G_IO_ERR;
    if (events & kZrEventHangup)
        cond |= G_IO_HUP;
    return static_cast<GIOCondition>(cond);
}

uint32_t gioConditionToZrEvents(GIOCondition cond)
{
    uint32_t events = 0;
    if (cond & G_IO_IN)
        events |= kZrEventReadable;
    if (cond & G_IO_OUT)
        events |= kZrEventWritable;
    if (cond & G_IO_ERR)
        events |= kZrEventError;
    if (cond & G_IO_HUP)
        events |= kZrEventHangup;
    return events;
}

GSourceFuncs g_fallbackFdWatchSourceFuncs = {
    // prepare
    [](GSource*, gint* timeout) -> gboolean {
        if (timeout)
            *timeout = -1;
        return FALSE;
    },
    // check
    [](GSource* source) -> gboolean {
        auto* watchSource = reinterpret_cast<FallbackFdWatchSource*>(source);
        return watchSource->tag && g_source_query_unix_fd(source, watchSource->tag) != 0;
    },
    // dispatch
    [](GSource* source, GSourceFunc, gpointer) -> gboolean {
        auto* watchSource = reinterpret_cast<FallbackFdWatchSource*>(source);
        if (watchSource->callback && watchSource->tag) {
            uint32_t revents = gioConditionToZrEvents(g_source_query_unix_fd(source, watchSource->tag));
            watchSource->callback(watchSource->fd, revents, watchSource->userdata);
        }
        return G_SOURCE_CONTINUE;
    },
    nullptr, // finalize
    nullptr, // closure_callback
    nullptr, // closure_marshall
};

Lock& fallbackWatchLock()
{
    static Lock lock;
    return lock;
}

HashMap<uint64_t, GSource*>& fallbackWatchSources()
{
    static NeverDestroyed<HashMap<uint64_t, GSource*>> sources;
    return sources;
}

uint64_t allocateFallbackWatchId()
{
    static uint64_t nextId = kFallbackFirstWatchId;
    uint64_t id = nextId++;
    if (id < kFallbackFirstWatchId || id == std::numeric_limits<uint64_t>::max()) {
        nextId = kFallbackFirstWatchId + 1;
        id = kFallbackFirstWatchId;
    }
    return id;
}

} // anonymous namespace
#endif // !defined(ZAWRA_USE_ZRUNTIME_LOOP)

extern "C" __attribute__((visibility("default"))) uint64_t zawra_wtf_run_loop_watch_fd(void* runLoopPtr, int32_t fd, uint32_t events, ZawraFdWatchCallback callback, void* userdata)
{
    if (fd < 0)
        return 0;

    RunLoop* loop = runLoopPtr ? static_cast<RunLoop*>(runLoopPtr) : &RunLoop::currentSingleton();
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    Locker locker { zrtStateLock() };
    auto* zrtState = zrtLoopStates().get(loop);
    if (!zrtState) {
        zrtLog(ZRT_LOG_ERROR, "zawra_wtf_run_loop_watch_fd: missing ZrtRunLoopState for RunLoop");
        return 0;
    }
    return zrtState->addFdWatch(fd, events, callback, userdata);
#else
    GSource* source = g_source_new(&g_fallbackFdWatchSourceFuncs, sizeof(FallbackFdWatchSource));
    if (!source)
        return 0;

    uint64_t watchId = 0;
    auto* watchSource = reinterpret_cast<FallbackFdWatchSource*>(source);
    {
        Locker locker { fallbackWatchLock() };
        watchId = allocateFallbackWatchId();
        watchSource->id = watchId;
        watchSource->fd = fd;
        watchSource->callback = callback;
        watchSource->userdata = userdata;
        watchSource->tag = g_source_add_unix_fd(source, fd, zrEventsToGioCondition(events));
        fallbackWatchSources().set(watchId, source);
    }
    g_source_set_name(source, "[Zawra] RunLoop watched fd");
    g_source_attach(source, loop->mainContext());
    return watchId;
#endif
}

extern "C" __attribute__((visibility("default"))) bool zawra_wtf_run_loop_unwatch_fd(void* runLoopPtr, uint64_t watchId)
{
    if (!watchId)
        return false;

#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    Locker locker { zrtStateLock() };
    if (runLoopPtr) {
        auto* zrtState = zrtLoopStates().get(static_cast<RunLoop*>(runLoopPtr));
        return zrtState ? zrtState->removeFdWatch(watchId) : false;
    }
    for (auto& entry : zrtLoopStates()) {
        if (entry.value && entry.value->removeFdWatch(watchId))
            return true;
    }
    return false;
#else
    GSource* source = nullptr;
    {
        Locker locker { fallbackWatchLock() };
        source = fallbackWatchSources().take(watchId);
    }
    if (!source)
        return false;
    g_source_destroy(source);
    g_source_unref(source);
    return true;
#endif
}

void RunLoop::observeEvent(const RunLoop::EventObserver& observer)
{
    Locker locker { m_eventObserversLock };
    ASSERT(!m_eventObservers.contains(observer));
    m_eventObservers.add(observer);
}

void RunLoop::observeActivity(const Ref<ActivityObserver>& observer)
{
    {
        Locker locker { m_activityObserversLock };
        ASSERT(!m_activityObservers.contains(observer));
        m_activityObservers.append(observer);
        m_activities.add(observer->activities());

        if (m_activityObservers.size() > 1) {
            // We use bubble sort here because the input is always sorted already. See BubbleSort.h.
            WTF::bubbleSort(m_activityObservers.mutableSpan(), [](const auto& a, const auto& b) {
                return a->order() < b->order();
            });
        }
    }

    wakeUp();
}

void RunLoop::unobserveActivity(const Ref<ActivityObserver>& observer)
{
    Locker locker { m_activityObserversLock };
    ASSERT(m_activityObservers.contains(observer));
    m_activityObservers.removeFirst(observer);
    m_activities.remove(observer->activities());
}

void RunLoop::notifyActivity(Activity activity)
{
    // Lock the activity observers, collect the ones to be notified.
    ActivityObservers observersToBeNotified;
    {
        Locker locker { m_activityObserversLock };
        if (m_activityObservers.isEmpty())
            return;

        if (!m_activities.contains(activity))
            return;

        for (auto& observer : m_activityObservers) {
            if (observer->activities().contains(activity))
                observersToBeNotified.append(observer);
        }
    }

    // Notify the activity observers, without holding a lock - as mutations
    // to the activity observers are allowed.
    for (auto& observer : observersToBeNotified)
        observer->notify();
}

void RunLoop::notifyEvent(RunLoop::Event event, const char* name)
{
    Locker locker { m_eventObserversLock };
    if (m_eventObservers.isEmptyIgnoringNullReferences())
        return;

    m_eventObservers.forEach([event, name = String::fromUTF8(name)](auto& observer) {
        observer(event, name);
    });
}

RunLoop::TimerBase::TimerBase(Ref<RunLoop>&& runLoop, ASCIILiteral description)
    : m_runLoop(std::move(runLoop))
    , m_description(description)
#if !defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    , m_source(adoptGRef(g_source_new(&RunLoop::s_runLoopSourceFunctions, sizeof(RunLoopSource))))
#endif
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    auto state = std::make_shared<PureTimerState>();
    state->timer = this;
    state->fireFn = [](RunLoop::TimerBase* t) { t->fired(); };
    state->runLoop = m_runLoop.ptr();
    state->description = m_description;
    state->priority = RunLoopSourcePriority::RunLoopTimer;
    Locker locker { pureTimerLock() };
    pureTimerStates().set(this, std::move(state));
#else
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(m_source.get());
    runLoopSource.runLoop = m_runLoop.ptr();
#if HAVE(TIMERFD)
    runLoopSource.timerFd = -1;
#endif
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    runLoopSource.zrtTimerId = 0;
#endif

    g_source_set_priority(m_source.get(), RunLoopSourcePriority::RunLoopTimer);
    g_source_set_name(m_source.get(), m_description);
    g_source_set_callback(m_source.get(), [](gpointer userData) -> gboolean {
        // fired() executes the user's callback. It may destroy timer,
        // so we must check if the source is still active afterwards
        // before it is safe to dereference timer again.
        RunLoop::TimerBase* timer = static_cast<RunLoop::TimerBase*>(userData);
        GSource* source = timer->m_source.get();
        if (timer->m_isRepeating)
            timer->updateReadyTime();
        timer->fired();
        if (g_source_is_destroyed(source))
            return G_SOURCE_REMOVE;
        return G_SOURCE_CONTINUE;
    }, this, nullptr);
    if (!g_source_attach(m_source.get(), m_runLoop->m_mainContext.get()))
        LOG_ERROR("RunLoop::TimerBase::TimerBase() - g_source_attach() failed for timer '%s'", m_description.characters());
#endif
}

RunLoop::TimerBase::~TimerBase()
{
    // An active timer must be stopped/destroyed on its run loop's thread: the callback holds a raw
    // pointer to this TimerBase and runs fired() on that thread, so tearing it down from another
    // thread races with the in-flight callback and risks a use-after-free.
    // (Starting a timer cross-thread is safe and supported -- that is how dispatch()/dispatchAfter()
    // schedule work onto another run loop.)
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    if (isActive() && !m_runLoop->isCurrent()) {
        std::fprintf(stderr, "[ZAWRA-PURE-TIMER] cross-thread ~TimerBase('%s', this=%p)\n",
            m_description.characters(), static_cast<void*>(this));
    }
#else
    if (isActive())
        releaseAssertIsCurrent(m_runLoop);
#endif
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    uint64_t timerIdToCancel = 0;
    {
        Locker registryLocker { pureTimerLock() };
        if (auto state = pureTimerStates().take(this)) {
            Locker stateLocker { state->lock };
            state->destroyed = true;
            state->active = false;
            state->timer = nullptr;
            state->fireFn = nullptr;
            state->readyTimeUs = -1;
            ++state->generation;
            timerIdToCancel = state->zrtTimerId;
            state->zrtTimerId = 0;
            if (timerIdToCancel)
                pureTimerCallbacks().remove(timerIdToCancel);
        }
    }
    if (timerIdToCancel) {
        if (std::shared_ptr<ZrLoop> loop = zrtLoopHandleFor(m_runLoop.ptr())) {
            if (!zr_loop_cancel_timer(loop.get(), timerIdToCancel)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_cancel_timer(id=%llu) returned false in ~TimerBase('%s')",
                    static_cast<unsigned long long>(timerIdToCancel), m_description.characters());
                zrtLog(ZRT_LOG_WARN, buf);
            }
        }
    }
#else
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(m_source.get());
    if (runLoopSource.zrtTimerId) {
        if (std::shared_ptr<ZrLoop> loop = zrtLoopHandleFor(m_runLoop.ptr())) {
            if (!zr_loop_cancel_timer(loop.get(), runLoopSource.zrtTimerId)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_cancel_timer(id=%llu) returned false in ~TimerBase('%s')",
                    static_cast<unsigned long long>(runLoopSource.zrtTimerId), m_description.characters());
                zrtLog(ZRT_LOG_WARN, buf);
            }
        }
        runLoopSource.zrtTimerId = 0;
    }
#endif
    g_source_destroy(m_source.get());
#endif
}

void RunLoop::TimerBase::setPriority(int priority)
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    if (auto state = pureTimerStateFor(this)) {
        Locker stateLocker { state->lock };
        state->priority = static_cast<int32_t>(priority);
    }
#else
    g_source_set_priority(m_source.get(), priority);
#endif
}

void RunLoop::TimerBase::updateReadyTime()
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    std::shared_ptr<ZrLoop> zrtLoop = zrtLoopHandleFor(m_runLoop.ptr());
    if (!zrtLoop) {
        zrtLog(ZRT_LOG_ERROR, "updateReadyTime(pure): ZrtRunLoopState loop handle is null");
        return;
    }

    uint64_t oldTimerId = 0;
    uint64_t newTimerId = 0;
    bool needWake = false;
    {
        Locker registryLocker { pureTimerLock() };
        auto state = pureTimerStates().get(this);
        if (!state)
            return;
        Locker stateLocker { state->lock };
        if (state->destroyed)
            return;

        oldTimerId = state->zrtTimerId;
        state->zrtTimerId = 0;
        if (oldTimerId)
            pureTimerCallbacks().remove(oldTimerId);

        const uint64_t generation = ++state->generation;
        state->interval = m_interval;
        state->isRepeating = m_isRepeating;

        gint64 intervalUs = m_interval.microsecondsAs<gint64>();
        uint64_t delayNs = intervalUs > 0 ? static_cast<uint64_t>(intervalUs) * 1000ULL : 0ULL;
        uint64_t intervalNs = (m_isRepeating && delayNs > 0) ? delayNs : 0ULL;
        gint64 targetTimeUs = 0;
        if (intervalUs > 0) {
            gint64 currentTimeUs = zrtMonotonicTimeUs();
            targetTimeUs = currentTimeUs + std::min<gint64>(G_MAXINT64 - currentTimeUs, intervalUs);
            ASSERT(targetTimeUs >= currentTimeUs);
        }

        if (oldTimerId && !zr_loop_cancel_timer(zrtLoop.get(), oldTimerId)) {
            char buf[192];
            std::snprintf(buf, sizeof(buf), "zr_loop_cancel_timer(id=%llu) returned false in updateReadyTime(pure, '%s')",
                static_cast<unsigned long long>(oldTimerId), m_description.characters());
            zrtLog(ZRT_LOG_WARN, buf);
        }

        newTimerId = zr_loop_add_timer_ex(zrtLoop.get(), delayNs, intervalNs, state->priority, onPureZrtTimerFired, nullptr);
        if (!newTimerId) {
            char buf[192];
            std::snprintf(buf, sizeof(buf), "zr_loop_add_timer_ex(delayNs=%llu, intervalNs=%llu, prio=%d) returned 0 for timer '%s'",
                static_cast<unsigned long long>(delayNs), static_cast<unsigned long long>(intervalNs), state->priority, m_description.characters());
            zrtLog(ZRT_LOG_ERROR, buf);
            state->active = false;
            state->readyTimeUs = -1;
            return;
        }

        state->zrtTimerId = newTimerId;
        state->active = true;
        state->readyTimeUs = targetTimeUs;
        pureTimerCallbacks().set(newTimerId, PureTimerCallbackEntry { state, generation });
        needWake = !m_runLoop->isCurrent() || delayNs == 0;
    }

    if (needWake && !zr_loop_wake(zrtLoop.get()))
        zrtLog(ZRT_LOG_ERROR, "zr_loop_wake() returned false in updateReadyTime(pure)");
#elif defined(ZAWRA_USE_ZRUNTIME_LOOP)
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(m_source.get());
    const bool onLoopThread = m_runLoop->isCurrent();
    std::shared_ptr<ZrLoop> zrtLoop = zrtLoopHandleFor(m_runLoop.ptr());

    if (onLoopThread && zrtLoop && runLoopSource.zrtTimerId) {
        if (!zr_loop_cancel_timer(zrtLoop.get(), runLoopSource.zrtTimerId)) {
            char buf[192];
            std::snprintf(buf, sizeof(buf), "zr_loop_cancel_timer(id=%llu) returned false in updateReadyTime('%s')",
                static_cast<unsigned long long>(runLoopSource.zrtTimerId), m_description.characters());
            zrtLog(ZRT_LOG_WARN, buf);
        }
        runLoopSource.zrtTimerId = 0;
    }

    if (!m_interval) {
        g_source_set_ready_time(m_source.get(), 0);
        if (zrtLoop && !zr_loop_wake(zrtLoop.get()))
            zrtLog(ZRT_LOG_ERROR, "zr_loop_wake() returned false for immediate timer in updateReadyTime()");
        return;
    }

    gint64 currentTime = zrtMonotonicTimeUs();
    gint64 intervalUs = m_interval.microsecondsAs<gint64>();
    gint64 targetTime = currentTime + std::min<gint64>(G_MAXINT64 - currentTime, intervalUs);
    ASSERT(targetTime >= currentTime);
    g_source_set_ready_time(m_source.get(), targetTime);

    if (zrtLoop) {
        if (onLoopThread) {
            uint64_t delayNs = intervalUs > 0 ? static_cast<uint64_t>(intervalUs) * 1000ULL : 0ULL;
            uint64_t timerId = zr_loop_add_timer(zrtLoop.get(), delayNs, 0, onZrtTimerFired, m_source.get());
            if (!timerId) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_add_timer(delayNs=%llu) returned 0 for timer '%s'",
                    static_cast<unsigned long long>(delayNs), m_description.characters());
                zrtLog(ZRT_LOG_ERROR, buf);
            } else {
                runLoopSource.zrtTimerId = timerId;
            }
        } else if (!zr_loop_wake(zrtLoop.get())) {
            zrtLog(ZRT_LOG_ERROR, "zr_loop_wake() returned false for cross-thread timer in updateReadyTime()");
        }
    }
#else
    if (!m_interval) {
        g_source_set_ready_time(m_source.get(), 0);
        return;
    }

    gint64 currentTime = g_get_monotonic_time();
    gint64 targetTime = currentTime + std::min<gint64>(G_MAXINT64 - currentTime, m_interval.microsecondsAs<gint64>());
    ASSERT(targetTime >= currentTime);
    g_source_set_ready_time(m_source.get(), targetTime);
#endif
}

void RunLoop::TimerBase::start(Seconds interval, bool repeat)
{
#if HAVE(TIMERFD) && !defined(ZAWRA_USE_ZRUNTIME_LOOP)
    // Create the timerfd here so that it's created as late as possible. Some
    // timers are created but may never be triggered.
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(m_source.get());
    if (m_interval && runLoopSource.timerFd < 0) {
        runLoopSource.timerFd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
        if (runLoopSource.timerFd > -1) [[likely]]
            g_source_add_unix_fd(m_source.get(), runLoopSource.timerFd, G_IO_IN);
        else
            LOG_ERROR("Could not create timerfd: %s", safeStrerror(errno).data());
    }
#endif

    m_interval = interval;
    m_isRepeating = repeat;
    updateReadyTime();
}

void RunLoop::TimerBase::stop()
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    if (isActive() && !m_runLoop->isCurrent()) {
        std::fprintf(stderr, "[ZAWRA-PURE-TIMER] cross-thread stop('%s', this=%p)\n",
            m_description.characters(), static_cast<void*>(this));
    }
#else
    if (isActive())
        releaseAssertIsCurrent(m_runLoop);
#endif
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    uint64_t timerIdToCancel = 0;
    {
        Locker registryLocker { pureTimerLock() };
        if (auto state = pureTimerStates().get(this)) {
            Locker stateLocker { state->lock };
            timerIdToCancel = state->zrtTimerId;
            state->zrtTimerId = 0;
            state->active = false;
            state->readyTimeUs = -1;
            state->isRepeating = false;
            state->interval = { };
            ++state->generation;
            if (timerIdToCancel)
                pureTimerCallbacks().remove(timerIdToCancel);
        }
    }
    if (timerIdToCancel) {
        if (std::shared_ptr<ZrLoop> loop = zrtLoopHandleFor(m_runLoop.ptr())) {
            if (!zr_loop_cancel_timer(loop.get(), timerIdToCancel)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_cancel_timer(id=%llu) returned false in stop('%s')",
                    static_cast<unsigned long long>(timerIdToCancel), m_description.characters());
                zrtLog(ZRT_LOG_WARN, buf);
            }
        }
    }
#else
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
    auto& runLoopSource = *reinterpret_cast<RunLoopSource*>(m_source.get());
    if (runLoopSource.zrtTimerId) {
        if (std::shared_ptr<ZrLoop> loop = zrtLoopHandleFor(m_runLoop.ptr())) {
            if (!zr_loop_cancel_timer(loop.get(), runLoopSource.zrtTimerId)) {
                char buf[192];
                std::snprintf(buf, sizeof(buf), "zr_loop_cancel_timer(id=%llu) returned false in stop('%s')",
                    static_cast<unsigned long long>(runLoopSource.zrtTimerId), m_description.characters());
                zrtLog(ZRT_LOG_WARN, buf);
            }
        }
        runLoopSource.zrtTimerId = 0;
    }
#endif
    g_source_set_ready_time(m_source.get(), -1);
#endif
    m_interval = { };
    m_isRepeating = false;
}

bool RunLoop::TimerBase::isActive() const
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    if (auto state = pureTimerStateFor(this)) {
        Locker stateLocker { state->lock };
        return state->active;
    }
    return false;
#else
    return g_source_get_ready_time(m_source.get()) != -1;
#endif
}

Seconds RunLoop::TimerBase::secondsUntilFire() const
{
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
    gint64 timeUs = -1;
    if (auto state = pureTimerStateFor(this)) {
        Locker stateLocker { state->lock };
        if (state->active)
            timeUs = state->readyTimeUs;
    }
    if (timeUs != -1)
        return std::max<Seconds>(Seconds::fromMicroseconds(timeUs - zrtMonotonicTimeUs()), 0_s);
    return 0_s;
#else
    gint64 time = g_source_get_ready_time(m_source.get());
    if (time != -1) {
#if defined(ZAWRA_USE_ZRUNTIME_LOOP)
        return std::max<Seconds>(Seconds::fromMicroseconds(time - zrtMonotonicTimeUs()), 0_s);
#else
        return std::max<Seconds>(Seconds::fromMicroseconds(time - g_get_monotonic_time()), 0_s);
#endif
    }
    return 0_s;
#endif
}

} // namespace WTF
