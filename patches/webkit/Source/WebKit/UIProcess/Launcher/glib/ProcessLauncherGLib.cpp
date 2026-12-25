#include "config.h"
#include "ProcessLauncher.h"

#include "Connection.h"
#include "IPCUtilities.h"
#include "ProcessExecutablePath.h"
#include "ProcessProviderLibWPE.h"
#include <errno.h>
#include <fcntl.h>
#include <glib.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <wtf/FileSystem.h>
#include <wtf/RunLoop.h>
#include <wtf/SafeStrerror.h>
#include <wtf/ThreadSafeWeakPtr.h>
#include <wtf/UniStdExtras.h>
#include <wtf/glib/GUniquePtr.h>
#include <wtf/glib/Sandbox.h>
#include <wtf/text/CString.h>
#include <wtf/text/WTFString.h>

#if OS(LINUX)
#include <sys/prctl.h>
#include <sys/syscall.h>
#ifndef __NR_pidfd_open
#define __NR_pidfd_open 434
#endif
#endif

#if !USE(SYSTEM_MALLOC) && OS(LINUX)
#include <bmalloc/valgrind.h>
#endif

struct Zawra_Hajr_RingPair {
    uint64_t ring1_id;
    uint64_t ring2_id;
    int signal1_fd;
    int signal2_fd;
};

extern "C" int Z_Hajr_SpawnProcess(const char* path, const char** argv, int* out_socket);
extern "C" Zawra_Hajr_RingPair Z_Hajr_CreateRingPair(size_t size);

namespace WebKit {

namespace {

// Heap context for the Hajr child watch installed in launchProcess().
// Owned by GLib from g_child_watch_add() until the callback runs; the
// callback is the sole owner that deletes it. The weak (not strong) ref
// means the watch never extends the launcher's lifetime: if the launcher
// is destroyed first, GLib has still reaped the child before invoking
// the callback, and the callback simply frees this context.
struct HajrChildWatchContext {
    ThreadSafeWeakPtr<ProcessLauncher> launcher;
    GPid pid { 0 };
};

} // namespace

static bool isSandboxEnabled(const ProcessLauncher::LaunchOptions& launchOptions)
{
#if !USE(SYSTEM_MALLOC)
    if (RUNNING_ON_VALGRIND)
        return false;
#endif

    if (const char* sandboxEnv = g_getenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS")) {
        if (!strcmp(sandboxEnv, "1"))
            return false;
    }
    return launchOptions.extraInitializationData.get<HashTranslatorASCIILiteral>("enable-sandbox"_s) == "true"_s;
}

static void setHajrEnv(const char* name, const char* value, const char* processTypeName)
{
    if (!g_setenv(name, value, TRUE))
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s g_setenv(%s=%s) failed: errno=%d (%s)\n", processTypeName, name, value ? value : "(null)", errno, safeStrerror(errno).data());
}

static void setHajrBootstrapEnv(const char* processTypeName, const Zawra_Hajr_RingPair& ringPair, int parentPidFD, int fdTransferFd)
{
    GUniquePtr<gchar> ring1Str(g_strdup_printf("%" PRIu64, ringPair.ring1_id));
    GUniquePtr<gchar> ring2Str(g_strdup_printf("%" PRIu64, ringPair.ring2_id));
    GUniquePtr<gchar> sig1Str(g_strdup_printf("%d", ringPair.signal1_fd));
    GUniquePtr<gchar> sig2Str(g_strdup_printf("%d", ringPair.signal2_fd));
    GUniquePtr<gchar> parentPidFDStr(g_strdup_printf("%d", parentPidFD));
    GUniquePtr<gchar> fdTransferStr(g_strdup_printf("%d", fdTransferFd));

    setHajrEnv("ZAWRA_HAJR_RING1", ring1Str.get(), processTypeName);
    setHajrEnv("ZAWRA_HAJR_RING2", ring2Str.get(), processTypeName);
    setHajrEnv("ZAWRA_HAJR_SIGNAL1", sig1Str.get(), processTypeName);
    setHajrEnv("ZAWRA_HAJR_SIGNAL2", sig2Str.get(), processTypeName);
    setHajrEnv("ZAWRA_HAJR_PARENT_PIDFD", parentPidFDStr.get(), processTypeName);
    setHajrEnv("ZAWRA_HAJR_FDTRANSFER", fdTransferStr.get(), processTypeName);
}

static Zawra_Hajr_RingPair createHajrRingPair(const char* processTypeName, size_t size)
{
    Zawra_Hajr_RingPair ringPair = Z_Hajr_CreateRingPair(size);
    if (ringPair.ring1_id == UINT64_MAX || ringPair.ring2_id == UINT64_MAX || ringPair.signal1_fd == -1 || ringPair.signal2_fd == -1) {
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s Z_Hajr_CreateRingPair(size=%zu) returned invalid pair: ring1=%" PRIu64 " ring2=%" PRIu64 " sig1=%d sig2=%d\n",
            processTypeName, size, ringPair.ring1_id, ringPair.ring2_id, ringPair.signal1_fd, ringPair.signal2_fd);
    }
    return ringPair;
}

