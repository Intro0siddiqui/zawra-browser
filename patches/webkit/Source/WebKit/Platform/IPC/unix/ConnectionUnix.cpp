/*
 * Copyright (C) 2010 Apple Inc. All rights reserved.
 * Copyright (C) 2010 Nokia Corporation and/or its subsidiary(-ies)
 * Copyright (C) 2011 Igalia S.L.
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
#include "Connection.h"

#include "Decoder.h"
#include "Encoder.h"
#include "IPCUtilities.h"
#include "Logging.h"
#include "UnixMessage.h"
#include <WebCore/SharedMemory.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <sys/socket.h>
#if OS(LINUX)
#include <sys/syscall.h>
#ifndef __NR_pidfd_open
#define __NR_pidfd_open 434
#endif
#endif
#include <sys/types.h>
#include <unistd.h>
#include <vector>
#include <limits>
#include <wtf/Assertions.h>
#include <wtf/Borrow.h>
#include <wtf/HashMap.h>
#include <wtf/Lock.h>
#include <wtf/MallocSpan.h>
#include <wtf/NeverDestroyed.h>
#include <wtf/SafeStrerror.h>
#include <wtf/StdLibExtras.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/Threading.h>
#include <wtf/UniStdExtras.h>

#if USE(GLIB)
#include <gio/gio.h>
#include <glib.h>
#endif

#if OS(DARWIN)
#define MSG_NOSIGNAL 0
#endif

#ifndef MSG_CMSG_CLOEXEC
#define MSG_CMSG_CLOEXEC 0
#endif

// Although it's available on Darwin, SOCK_SEQPACKET seems to work differently
// than in traditional Unix so fallback to DGRAM on that platform.
#if defined(SOCK_SEQPACKET) && !OS(DARWIN)
#define SOCKET_TYPE SOCK_SEQPACKET
#else
#define SOCKET_TYPE SOCK_DGRAM
#endif

// Hajr FFI Declarations
extern "C" {
    typedef struct C_HardenedRingBuffer C_HardenedRingBuffer;
    void* Z_Hajr_MapBootstrapRingWithSignal(uint64_t id, int signal_fd);
    void hajr_ring_free(C_HardenedRingBuffer*);
    int32_t hajr_ring_write(C_HardenedRingBuffer*, const uint8_t* data, size_t length);
    int32_t hajr_ring_read(C_HardenedRingBuffer*, uint8_t* buf, size_t length, size_t* bytes_read);
    int32_t hajr_ring_signal(C_HardenedRingBuffer*);
    int32_t hajr_ring_wait(C_HardenedRingBuffer*);
    int32_t hajr_ring_get_signal_fd(C_HardenedRingBuffer*);
    int32_t hajr_ipc_send_fd(C_HardenedRingBuffer*, int fd);
    int32_t hajr_ipc_recv_fd(C_HardenedRingBuffer*, int handle);
    void hajr_ipc_set_other_pidfd(int pidfd);
    uint32_t hajr_ipc_message_checksum(const uint8_t* header, size_t header_len, const uint8_t* payload, size_t payload_len);
    bool hajr_ipc_verify_checksum(const uint8_t* header, size_t header_len, const uint8_t* payload, size_t payload_len, uint32_t expected_checksum);
    typedef struct C_OolMessage {
        const uint8_t* data;
        size_t length;
        bool is_ool;
        int32_t memfd;
        size_t _backing_len;
    } C_OolMessage;
    size_t hajr_ipc_ool_threshold(C_HardenedRingBuffer*);
    int32_t hajr_ipc_send_with_ool(C_HardenedRingBuffer*, int32_t fd_sock, const uint8_t* data, size_t length);
    int32_t hajr_ipc_recv_with_ool(C_HardenedRingBuffer*, int32_t fd_sock, C_OolMessage* out_msg);
    void hajr_ipc_ool_release(C_OolMessage* msg);
    typedef void (*ZawraFdWatchCallback)(int32_t fd, uint32_t revents, void* userdata);
    uint64_t zawra_wtf_run_loop_watch_fd(void* run_loop, int32_t fd, uint32_t events, ZawraFdWatchCallback callback, void* userdata);
    bool zawra_wtf_run_loop_unwatch_fd(void* run_loop, uint64_t watch_id);
}

WTF_ALLOW_UNSAFE_BUFFER_USAGE_BEGIN // Unix port

namespace IPC {

// Typed Zig / Hajr IPC Ring packet frame header (FRAMING_IN_ZIG.md)
#pragma pack(push, 1)
struct IpcPacketFrameHeader {
    MessageInfo messageInfo;
    uint32_t attachmentCount { 0 };
    uint32_t bodySize { 0 };
    uint32_t checksum { 0 };
    uint32_t reserved { 0 };
};
#pragma pack(pop)
static_assert(sizeof(IpcPacketFrameHeader) % alignof(uint64_t) == 0, "IpcPacketFrameHeader must be 8-byte aligned for zero-copy Decoder::create");

#if USE(GLIB)
namespace {
constexpr uint32_t kZrEventReadable = 1u;
constexpr uint32_t kZrEventError = 4u;
constexpr uint32_t kZrEventHangup = 8u;

Lock& hajrWatchLock()
{
    static Lock lock;
    return lock;
}

HashMap<uintptr_t, ThreadSafeWeakPtr<Connection>>& hajrWatchesByToken()
{
    static NeverDestroyed<HashMap<uintptr_t, ThreadSafeWeakPtr<Connection>>> map;
    return map;
}

HashMap<uint64_t, uintptr_t>& hajrWatchTokensById()
{
    static NeverDestroyed<HashMap<uint64_t, uintptr_t>> map;
    return map;
}

uintptr_t allocateHajrWatchTokenLocked()
{
    static uintptr_t nextToken = 1;
    uintptr_t token = nextToken++;
    if (!token || nextToken == std::numeric_limits<uintptr_t>::max()) {
        if (!token)
            token = 1;
        nextToken = 1;
    }
    while (hajrWatchesByToken().contains(token)) {
        token = nextToken++;
        if (!token)
            token = 1;
    }
    return token;
}

void removeHajrWatchTokenByWatchId(uint64_t watchId)
{
    if (!watchId)
        return;
    Locker locker { hajrWatchLock() };
    uintptr_t token = hajrWatchTokensById().take(watchId);
    if (token)
        hajrWatchesByToken().remove(token);
}

void unwatchHajrFd(void* runLoopPtr, uint64_t& watchId)
{
    if (!watchId)
        return;
    uint64_t id = watchId;
    watchId = 0;
    removeHajrWatchTokenByWatchId(id);
    if (!zawra_wtf_run_loop_unwatch_fd(runLoopPtr, id))
        fprintf(stderr, "[ZAWRA] unwatchHajrFd: zawra_wtf_run_loop_unwatch_fd(id=%llu) returned false\n", static_cast<unsigned long long>(id));
}
} // namespace

void Connection::hajrWatchCallback(int32_t fd, uint32_t revents, void* userdata)
{
    const uintptr_t token = reinterpret_cast<uintptr_t>(userdata);
    if (!token)
        return;
    RefPtr<Connection> protectedThis;
    {
        Locker locker { hajrWatchLock() };
        auto it = hajrWatchesByToken().find(token);
        if (it == hajrWatchesByToken().end())
            return;
        protectedThis = it->value.get();
        if (!protectedThis) {
            hajrWatchesByToken().remove(it);
            return;
        }
    }
    if (!protectedThis->m_isHajrEnabled) {
        if (revents & (kZrEventHangup | kZrEventError)) {
            if (protectedThis->m_hajrWatchId)
                unwatchHajrFd(&protectedThis->m_connectionQueue->runLoop(), protectedThis->m_hajrWatchId);
            protectedThis->connectionDidClose();
            return;
        }
        if (revents & kZrEventReadable)
            protectedThis->readyReadHandler();
        return;
    }

    if (revents & kZrEventReadable) {
#if OS(LINUX)
        uint64_t val = 0;
        ssize_t rc;
        do {
            rc = read(fd, &val, sizeof(val));
        } while (rc == -1 && errno == EINTR);
        if (rc == -1 && errno != EAGAIN && errno != EWOULDBLOCK) {
            fprintf(stderr, "[ZAWRA-ERROR] hajrWatchCallback: read(eventfd=%d) failed: errno=%d (%s)\n", fd, errno, safeStrerror(errno).data());
            if ((errno == EBADF || errno == EIO || errno == EINVAL) && protectedThis->m_hajrWatchId) {
                unwatchHajrFd(&protectedThis->m_connectionQueue->runLoop(), protectedThis->m_hajrWatchId);
                return;
            }
        }
#else
        // On non-Linux POSIX (e.g. macOS self-signaling AF_UNIX DGRAM socket), drain 1-byte signal.
        uint8_t val = 0;
        ssize_t rc;
        do {
            rc = read(fd, &val, sizeof(val));
        } while (rc == -1 && errno == EINTR);
        if (rc == -1 && errno != EAGAIN && errno != EWOULDBLOCK) {
            fprintf(stderr, "[ZAWRA-ERROR] hajrWatchCallback: read(signal_fd=%d) failed: errno=%d (%s)\n", fd, errno, safeStrerror(errno).data());
            if ((errno == EBADF || errno == EIO || errno == EINVAL) && protectedThis->m_hajrWatchId) {
                unwatchHajrFd(&protectedThis->m_connectionQueue->runLoop(), protectedThis->m_hajrWatchId);
                return;
            }
        }
#endif
        protectedThis->readyReadHandler();
    }
    if (revents & (kZrEventHangup | kZrEventError)) {
        if (protectedThis->m_hajrWatchId)
            unwatchHajrFd(&protectedThis->m_connectionQueue->runLoop(), protectedThis->m_hajrWatchId);
        protectedThis->connectionDidClose();
    }
}
#endif

static const size_t messageMaxSize = 4096;
static const size_t attachmentMaxAmount = 254;

class AttachmentInfo {
    WTF_MAKE_TZONE_ALLOCATED_INLINE(AttachmentInfo);
public:
    AttachmentInfo()
    {
        // The entire AttachmentInfo is passed to write(), so we have to zero our
        // padding bytes to avoid writing uninitialized memory.
        zeroBytes(*this);
    }

    AttachmentInfo(const AttachmentInfo& info)
        : AttachmentInfo()
    {
        *this = info;
    }

    AttachmentInfo& operator=(const AttachmentInfo&) = default;

    // The attachment is not null unless explicitly set.
    void setNull() { m_isNull = true; }
    bool isNull() const { return m_isNull; }

private:
    // The AttachmentInfo will be copied using memcpy, so all members must be trivially copyable.
    bool m_isNull;
};

static_assert(sizeof(MessageInfo) + sizeof(AttachmentInfo) * attachmentMaxAmount <= messageMaxSize, "messageMaxSize is too small.");

int Connection::socketDescriptor() const
{
    return m_socketDescriptor.value();
}

static void unsetHajrEnvironmentVariables()
{
    static constexpr const char* const vars[] = {
        "ZAWRA_HAJR_RING1",
        "ZAWRA_HAJR_RING2",
        "ZAWRA_HAJR_SIGNAL1",
        "ZAWRA_HAJR_SIGNAL2",
        "ZAWRA_HAJR_PARENT_PIDFD",
        "ZAWRA_HAJR_FDTRANSFER",
        "ZAWRA_HAJR_INBOUND",
        "ZAWRA_HAJR_OUTBOUND",
        "ZAWRA_HAJR_INBOUND_SIGNAL",
        "ZAWRA_HAJR_OUTBOUND_SIGNAL",
        "ZAWRA_HAJR_FD_TRANSFER",
        "ZAWRA_HAJR_PIDFD",
    };
    for (const char* name : vars) {
        if (unsetenv(name) == -1)
            fprintf(stderr, "[ZAWRA] unsetHajrEnvironmentVariables: unsetenv(%s) failed: errno=%d (%s)\n", name, errno, safeStrerror(errno).data());
    }
}

void Connection::platformInitialize(Identifier&& identifier)
{
    m_hasHajrInfo = identifier.hasHajrInfo;
    m_hajrRing1 = identifier.hajrRing1;
    m_hajrRing2 = identifier.hajrRing2;
    m_hajrSig1 = identifier.hajrSig1;
    m_hajrSig2 = identifier.hajrSig2;
    m_hajrPidfd = identifier.hajrPidfd;
    m_fdTransferFd = identifier.hajrFdTransferFd;

    const char* ring1Str = getenv("ZAWRA_HAJR_RING1");
    if (!ring1Str)
        ring1Str = getenv("ZAWRA_HAJR_INBOUND");
    if (!m_hasHajrInfo && ring1Str) {
        const char* ring2Str = getenv("ZAWRA_HAJR_RING2");
        if (!ring2Str)
            ring2Str = getenv("ZAWRA_HAJR_OUTBOUND");
        const char* sig1Str = getenv("ZAWRA_HAJR_SIGNAL1");
        if (!sig1Str)
            sig1Str = getenv("ZAWRA_HAJR_INBOUND_SIGNAL");
        const char* sig2Str = getenv("ZAWRA_HAJR_SIGNAL2");
        if (!sig2Str)
            sig2Str = getenv("ZAWRA_HAJR_OUTBOUND_SIGNAL");
        if (ring2Str && sig1Str && sig2Str) {
            m_hajrRing1 = strtoull(ring1Str, nullptr, 10);
            m_hajrRing2 = strtoull(ring2Str, nullptr, 10);
            m_hajrSig1 = atoi(sig1Str);
            m_hajrSig2 = atoi(sig2Str);
            const char* parentPidFDStr = getenv("ZAWRA_HAJR_PARENT_PIDFD");
            if (!parentPidFDStr)
                parentPidFDStr = getenv("ZAWRA_HAJR_PIDFD");
            m_hajrPidfd = parentPidFDStr ? atoi(parentPidFDStr) : -1;
            const char* fdTransferStr = getenv("ZAWRA_HAJR_FDTRANSFER");
            if (!fdTransferStr)
                fdTransferStr = getenv("ZAWRA_HAJR_FD_TRANSFER");
            m_fdTransferFd = fdTransferStr ? atoi(fdTransferStr) : -1;
            m_hasHajrInfo = true;
            unsetHajrEnvironmentVariables();
        }
    }

    if (m_hasHajrInfo) {
        // When Hajr is enabled, identifier.handle is an eventfd (signal2_fd), not a socket.
        // Explicitly release so its destructor does not close the eventfd.
        (void)identifier.handle.release();
    } else if (identifier.handle) {
        m_socketDescriptor = WTF::move(identifier.handle);
#if USE(GLIB)
        if (m_socketDescriptor.value() != -1)
            m_socket = adoptGRef(g_socket_new_from_fd(m_socketDescriptor.value(), nullptr));
#endif
    }

    m_readBuffer.reserveInitialCapacity(messageMaxSize);
    m_fileDescriptors.reserveInitialCapacity(attachmentMaxAmount);
}

void Connection::platformInvalidate()
{
    if (m_inboundRing) {
        hajr_ring_free(m_inboundRing);
        m_inboundRing = nullptr;
    }
    if (m_outboundRing) {
        hajr_ring_free(m_outboundRing);
        m_outboundRing = nullptr;
    }

    if (m_fdTransferFd != -1) {
        fprintf(stderr, "[HAJR-CONN] closing m_fdTransferFd=%d in platformInvalidate\n", m_fdTransferFd);
        closeWithRetry(m_fdTransferFd);
        m_fdTransferFd = -1;
    }
    if (m_hajrPidfd != -1) {
        closeWithRetry(m_hajrPidfd);
        m_hajrPidfd = -1;
    }

    if (m_socketDescriptor.value() != -1)
        closeWithRetry(m_socketDescriptor.release());

#if USE(GLIB)
    if (m_hajrWatchId)
        unwatchHajrFd(&m_connectionQueue->runLoop(), m_hajrWatchId);
    m_readSocketMonitor.stop();
    m_writeSocketMonitor.stop();
#endif

    if (!m_isConnected)
        return;

#if USE(GLIB)
    m_socket = nullptr;
#endif

    m_isConnected = false;
}

bool Connection::processMessage()
{
    if (m_readBuffer.size() < sizeof(MessageInfo))
        return false;

    Borrow readBuffer = m_readBuffer;
    auto messageData = readBuffer->mutableSpan();
    MessageInfo messageInfo;
    memcpySpan(asMutableByteSpan(messageInfo), consumeSpan(messageData, sizeof(messageInfo)));

    if (messageInfo.attachmentCount() > attachmentMaxAmount || (!messageInfo.isBodyOutOfLine() && messageInfo.bodySize() > messageMaxSize)) {
        ASSERT_NOT_REACHED();
        return false;
    }

    size_t messageLength = sizeof(MessageInfo) + messageInfo.attachmentCount() * sizeof(AttachmentInfo) + (messageInfo.isBodyOutOfLine() ? 0 : messageInfo.bodySize());
    if (m_readBuffer.size() < messageLength)
        return false;

    size_t attachmentFileDescriptorCount = 0;
    size_t attachmentCount = messageInfo.attachmentCount();
    Vector<AttachmentInfo> attachmentInfo(attachmentCount);

    if (attachmentCount) {
        memcpySpan(asMutableByteSpan(attachmentInfo.mutableSpan()), consumeSpan(messageData, sizeof(AttachmentInfo) * attachmentCount));
        for (size_t i = 0; i < attachmentCount; ++i) {
            if (!attachmentInfo[i].isNull())
                attachmentFileDescriptorCount++;
        }

        if (messageInfo.isBodyOutOfLine())
            attachmentCount--;
    }

    Vector<Attachment> attachments(attachmentCount);
    RefPtr<WebCore::SharedMemory> oolMessageBody;

    size_t fdIndex = 0;
    for (size_t i = 0; i < attachmentCount; ++i) {
        int fd = !attachmentInfo[i].isNull() ? m_fileDescriptors[fdIndex++] : -1;
        attachments[attachmentCount - i - 1] = UnixFileDescriptor { fd, UnixFileDescriptor::Adopt };
    }

    if (messageInfo.isBodyOutOfLine()) {
        ASSERT(messageInfo.bodySize());

        if (attachmentInfo[attachmentCount].isNull()) {
            ASSERT_NOT_REACHED();
            return false;
        }

        auto fd = UnixFileDescriptor { m_fileDescriptors[attachmentFileDescriptorCount - 1], UnixFileDescriptor::Adopt };
        if (!fd) {
            ASSERT_NOT_REACHED();
            return false;
        }

        auto handle = WebCore::SharedMemory::Handle { WTF::move(fd), messageInfo.bodySize() };
        oolMessageBody = WebCore::SharedMemory::map(WTF::move(handle), WebCore::SharedMemory::Protection::ReadOnly);
        if (!oolMessageBody) {
            ASSERT_NOT_REACHED();
            return false;
        }
    }

    ASSERT(attachments.size() == (messageInfo.isBodyOutOfLine() ? messageInfo.attachmentCount() - 1 : messageInfo.attachmentCount()));

    auto messageBody = messageData;
    if (messageInfo.isBodyOutOfLine())
        messageBody = oolMessageBody->mutableSpan();

    auto decoder = Decoder::create(messageBody.first(messageInfo.bodySize()), WTF::move(attachments));
    ASSERT(decoder);
    if (!decoder)
        return false;

    processIncomingMessage(makeUniqueRefFromNonNullUniquePtr(WTF::move(decoder)));

    if (m_readBuffer.size() > messageLength) {
        memmoveSpan(m_readBuffer.mutableSpan(), m_readBuffer.subspan(messageLength));
        m_readBuffer.shrink(m_readBuffer.size() - messageLength);
    } else
        m_readBuffer.shrink(0);

    if (attachmentFileDescriptorCount) {
        if (m_fileDescriptors.size() > attachmentFileDescriptorCount) {
            memmoveSpan(m_fileDescriptors.mutableSpan(), m_fileDescriptors.subspan(attachmentFileDescriptorCount));
            m_fileDescriptors.shrink(m_fileDescriptors.size() - attachmentFileDescriptorCount);
        } else
            m_fileDescriptors.shrink(0);
    }

    return true;
}

static ssize_t readBytesFromSocket(int socketDescriptor, Vector<uint8_t>& buffer, Vector<int>& fileDescriptors)
{
    struct msghdr message;
    memset(&message, 0, sizeof(message));

    struct iovec iov[1];
    memset(&iov, 0, sizeof(iov));

    auto attachmentDescriptorBuffer = MallocSpan<char>::zeroedMalloc(CMSG_SPACE(sizeof(int) * attachmentMaxAmount));
    auto attachmentDescriptorSpan = attachmentDescriptorBuffer.mutableSpan();
    message.msg_control = attachmentDescriptorSpan.data();
    message.msg_controllen = attachmentDescriptorSpan.size();

    size_t previousBufferSize = buffer.size();
    buffer.grow(buffer.capacity());
    iov[0].iov_base = buffer.mutableSpan().data() + previousBufferSize;
    iov[0].iov_len = buffer.size() - previousBufferSize;

    message.msg_iov = iov;
    message.msg_iovlen = 1;

    while (true) {
        ssize_t bytesRead = recvmsg(socketDescriptor, &message, MSG_NOSIGNAL);

        if (bytesRead < 0) {
            if (errno == EINTR)
                continue;

            buffer.shrink(previousBufferSize);
            return -1;
        }

        if (message.msg_flags & MSG_CTRUNC) {
            buffer.shrink(previousBufferSize);
            return -1;
        }

        struct cmsghdr* controlMessage;
        for (controlMessage = CMSG_FIRSTHDR(&message); controlMessage; controlMessage = CMSG_NXTHDR(&message, controlMessage)) {
            if (controlMessage->cmsg_level == SOL_SOCKET && controlMessage->cmsg_type == SCM_RIGHTS) {
                if (controlMessage->cmsg_len < CMSG_LEN(0) || controlMessage->cmsg_len > CMSG_LEN(sizeof(int) * attachmentMaxAmount)) {
                    ASSERT_NOT_REACHED();
                    break;
                }
                size_t previousFileDescriptorsSize = fileDescriptors.size();
                size_t fileDescriptorsCount = (controlMessage->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                fileDescriptors.grow(fileDescriptors.size() + fileDescriptorsCount);
                memcpy(fileDescriptors.mutableSpan().subspan(previousFileDescriptorsSize).data(), CMSG_DATA(controlMessage), sizeof(int) * fileDescriptorsCount);

                for (size_t i = 0; i < fileDescriptorsCount; ++i) {
                    if (!setCloseOnExec(fileDescriptors[previousFileDescriptorsSize + i])) {
                        ASSERT_NOT_REACHED();
                        break;
                    }
                }
                break;
            }
        }

        buffer.shrink(previousBufferSize + bytesRead);
        return bytesRead;
    }

    return -1;
}

void Connection::readyReadHandler()
{
    if (m_isHajrEnabled && m_inboundRing) {
        while (true) {
            C_OolMessage oolMsg { };
            int32_t res = hajr_ipc_recv_with_ool(m_inboundRing, m_fdTransferFd, &oolMsg);
            if (res == 0)
                break;
            if (res < 0) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - hajr_ipc_recv_with_ool failed: res=%d\n", res);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            if (!oolMsg.data || oolMsg.length < sizeof(IpcPacketFrameHeader)) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - INVALID PACKET LENGTH: %zu\n", oolMsg.length);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            IpcPacketFrameHeader frameHeader;
            memcpy(static_cast<void*>(&frameHeader), oolMsg.data, sizeof(IpcPacketFrameHeader));

            auto& msgInfo = frameHeader.messageInfo;
            uint32_t attachmentCount = frameHeader.attachmentCount;
            uint32_t bodySize = frameHeader.bodySize;
            uint32_t receivedChecksum = frameHeader.checksum;

            if (attachmentCount > attachmentMaxAmount) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - INVALID ATTACHMENT COUNT: %u (max %zu)\n", attachmentCount, attachmentMaxAmount);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }
            size_t headerAndHandles = sizeof(IpcPacketFrameHeader) + (static_cast<size_t>(attachmentCount) * sizeof(int32_t));
            if (static_cast<size_t>(bodySize) > SIZE_MAX - headerAndHandles) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - FRAME SIZE OVERFLOW: bodySize=%u\n", bodySize);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }
            size_t expectedLen = headerAndHandles + bodySize;
            if (oolMsg.length < expectedLen) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - TRUNCATED PACKET: got %zu, expected %zu\n", oolMsg.length, expectedLen);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            Vector<int32_t> handles(attachmentCount);
            size_t validFdCount = 0;
            if (attachmentCount > 0) {
                memcpy(handles.mutableSpan().data(), oolMsg.data + sizeof(IpcPacketFrameHeader), attachmentCount * sizeof(int32_t));
                for (uint32_t i = 0; i < attachmentCount; ++i) {
                    if (handles[i] >= 0)
                        validFdCount++;
                }
            }

            bool attachmentFail = false;

            Vector<int> receivedFds;
            if (!attachmentFail && validFdCount > 0 && m_fdTransferFd != -1) {
                char dummy = 0;
                struct iovec iov;
                iov.iov_base = &dummy;
                iov.iov_len = 1;

                std::vector<char> cmsgBuf(CMSG_SPACE(sizeof(int) * validFdCount));
                struct msghdr msg;
                memset(&msg, 0, sizeof(msg));
                msg.msg_iov = &iov;
                msg.msg_iovlen = 1;
                msg.msg_control = cmsgBuf.data();
                msg.msg_controllen = cmsgBuf.size();

                ssize_t recvResult = -1;
                while (true) {
                    recvResult = recvmsg(m_fdTransferFd, &msg, MSG_NOSIGNAL | MSG_CMSG_CLOEXEC);
                    if (recvResult >= 0)
                        break;
                    if (errno == EINTR)
                        continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        struct pollfd pfd;
                        pfd.fd = m_fdTransferFd;
                        pfd.events = POLLIN;
                        pfd.revents = 0;
                        int pollRes = poll(&pfd, 1, 500);
                        if (pollRes > 0 && (pfd.revents & POLLIN))
                            continue;
                        if (pollRes < 0 && errno == EINTR)
                            continue;
                    }
                    break;
                }
                if (recvResult <= 0) {
                    fprintf(stderr, "[ZAWRA] readyReadHandler - SCM_RIGHTS recvmsg failed: res=%zd errno=%d\n", recvResult, errno);
                    attachmentFail = true;
                } else if (msg.msg_flags & MSG_CTRUNC) {
                    fprintf(stderr, "[ZAWRA] readyReadHandler - SCM_RIGHTS control message truncated (MSG_CTRUNC)\n");
                    for (struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg); cmsg; cmsg = CMSG_NXTHDR(&msg, cmsg)) {
                        if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS && cmsg->cmsg_len >= CMSG_LEN(0)) {
                            size_t numFds = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                            int* rawFds = reinterpret_cast<int*>(CMSG_DATA(cmsg));
                            for (size_t f = 0; f < numFds; ++f) {
                                if (rawFds[f] >= 0)
                                    close(rawFds[f]);
                            }
                        }
                    }
                    attachmentFail = true;
                } else {
                    struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
                    if (!cmsg || cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS || cmsg->cmsg_len < CMSG_LEN(0)) {
                        fprintf(stderr, "[ZAWRA] readyReadHandler - SCM_RIGHTS cmsg missing or wrong type\n");
                        attachmentFail = true;
                    } else {
                        size_t numFds = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                        int* rawFds = reinterpret_cast<int*>(CMSG_DATA(cmsg));
                        for (size_t f = 0; f < numFds; ++f) {
                            int fd = rawFds[f];
                            if (!setCloseOnExec(fd)) {
                                for (size_t k = f; k < numFds; ++k)
                                    close(rawFds[k]);
                                attachmentFail = true;
                                break;
                            }
                            receivedFds.append(fd);
                        }
                        if (receivedFds.size() != validFdCount) {
                            fprintf(stderr, "[ZAWRA] readyReadHandler - FD count mismatch: expected %zu, got %zu\n", validFdCount, receivedFds.size());
                            attachmentFail = true;
                        }
                    }
                }
            } else if (!attachmentFail && validFdCount > 0) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - validFdCount=%zu but no FD transfer socket\n", validFdCount);
                attachmentFail = true;
            }

            if (attachmentFail) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - ATTACHMENT RETRIEVAL FAILED, closing connection\n");
                for (int fd : receivedFds)
                    close(fd);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            Vector<Attachment> fds(attachmentCount);
            size_t fdIdx = 0;
            for (size_t i = 0; i < attachmentCount; ++i) {
                int fd = (handles[i] >= 0 && fdIdx < receivedFds.size()) ? receivedFds[fdIdx++] : -1;
                fds[attachmentCount - i - 1] = UnixFileDescriptor { fd, UnixFileDescriptor::Adopt };
            }

            if (bodySize != msgInfo.bodySize()) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - BODY SIZE MISMATCH: frame=%u, msgInfo=%zu\n", bodySize, msgInfo.bodySize());
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            const uint8_t* bodyPtr = bodySize > 0 ? (oolMsg.data + sizeof(IpcPacketFrameHeader) + (attachmentCount * sizeof(int32_t))) : nullptr;
            uint32_t computedChecksum = hajr_ipc_message_checksum(
                reinterpret_cast<const uint8_t*>(&msgInfo),
                sizeof(msgInfo),
                bodyPtr,
                bodySize
            );

            if (computedChecksum != receivedChecksum) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - CHECKSUM MISMATCH: expected 0x%08X, got 0x%08X\n", receivedChecksum, computedChecksum);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            if (!bodyPtr) {
                fprintf(stderr, "[ZAWRA] readyReadHandler - empty body (bodySize=%u), closing connection\n", bodySize);
                hajr_ipc_ool_release(&oolMsg);
                connectionDidClose();
                return;
            }

            std::unique_ptr<Decoder> decoder;
            if (reinterpret_cast<uintptr_t>(bodyPtr) % alignof(uint64_t) != 0) {
                decoder = Decoder::create(std::span<const uint8_t>(bodyPtr, bodySize), WTF::move(fds));
                hajr_ipc_ool_release(&oolMsg);
            } else {
                decoder = Decoder::create(
                    std::span<const uint8_t>(bodyPtr, bodySize),
                    [oolMsg](std::span<const uint8_t>) mutable {
                        hajr_ipc_ool_release(&oolMsg);
                    },
                    WTF::move(fds)
                );
            }
            if (decoder)
                processIncomingMessage(makeUniqueRefFromNonNullUniquePtr(WTF::move(decoder)));
            else {
                fprintf(stderr, "[ZAWRA] readyReadHandler - Decoder::create FAILED bodySize=%u, closing connection\n", bodySize);
                connectionDidClose();
                return;
            }
        }
        return;
    }

    // Socket fallback
    while (true) {
        ssize_t bytesRead = readBytesFromSocket(socketDescriptor(), m_readBuffer, m_fileDescriptors);

        if (bytesRead < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                return;

            if (errno == ECONNRESET) {
                connectionDidClose();
                return;
            }

            if (m_isConnected) {
                WTFLogAlways("Error receiving IPC message on socket %d in process %d: %s", socketDescriptor(), getpid(), safeStrerror(errno).data());
                connectionDidClose();
            }
            return;
        }

        if (!bytesRead) {
            connectionDidClose();
            return;
        }

        while (true) {
            if (!processMessage())
                break;
        }
    }
}

bool Connection::platformPrepareForOpen()
{
    if (m_hasHajrInfo)
        return true;
    if (setNonBlock(socketDescriptor()))
        return true;
    ASSERT_NOT_REACHED();
    return false;
}

void Connection::platformOpen()
{
    RefPtr<Connection> protectedThis(this);
    m_isConnected = true;

    uint64_t ring1 = 0, ring2 = 0;
    int sig1 = -1, sig2 = -1, pidfd = -1;
    bool haveHajrInfo = false;

    if (m_hasHajrInfo) {
        ring1 = m_hajrRing1;
        ring2 = m_hajrRing2;
        sig1 = m_hajrSig1;
        sig2 = m_hajrSig2;
        pidfd = m_hajrPidfd;
        haveHajrInfo = true;
        unsetHajrEnvironmentVariables();
    } else {
        const char* ring1Str = getenv("ZAWRA_HAJR_RING1");
        if (!ring1Str)
            ring1Str = getenv("ZAWRA_HAJR_INBOUND");
        const char* ring2Str = getenv("ZAWRA_HAJR_RING2");
        if (!ring2Str)
            ring2Str = getenv("ZAWRA_HAJR_OUTBOUND");
        const char* sig1Str = getenv("ZAWRA_HAJR_SIGNAL1");
        if (!sig1Str)
            sig1Str = getenv("ZAWRA_HAJR_INBOUND_SIGNAL");
        const char* sig2Str = getenv("ZAWRA_HAJR_SIGNAL2");
        if (!sig2Str)
            sig2Str = getenv("ZAWRA_HAJR_OUTBOUND_SIGNAL");
        const char* parentPidFDStr = getenv("ZAWRA_HAJR_PARENT_PIDFD");
        if (!parentPidFDStr)
            parentPidFDStr = getenv("ZAWRA_HAJR_PIDFD");

        if (ring1Str && ring2Str && sig1Str && sig2Str) {
            ring1 = strtoull(ring1Str, nullptr, 10);
            ring2 = strtoull(ring2Str, nullptr, 10);
            sig1 = atoi(sig1Str);
            sig2 = atoi(sig2Str);
            pidfd = parentPidFDStr ? atoi(parentPidFDStr) : -1;
            const char* fdTransferStr = getenv("ZAWRA_HAJR_FDTRANSFER");
            if (!fdTransferStr)
                fdTransferStr = getenv("ZAWRA_HAJR_FD_TRANSFER");
            if (fdTransferStr && m_fdTransferFd == -1)
                m_fdTransferFd = atoi(fdTransferStr);
            haveHajrInfo = true;
            unsetHajrEnvironmentVariables();
        }
    }

    if (haveHajrInfo) {
#if USE(GLIB)
        if (m_socket && m_socketDescriptor.value() != -1) {
            int sockFd = g_socket_get_fd(m_socket.get());
            if (sockFd == sig1 || sockFd == sig2) {
                int dupFd = dup(sockFd);
                if (sockFd == sig1)
                    sig1 = dupFd;
                if (sockFd == sig2)
                    sig2 = dupFd;
                m_socket = nullptr;
                m_socketDescriptor = { };
            }
        }
#endif

        if (!m_isServer && pidfd == -1) {
#if OS(LINUX)
            int parentPidfd = syscall(__NR_pidfd_open, getppid(), 0);
            if (parentPidfd != -1)
                pidfd = parentPidfd;
            else
                fprintf(stderr, "[ZAWRA-ERROR] Connection::platformOpen: pidfd_open(ppid=%d) failed: errno=%d (%s)\n", static_cast<int>(getppid()), errno, safeStrerror(errno).data());
#else
            fprintf(stderr, "[ZAWRA] Connection::platformOpen: pidfd_open unsupported on non-Linux platform; skipping dynamic parent pidfd\n");
#endif
        }
        if (pidfd != -1)
            hajr_ipc_set_other_pidfd(pidfd);

        if (m_isServer) {
            m_inboundRing = static_cast<C_HardenedRingBuffer*>(Z_Hajr_MapBootstrapRingWithSignal(ring2, sig2));
            m_outboundRing = static_cast<C_HardenedRingBuffer*>(Z_Hajr_MapBootstrapRingWithSignal(ring1, sig1));
        } else {
            m_inboundRing = static_cast<C_HardenedRingBuffer*>(Z_Hajr_MapBootstrapRingWithSignal(ring1, sig1));
            m_outboundRing = static_cast<C_HardenedRingBuffer*>(Z_Hajr_MapBootstrapRingWithSignal(ring2, sig2));
        }
        if (!m_inboundRing || !m_outboundRing) {
            fprintf(stderr, "[ZAWRA-ERROR] Connection::platformOpen: Z_Hajr_MapBootstrapRingWithSignal failed (isServer=%d inbound=%p outbound=%p ring1=%llu ring2=%llu sig1=%d sig2=%d)\n",
                m_isServer, (void*)m_inboundRing, (void*)m_outboundRing,
                (unsigned long long)ring1, (unsigned long long)ring2, sig1, sig2);
        }
        m_isHajrEnabled = (m_inboundRing && m_outboundRing);
        LOG(IPC, "[HAJR-CONN] platformOpen: this=%p isServer=%d m_isHajrEnabled=%d inbound=%p outbound=%p inboundSig=%d outboundSig=%d maxInlineSize=%zu ring1=%llu ring2=%llu sig1=%d sig2=%d pidfd=%d",
            (void*)this, m_isServer, m_isHajrEnabled,
            (void*)m_inboundRing, (void*)m_outboundRing,
            m_inboundRing ? hajr_ring_get_signal_fd(m_inboundRing) : -1,
            m_outboundRing ? hajr_ring_get_signal_fd(m_outboundRing) : -1,
            maxInlineSize,
            (unsigned long long)ring1, (unsigned long long)ring2, sig1, sig2, pidfd);

#if USE(GLIB)
        if (m_isHajrEnabled) {
            int hajrFd = hajr_ring_get_signal_fd(m_inboundRing);
            if (hajrFd == -1)
                fprintf(stderr, "[ZAWRA-ERROR] Connection::platformOpen: hajr_ring_get_signal_fd(inboundRing) returned -1; cannot attach GLib poll source\n");
            else {
                int flags = fcntl(hajrFd, F_GETFL, 0);
                if (flags == -1)
                    fprintf(stderr, "[ZAWRA] Connection::platformOpen: fcntl(hajrFd=%d, F_GETFL) failed: errno=%d (%s)\n", hajrFd, errno, safeStrerror(errno).data());
                else if (fcntl(hajrFd, F_SETFL, flags | O_NONBLOCK) == -1)
                    fprintf(stderr, "[ZAWRA] Connection::platformOpen: fcntl(hajrFd=%d, F_SETFL, O_NONBLOCK) failed: errno=%d (%s)\n", hajrFd, errno, safeStrerror(errno).data());
                uintptr_t hajrToken = 0;
                {
                    Locker locker { hajrWatchLock() };
                    hajrToken = allocateHajrWatchTokenLocked();
                    hajrWatchesByToken().set(hajrToken, ThreadSafeWeakPtr<Connection> { *this });
                }
                m_hajrWatchId = zawra_wtf_run_loop_watch_fd(
                    &m_connectionQueue->runLoop(),
                    hajrFd,
                    kZrEventReadable | kZrEventHangup | kZrEventError,
                    Connection::hajrWatchCallback,
                    reinterpret_cast<void*>(hajrToken));
                if (!m_hajrWatchId) {
                    {
                        Locker locker { hajrWatchLock() };
                        hajrWatchesByToken().remove(hajrToken);
                    }
                    fprintf(stderr, "[ZAWRA-ERROR] Connection::platformOpen: zawra_wtf_run_loop_watch_fd failed for hajrFd=%d; closing connection\n", hajrFd);
                    m_connectionQueue->dispatch([protectedThis] {
                        protectedThis->connectionDidClose();
                    });
                } else {
                    Locker locker { hajrWatchLock() };
                    hajrWatchTokensById().set(m_hajrWatchId, hajrToken);
                }
            }
        }
#endif
    }

#if USE(GLIB)
    GSocket* monitorSocket = m_isHajrEnabled ? nullptr : m_socket.get();
    if (monitorSocket) {
#if defined(ZAWRA_USE_PURE_ZRUNTIME_LOOP)
        int socketFd = g_socket_get_fd(monitorSocket);
        if (socketFd < 0) {
            fprintf(stderr, "[ZAWRA-ERROR] Connection::platformOpen: g_socket_get_fd failed for non-Hajr socket (this=%p)\n", static_cast<void*>(this));
            m_connectionQueue->dispatch([protectedThis] {
                protectedThis->connectionDidClose();
            });
        } else {
            uintptr_t socketToken = 0;
            {
                Locker locker { hajrWatchLock() };
                socketToken = allocateHajrWatchTokenLocked();
                hajrWatchesByToken().set(socketToken, ThreadSafeWeakPtr<Connection> { *this });
            }
            m_hajrWatchId = zawra_wtf_run_loop_watch_fd(
                &m_connectionQueue->runLoop(),
                socketFd,
                kZrEventReadable | kZrEventHangup | kZrEventError,
                Connection::hajrWatchCallback,
                reinterpret_cast<void*>(socketToken));
            if (!m_hajrWatchId) {
                {
                    Locker locker { hajrWatchLock() };
                    hajrWatchesByToken().remove(socketToken);
                }
                fprintf(stderr, "[ZAWRA-ERROR] Connection::platformOpen: zawra_wtf_run_loop_watch_fd failed for non-Hajr socketFd=%d; closing connection\n", socketFd);
                m_connectionQueue->dispatch([protectedThis] {
                    protectedThis->connectionDidClose();
                });
            } else {
                Locker locker { hajrWatchLock() };
                hajrWatchTokensById().set(m_hajrWatchId, socketToken);
            }
        }
#else
        m_readSocketMonitor.start(monitorSocket, static_cast<GIOCondition>(G_IO_IN | G_IO_HUP | G_IO_ERR), m_connectionQueue->runLoop(), nullptr, [protectedThis](GIOCondition condition) -> gboolean {
            if (condition & (G_IO_HUP | G_IO_ERR)) {
                protectedThis->connectionDidClose();
                return G_SOURCE_REMOVE;
            }

            if (condition & G_IO_IN)
                protectedThis->readyReadHandler();

            return G_SOURCE_CONTINUE;
        });
#endif
    }
#endif

    if (!m_isHajrEnabled) {
        m_connectionQueue->dispatch([protectedThis] {
            protectedThis->readyReadHandler();
        });
    }
}

bool Connection::platformCanSendOutgoingMessages() const
{
    return true;
}

bool Connection::sendOutgoingMessage(UniqueRef<Encoder>&& encoder)
{
    static_assert(sizeof(MessageInfo) + attachmentMaxAmount * sizeof(size_t) <= messageMaxSize, "Attachments fit to message inline");

    UnixMessage outputMessage(encoder.get());
    if (outputMessage.attachments().size() > (attachmentMaxAmount - 1)) {
        ASSERT_NOT_REACHED();
        return false;
    }

    if (!m_isHajrEnabled) {
        size_t messageSizeWithBodyInline = sizeof(MessageInfo) + (outputMessage.attachments().size() * sizeof(AttachmentInfo)) + outputMessage.bodySize();
        if (messageSizeWithBodyInline > messageMaxSize && outputMessage.bodySize()) {
            if (!outputMessage.setBodyOutOfLine())
                return false;
        }
    }

    return sendOutputMessage(WTF::move(outputMessage));
}

bool Connection::sendOutputMessage(UnixMessage&& outputMessage)
{
    if (m_isHajrEnabled && m_outboundRing) {
        auto& messageInfo = outputMessage.messageInfo();
        auto& attachments = outputMessage.attachments();
        uint32_t attachmentCount = attachments.size();
        uint32_t inlineBodySize = messageInfo.isBodyOutOfLine() ? 0 : outputMessage.bodySize();
        const uint8_t* inlineBodyData = inlineBodySize ? outputMessage.body().data() : nullptr;

        uint32_t checksum = hajr_ipc_message_checksum(
            reinterpret_cast<const uint8_t*>(&messageInfo),
            sizeof(messageInfo),
            inlineBodyData,
            inlineBodySize
        );

        IpcPacketFrameHeader frameHeader {
            messageInfo,
            attachmentCount,
            inlineBodySize,
            checksum,
            0,
        };

        size_t totalPayloadSize = sizeof(IpcPacketFrameHeader) + (attachmentCount * sizeof(int32_t)) + inlineBodySize;
        Vector<uint8_t> payload;
        payload.grow(totalPayloadSize);

        // Typed framing: write header directly
        memcpy(payload.mutableSpan().data(), &frameHeader, sizeof(IpcPacketFrameHeader));

        // Typed framing: write attachment handles directly into typed array
        int32_t* handles = reinterpret_cast<int32_t*>(payload.mutableSpan().data() + sizeof(IpcPacketFrameHeader));
        size_t validFdCount = 0;
        for (size_t i = 0; i < attachmentCount; ++i) {
            int32_t handle = attachments[i].value();
            if (handle >= 0)
                validFdCount++;
            handles[i] = handle;
        }

        if (validFdCount > 0 && m_fdTransferFd == -1) {
            fprintf(stderr, "[ZAWRA] sendOutputMessage: %zu attachment FDs to send but m_fdTransferFd is invalid\n", validFdCount);
            connectionDidClose();
            return false;
        }

        // Write contiguous inline body payload (empty when body is out-of-line in SharedMemory)
        if (inlineBodySize > 0)
            memcpy(payload.mutableSpan().data() + sizeof(IpcPacketFrameHeader) + (attachmentCount * sizeof(int32_t)), inlineBodyData, inlineBodySize);

        // Bounded backpressure retry when outbound Hajr ring is full (returns 0)
        int32_t writeRes = 0;
        constexpr int maxWriteRetries = 500; // ~500ms total
        for (int attempt = 0; attempt < maxWriteRetries; ++attempt) {
            writeRes = hajr_ipc_send_with_ool(m_outboundRing, m_fdTransferFd, payload.span().data(), payload.size());
            if (writeRes != 0)
                break;
            int32_t sigRes = hajr_ring_signal(m_outboundRing);
            if (sigRes != 1)
                fprintf(stderr, "[ZAWRA] sendOutputMessage: hajr_ring_signal failed (rc=%d, attempt=%d)\n", sigRes, attempt);
            if (attempt < 10)
                sched_yield();
            else
                usleep(1000);
        }

        if (writeRes != 1 && writeRes != 2) {
            fprintf(stderr, "[ZAWRA] sendOutputMessage: hajr_ipc_send_with_ool failed (res=%d, payloadSize=%zu, inlineBodySize=%u, fullBodySize=%zu)\n",
                writeRes, payload.size(), inlineBodySize, outputMessage.bodySize());
            connectionDidClose();
            return false;
        }

        if (validFdCount > 0) {
            char dummy = 0;
            struct iovec iov;
            iov.iov_base = &dummy;
            iov.iov_len = 1;

            std::vector<char> cmsgBuf(CMSG_SPACE(sizeof(int) * validFdCount));
            struct msghdr msg;
            memset(&msg, 0, sizeof(msg));
            msg.msg_iov = &iov;
            msg.msg_iovlen = 1;
            msg.msg_control = cmsgBuf.data();
            msg.msg_controllen = cmsgBuf.size();

            struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg);
            cmsg->cmsg_level = SOL_SOCKET;
            cmsg->cmsg_type = SCM_RIGHTS;
            cmsg->cmsg_len = CMSG_LEN(sizeof(int) * validFdCount);

            int* fdPtr = reinterpret_cast<int*>(CMSG_DATA(cmsg));
            size_t fdIdx = 0;
            for (size_t i = 0; i < attachmentCount; ++i) {
                if (attachments[i].value() >= 0)
                    fdPtr[fdIdx++] = attachments[i].value();
            }

            while (true) {
                ssize_t sendResult = sendmsg(m_fdTransferFd, &msg, MSG_NOSIGNAL);
                if (sendResult >= 0)
                    break;
                if (errno == EINTR)
                    continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    struct pollfd pfd;
                    pfd.fd = m_fdTransferFd;
                    pfd.events = POLLOUT;
                    pfd.revents = 0;
                    int pollRes = poll(&pfd, 1, 500);
                    if (pollRes > 0 && (pfd.revents & POLLOUT))
                        continue;
                    if (pollRes < 0 && errno == EINTR)
                        continue;
                }
                fprintf(stderr, "[ZAWRA] sendOutputMessage: SCM_RIGHTS sendmsg failed fd=%d errno=%d (%s)\n", m_fdTransferFd, errno, safeStrerror(errno).data());
                connectionDidClose();
                return false;
            }
        }

        int32_t sigRes = hajr_ring_signal(m_outboundRing);
        if (sigRes != 1)
            fprintf(stderr, "[ZAWRA] sendOutputMessage: hajr_ring_signal (post-send) failed (rc=%d)\n", sigRes);
        return true;
    }

    if (m_isHajrEnabled) {
        fprintf(stderr, "[ZAWRA] sendOutputMessage: Hajr enabled but outbound ring is null\n");
        connectionDidClose();
        return false;
    }

    auto& messageInfo = outputMessage.messageInfo();
    struct msghdr message;
    memset(&message, 0, sizeof(message));

    struct iovec iov[3];
    memset(&iov, 0, sizeof(iov));

    message.msg_iov = iov;
    int iovLength = 1;

    iov[0].iov_base = reinterpret_cast<void*>(&messageInfo);
    iov[0].iov_len = sizeof(messageInfo);

    Vector<AttachmentInfo> attachmentInfo;
    MallocSpan<char> attachmentFDBuffer;

    auto& attachments = outputMessage.attachments();
    if (!attachments.isEmpty()) {
        int* fdPtr = nullptr;

        size_t validFdCount = std::count_if(attachments.begin(), attachments.end(),
            [](const Attachment& attachment) {
                return attachment.value() >= 0;
            });

        if (validFdCount > 0) {
            attachmentFDBuffer = MallocSpan<char>::zeroedMalloc(CMSG_SPACE(sizeof(int) * validFdCount));
            auto span = attachmentFDBuffer.mutableSpan();
            message.msg_control = span.data();
            message.msg_controllen = span.size();

            struct cmsghdr* cmsg = CMSG_FIRSTHDR(&message);
            cmsg->cmsg_level = SOL_SOCKET;
            cmsg->cmsg_type = SCM_RIGHTS;
            cmsg->cmsg_len = CMSG_LEN(sizeof(int) * validFdCount);

            fdPtr = reinterpret_cast<int*>(CMSG_DATA(cmsg));
        }

        attachmentInfo.grow(attachments.size());

        size_t fdIndex = 0;
        for (size_t i = 0; i < attachments.size(); ++i) {
            if (attachments[i].value() >= 0) {
                ASSERT(fdPtr);
                fdPtr[fdIndex++] = attachments[i].value();
            } else
                attachmentInfo[i].setNull();
        }

        iov[iovLength].iov_base = attachmentInfo.mutableSpan().data();
        iov[iovLength].iov_len = sizeof(AttachmentInfo) * attachments.size();
        ++iovLength;
    }

    if (!messageInfo.isBodyOutOfLine() && outputMessage.bodySize()) {
        iov[iovLength].iov_base = reinterpret_cast<void*>(outputMessage.body().data());
        iov[iovLength].iov_len = outputMessage.bodySize();
        ++iovLength;
    }

    message.msg_iovlen = iovLength;

    while (sendmsg(socketDescriptor(), &message, MSG_NOSIGNAL) == -1) {
        if (errno == EINTR)
            continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            struct pollfd pollfd;

            pollfd.fd = socketDescriptor();
            pollfd.events = POLLOUT;
            pollfd.revents = 0;
            if (poll(&pollfd, 1, -1) == -1 && errno != EINTR)
                WTFLogAlways("Error polling IPC socket %d for write: %s", socketDescriptor(), safeStrerror(errno).data());
            continue;
        }

#if OS(LINUX)
        if (errno == EPIPE || errno == ECONNRESET)
#else
        if (errno == ECONNRESET)
#endif
        {
            connectionDidClose();
            return false;
        }

        if (m_isConnected)
            WTFLogAlways("Error sending IPC message: %s", safeStrerror(errno).data());
        return false;
    }

    return true;
}

std::optional<Connection::ConnectionIdentifierPair> Connection::createConnectionIdentifierPair()
{
    SocketPair socketPair = createPlatformConnection(SOCKET_TYPE);
    return { { Identifier { WTF::move(socketPair.server) }, ConnectionHandle { WTF::move(socketPair.client) } } };
}

void Connection::sendCredentials() const
{
}

} // namespace IPC

WTF_ALLOW_UNSAFE_BUFFER_USAGE_END