void ProcessLauncher::launchProcess()
{
    // Create a DGRAM socket pair for FD transfer via SCM_RIGHTS.
    // pidfd_getfd requires CAP_SYS_PTRACE which sandboxed children don't have,
    // so we use SCM_RIGHTS on a side-channel socket instead.
    int fdTransferFds[2] = { -1, -1 };
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, fdTransferFds) == -1) {
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: socketpair(AF_UNIX, SOCK_DGRAM) for FD transfer failed: errno=%d (%s)\n", errno, safeStrerror(errno).data());
        fdTransferFds[0] = -1;
        fdTransferFds[1] = -1;
    } else {
        if (fcntl(fdTransferFds[0], F_SETFD, FD_CLOEXEC) == -1)
            fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: fcntl(fdTransferFds[0]=%d, F_SETFD, FD_CLOEXEC) failed: errno=%d (%s)\n", fdTransferFds[0], errno, safeStrerror(errno).data());
        // Move parent end to a high fd (>= 200) so low-fd reuse/closure during
        // Z_Hajr_SpawnProcess() cannot overwrite fdTransferFds[0] with a non-socket
        // (ENOTSOCK) before didFinishLaunchingProcess() runs.
        int highFd = fcntl(fdTransferFds[0], F_DUPFD_CLOEXEC, 200);
        if (highFd != -1) {
            close(fdTransferFds[0]);
            fdTransferFds[0] = highFd;
        }
        // Prevent fdTransferFds[1] from leaking into unrelated forks; Hajr clears
        // FD_CLOEXEC on ZAWRA_HAJR_FDTRANSFER in the target child before execve.
        if (fcntl(fdTransferFds[1], F_SETFD, FD_CLOEXEC) == -1)
            fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: fcntl(fdTransferFds[1]=%d, F_SETFD, FD_CLOEXEC) failed: errno=%d (%s)\n", fdTransferFds[1], errno, safeStrerror(errno).data());
    }

    int parentPidFD = -1;
#if OS(LINUX)
    parentPidFD = syscall(__NR_pidfd_open, getpid(), 0);
    if (parentPidFD == -1)
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: pidfd_open(parent pid=%d) failed: errno=%d (%s)\n", static_cast<int>(getpid()), errno, safeStrerror(errno).data());
#else
    fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: pidfd_open unsupported on non-Linux platform; continuing with parentPidFD=-1\n");
#endif

    String executablePath;
    Zawra_Hajr_RingPair ringPair { UINT64_MAX, UINT64_MAX, -1, -1 };
    int webkitSocketFD = -1;
    const char* processTypeName = "Unknown";

    switch (m_launchOptions.processType) {
    case ProcessType::Web: {
        processTypeName = "Web";
        ringPair = createHajrRingPair(processTypeName, 1024 * 1024);
        setHajrBootstrapEnv(processTypeName, ringPair, parentPidFD, fdTransferFds[1]);
        fprintf(stderr, "[HAJR-CONN] launchProcess: processType=%s processIdentifier=%" PRIu64 " ring1=%" PRIu64 " ring2=%" PRIu64 " sig1=%d sig2=%d fdTransfer=%d parentPidFD=%d\n",
            processTypeName, (uint64_t)m_launchOptions.processIdentifier.toUInt64(), ringPair.ring1_id, ringPair.ring2_id,
            ringPair.signal1_fd, ringPair.signal2_fd, fdTransferFds[1], parentPidFD);
        webkitSocketFD = ringPair.signal1_fd;
        executablePath = executablePathOfWebProcess();
        break;
    }
    case ProcessType::Network: {
        processTypeName = "Network";
        ringPair = createHajrRingPair(processTypeName, 1024 * 1024);
        setHajrBootstrapEnv(processTypeName, ringPair, parentPidFD, fdTransferFds[1]);
        fprintf(stderr, "[HAJR-CONN] launchProcess: processType=%s processIdentifier=%" PRIu64 " ring1=%" PRIu64 " ring2=%" PRIu64 " sig1=%d sig2=%d fdTransfer=%d parentPidFD=%d\n",
            processTypeName, (uint64_t)m_launchOptions.processIdentifier.toUInt64(), ringPair.ring1_id, ringPair.ring2_id,
            ringPair.signal1_fd, ringPair.signal2_fd, fdTransferFds[1], parentPidFD);
        webkitSocketFD = ringPair.signal1_fd;
        executablePath = executablePathOfNetworkProcess();
        break;
    }
#if ENABLE(GPU_PROCESS)
    case ProcessType::GPU: {
        processTypeName = "GPU";
        ringPair = createHajrRingPair(processTypeName, 1024 * 1024);
        setHajrBootstrapEnv(processTypeName, ringPair, parentPidFD, fdTransferFds[1]);
        fprintf(stderr, "[HAJR-CONN] launchProcess: processType=%s processIdentifier=%" PRIu64 " ring1=%" PRIu64 " ring2=%" PRIu64 " sig1=%d sig2=%d fdTransfer=%d parentPidFD=%d\n",
            processTypeName, (uint64_t)m_launchOptions.processIdentifier.toUInt64(), ringPair.ring1_id, ringPair.ring2_id,
            ringPair.signal1_fd, ringPair.signal2_fd, fdTransferFds[1], parentPidFD);
        webkitSocketFD = ringPair.signal1_fd;
        executablePath = executablePathOfGPUProcess();
        break;
    }
#endif
    default:
        ASSERT_NOT_REACHED();
        return;
    }

    GUniquePtr<gchar> processIdentifier(g_strdup_printf("%" PRIu64, m_launchOptions.processIdentifier.toUInt64()));
    GUniquePtr<gchar> webkitSocket(g_strdup_printf("%d", webkitSocketFD));

    CString realExecutablePath = FileSystem::fileSystemRepresentation(executablePath);
    
    char* argv[4];
    argv[0] = const_cast<char*>(realExecutablePath.data());
    argv[1] = processIdentifier.get();
    argv[2] = webkitSocket.get();
    argv[3] = nullptr;

    m_processID = Z_Hajr_SpawnProcess(realExecutablePath.data(), const_cast<const char**>(argv), &webkitSocketFD);

    if (parentPidFD != -1) {
        if (close(parentPidFD) == -1)
            fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s close(parentPidFD=%d) failed: errno=%d (%s)\n", processTypeName, parentPidFD, errno, safeStrerror(errno).data());
    }
    if (fdTransferFds[1] != -1) {
        if (close(fdTransferFds[1]) == -1) // Child inherits this end via env var + CLOEXEC clear
            fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s close(fdTransferFds[1]=%d) failed: errno=%d (%s)\n", processTypeName, fdTransferFds[1], errno, safeStrerror(errno).data());
    }

    int childPidFD = -1;
#if OS(LINUX)
#ifndef PR_SET_PTRACER_ANY
#define PR_SET_PTRACER_ANY ((unsigned long)-1)
#endif
    if (prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0) == -1)
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s prctl(PR_SET_PTRACER) failed: errno=%d (%s)\n", processTypeName, errno, safeStrerror(errno).data());
    if (m_processID > 0) {
        childPidFD = syscall(__NR_pidfd_open, m_processID, 0);
        if (childPidFD == -1)
            fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s pidfd_open(child pid=%d) failed: errno=%d (%s)\n", processTypeName, static_cast<int>(m_processID), errno, safeStrerror(errno).data());
    }
#endif

    if (m_processID > 0) {
        // Bug #20: m_processID is Hajr's intermediate pidns supervisor, which
        // exits (forwarding the real process's status) once its grandchild
        // dies. Nothing reaped it, leaving a zombie under the UIProcess.
        // Install the sole reaper for this PID: g_child_watch_add() waits
        // for exactly this PID (per-PID source; cannot steal children owned
        // by GSubprocess elsewhere) and removes itself after dispatch, so
        // never g_source_remove() it -- removal would un-reap the child.
        // Deliberately not removed in platformInvalidate() either: even if
        // this launcher is destroyed first, the callback still runs, GLib
        // has already reaped the child, and the weak ref fails to lock.
        auto* watchContext = new HajrChildWatchContext { ThreadSafeWeakPtr { *this }, static_cast<GPid>(m_processID) };
        guint watchId = g_child_watch_add(watchContext->pid, +[](GPid, gint status, gpointer userData) {
            auto* context = static_cast<HajrChildWatchContext*>(userData);
            // GLib waitpid()ed the child before dispatching us: the zombie
            // is reaped here on every path (natural exit, crash, terminate).
            if (RefPtr<ProcessLauncher> launcher = context->launcher.get()) {
                if (launcher->processID() == context->pid)
                    launcher->m_processID = 0;
            }
            if (WIFEXITED(status))
                fprintf(stderr, "[HAJR-CONN] child watch: pid=%d exited status=%d\n", static_cast<int>(context->pid), WEXITSTATUS(status));
            else if (WIFSIGNALED(status))
                fprintf(stderr, "[HAJR-CONN] child watch: pid=%d killed by signal=%d\n", static_cast<int>(context->pid), WTERMSIG(status));
            delete context;
        }, watchContext);
        if (!watchId) {
            fprintf(stderr, "[HAJR-CONN] ProcessLauncher::launchProcess: processType=%s g_child_watch_add(pid=%d) failed\n", processTypeName, static_cast<int>(m_processID));
            delete watchContext;
        }
    }

    if (m_processID <= -1)
        g_error("Unable to spawn a new %s child process (%s) via Hajr: Z_Hajr_SpawnProcess returned %d", processTypeName, realExecutablePath.data(), static_cast<int>(m_processID));

    // UIProcess connection handle is signal2_fd
    int serverSocket = ringPair.signal2_fd;
    int fdTransferSendFd = fdTransferFds[0];
    if (fdTransferSendFd != -1) {
        int sockType = 0;
        socklen_t sockTypeLen = sizeof(sockType);
        if (getsockopt(fdTransferSendFd, SOL_SOCKET, SO_TYPE, &sockType, &sockTypeLen) != 0) {
            int savedErrno = errno;
            fprintf(stderr, "[HAJR-CONN] ERROR: fdTransferSendFd=%d is not a valid socket before dispatch: errno=%d (%s)\n",
                fdTransferSendFd, savedErrno, safeStrerror(savedErrno).data());
            if (savedErrno != EBADF) {
                while (close(fdTransferSendFd) == -1 && errno == EINTR) { }
            }
            fdTransferSendFd = -1;
        }
    }

    RunLoop::mainSingleton().dispatch([protectedThis = Ref { *this }, this, serverSocket, ringPair, childPidFD, fdTransferSendFd, processTypeName] {
        IPC::Connection::Identifier identifier { UnixFileDescriptor { serverSocket, UnixFileDescriptor::Borrow } };
        // Populate Hajr ring bootstrap info so the parent's platformOpen()
        // uses the correct ring pair per-connection (not global env vars).
        identifier.hasHajrInfo = true;
        identifier.hajrRing1 = ringPair.ring1_id;
        identifier.hajrRing2 = ringPair.ring2_id;
        identifier.hajrSig1 = ringPair.signal1_fd;
        identifier.hajrSig2 = ringPair.signal2_fd;
        identifier.hajrPidfd = childPidFD;
        identifier.hajrFdTransferFd = fdTransferSendFd;
        fprintf(stderr, "[HAJR-CONN] didFinishLaunching: processType=%s pid=%d ring1=%" PRIu64 " ring2=%" PRIu64 " sig1=%d sig2=%d serverSocket=%d fdTransferSendFd=%d\n",
            processTypeName, (int)m_processID, ringPair.ring1_id, ringPair.ring2_id,
            ringPair.signal1_fd, ringPair.signal2_fd, serverSocket, fdTransferSendFd);
        didFinishLaunchingProcess(m_processID, std::move(identifier));
    });
    fprintf(stderr, "[CRASH-V2] launchProcess: dispatch complete, returning\n");
}

void ProcessLauncher::terminateProcess()
{
    if (m_isLaunching) {
        invalidate();
        return;
    }

    if (!m_processID)
        return;

    // Signal only. Reaping is owned solely by the g_child_watch_add() in
    // launchProcess(), which reaps asynchronously and clears m_processID
    // when it fires; zeroing it here keeps a second terminateProcess() (or
    // one racing an already-reaped PID) from signalling a recycled PID.
#if USE(LIBWPE) && !ENABLE(BUBBLEWRAP_SANDBOX)
    if (ProcessProviderLibWPE::singleton().isEnabled())
        ProcessProviderLibWPE::singleton().kill(m_processID);
    else if (kill(m_processID, SIGKILL) == -1)
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::terminateProcess: kill(pid=%d, SIGKILL) failed: errno=%d (%s)\n", static_cast<int>(m_processID), errno, safeStrerror(errno).data());
#else
    if (kill(m_processID, SIGKILL) == -1)
        fprintf(stderr, "[HAJR-CONN] ProcessLauncher::terminateProcess: kill(pid=%d, SIGKILL) failed: errno=%d (%s)\n", static_cast<int>(m_processID), errno, safeStrerror(errno).data());
#endif

    m_processID = 0;
}

void ProcessLauncher::platformInvalidate()
{
    // Deliberately empty: do not remove the child watch here. Its context
    // holds only a ThreadSafeWeakPtr, so it stays valid (and keeps sole
    // ownership of reaping m_processID) even after invalidation/destruction,
    // and the GLib source removes itself once the child has been reaped.
}

} // namespace WebKit
