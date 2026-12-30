/*
 * Copyright (C) 2024 Igalia S.L.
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
#include "PlatformDisplay.h"

#if USE(SKIA)
#include "FontRenderOptions.h"
#include "GLContext.h"

WTF_IGNORE_WARNINGS_IN_THIRD_PARTY_CODE_BEGIN
#include <skia/core/SkColorSpace.h>
#include <skia/core/SkExecutor.h>
#include <skia/gpu/ganesh/GrBackendSurface.h>
#include <skia/gpu/ganesh/SkSurfaceGanesh.h>
#include <skia/gpu/ganesh/gl/GrGLBackendSurface.h>
#include <skia/gpu/ganesh/gl/GrGLDirectContext.h>
#include <skia/gpu/ganesh/gl/GrGLInterface.h>

#if USE(LIBEPOXY)
#include <epoxy/egl.h>
#include <skia/gpu/ganesh/gl/epoxy/GrGLMakeEpoxyEGLInterface.h>
#else
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <skia/gpu/ganesh/gl/egl/GrGLMakeEGLInterface.h>
#endif
WTF_IGNORE_WARNINGS_IN_THIRD_PARTY_CODE_END

#include <wtf/MemoryPressureHandler.h>
#include <wtf/NeverDestroyed.h>
#include <wtf/RAMSize.h>
#include <wtf/ThreadSafeWeakPtr.h>
#include <wtf/text/StringToIntegerConversion.h>

#if USE(LIBDRM)
#include <fcntl.h>
#include <unistd.h>
#include <wtf/unix/UnixFileDescriptor.h>
#include <xf86drm.h>
#endif

#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
#include "ZawraSkiaVulkan.h"
#include <algorithm>
#include <cstdio>
#include <cstring>
#endif

namespace WebCore {

#if PLATFORM(GTK) || PLATFORM(WPE)
#if CPU(X86) || CPU(X86_64)
// On x86 ot x86_64 we need at least 8 samples for the antialiasing result to be similar
// to non MSAA.
static const unsigned s_defaultSampleCount = 8;
#else
// On embedded, we sacrifice a bit of antialiasing quality to save memory and improve
// performance.
static const unsigned s_defaultSampleCount = 4;
#endif
#else
// Disable MSAA by default.
static const unsigned s_defaultSampleCount = 0;
#endif

#if !(PLATFORM(PLAYSTATION) && USE(COORDINATED_GRAPHICS))
static sk_sp<const GrGLInterface> skiaGLInterface()
{
    static NeverDestroyed<sk_sp<const GrGLInterface>> grGLInterface {
#if USE(LIBEPOXY)
        GrGLInterfaces::MakeEpoxyEGL()
#else
        GrGLInterfaces::MakeEGL()
#endif
    };

    return grGLInterface.get();
}

static thread_local RefPtr<SkiaGLContext> s_skiaGLContext;

#if USE(LIBDRM)
static inline bool isNewIntelDevice()
{
    auto eglDisplay = eglGetCurrentDisplay();
    if (eglDisplay == EGL_NO_DISPLAY)
        return false;

    if (!GLContext::isExtensionSupported(eglQueryString(nullptr, EGL_EXTENSIONS), "EGL_EXT_device_query"))
        return false;

    EGLDeviceEXT eglDevice;
    if (!eglQueryDisplayAttribEXT(eglDisplay, EGL_DEVICE_EXT, reinterpret_cast<EGLAttrib*>(&eglDevice)))
        return false;

    if (!GLContext::isExtensionSupported(eglQueryDeviceStringEXT(eglDevice, EGL_EXTENSIONS), "EGL_EXT_device_drm"))
        return false;

    const char* device = eglQueryDeviceStringEXT(eglDevice, EGL_DRM_DEVICE_FILE_EXT);
    if (!device || !*device)
        return false;

    auto fd = UnixFileDescriptor { open(device, O_RDWR | O_CLOEXEC), UnixFileDescriptor::Adopt };
    if (!fd)
        return false;

    drmDevicePtr drmDevice;
    if (drmGetDevice2(fd.value(), 0, &drmDevice))
        return false;

    if (drmDevice->bustype != DRM_BUS_PCI) {
        drmFreeDevice(&drmDevice);
        return false;
    }

    auto vendorID = drmDevice->deviceinfo.pci->vendor_id;
    auto deviceID = drmDevice->deviceinfo.pci->device_id;
    drmFreeDevice(&drmDevice);

    static constexpr uint32_t intelVendorID = 0x8086;
    if (vendorID != intelVendorID)
        return false;

    // On pre-Ice Lake Intel GPUs MSAA performance is not acceptable.
    uint32_t maskedDeviceID = deviceID & 0xFF00;
    switch (maskedDeviceID) {
    case 0x2900: // Broadwater
    case 0x2A00: // Broadwater or Eaglelake
    case 0x2E00: // Eaglelake
    case 0x0000: // Ironlake
    case 0x0100: // Ivybridge, Baytrail or Sandybridge
    case 0x0F00: // Baytrail
    case 0x0A00: // Apollolake or Haswell
    case 0x0400: // Haswell
    case 0x0C00: // Haswell
    case 0x0D00: // Haswell
    case 0x2200: // Cherrytrail
    case 0x1600: // Broadwell
    case 0x5A00: // Apollolake or Cannonlake
    case 0x1900: // Skylake
    case 0x1A00: // Apollolake
    case 0x3100: // Geminilake
    case 0x5900: // Amberlake or Kabylake
    case 0x8700: // Kabylake or Coffeelake
    case 0x3E00: // Whiskeylake or Coffeelake
    case 0x9B00: // Cometlake
        return false;
    case 0x8A00: // Icelake
    case 0x4500: // Elkhartlake
    case 0x4E00: // Jasperlake
    case 0x9A00: // Tigerlake
    case 0x4c00: // Rocketlake
    case 0x4900: // DG1
    case 0x4600: // Alderlake
    case 0x4F00: // Alchemist
    case 0x5600: // Alchemist
    case 0xA700: // Raptorlake
    case 0x7D00: // Arrowlake or Meteorlake
    case 0xB600: // Arrowlake or Meteorlake
    case 0x6400: // Lunarlake
    case 0xE200: // Battlemage
    case 0xB000: // Pantherlake
        return true;
    default:
        break;
    }

    return false;
}
#endif

static bool shouldAllowMSAAOnNewIntel()
{
#if USE(LIBDRM)
    static std::once_flag onceFlag;
    static bool allowMSAAOnNewIntel;
    std::call_once(onceFlag, [] {
        allowMSAAOnNewIntel = isNewIntelDevice();
    });
    return allowMSAAOnNewIntel;
#else
    return false;
#endif
}

static unsigned initializeMSAASampleCount(GrDirectContext* grContext)
{
    static std::once_flag onceFlag;
    static int sampleCount = s_defaultSampleCount;

    std::call_once(onceFlag, [grContext] {
        // Let the user override the default sample count if they want to.
        String envString = String::fromLatin1(getenv("WEBKIT_SKIA_MSAA_SAMPLE_COUNT"));
        if (!envString.isEmpty())
            sampleCount = parseInteger<unsigned>(envString).value_or(0);

        if (sampleCount <= 1) {
            // Values of 0 or 1 mean disabling MSAA.
            sampleCount = 0;
            return;
        }

        // Skia checks internally whether MSAA is supported, but also disables it for several platforms where it
        // knows there are bugs. The only way to know whether our sample count will work is trying to create a
        // surface with that value and check whether it works.
        auto imageInfo = SkImageInfo::Make(512, 512, kRGBA_8888_SkColorType, kPremul_SkAlphaType, SkColorSpace::MakeSRGB());
        SkSurfaceProps properties = FontRenderOptions::singleton().createSurfaceProps();
        auto surface = SkSurfaces::RenderTarget(grContext, skgpu::Budgeted::kNo, imageInfo, sampleCount, kTopLeft_GrSurfaceOrigin, &properties);

        // If the creation of the surface failed, disable MSAA.
        if (!surface)
            sampleCount = 0;
    });

    return sampleCount;
}

static constexpr size_t s_lowEndDeviceMemoryThresholdBytes = 2 * GB;
static constexpr size_t s_highEndDeviceMemoryThresholdBytes = 4 * GB;

static constexpr size_t s_lowEndDeviceGlyphCacheTextureMaximumBytes = 2 * MB;
static constexpr size_t s_lowEndMaxResourceCacheBytes = 48 * MB;
static constexpr size_t s_maxResourceCacheBytes = 80 * MB;

static std::optional<size_t> glyphCacheTextureMaximumBytes()
{
    size_t memorySize = WTF::ramSize();
    if (memorySize < s_lowEndDeviceMemoryThresholdBytes)
        return s_lowEndDeviceGlyphCacheTextureMaximumBytes;
    return std::nullopt;
}

static size_t initializeMaxResourceCacheBytes(GrDirectContext* grContext)
{
    size_t memorySize = WTF::ramSize();
    if (memorySize < s_lowEndDeviceMemoryThresholdBytes)
        grContext->setResourceCacheLimit(s_lowEndMaxResourceCacheBytes);
    else if (memorySize < s_highEndDeviceMemoryThresholdBytes)
        grContext->setResourceCacheLimit(s_maxResourceCacheBytes);
    // Use GrDirectContext default (256MB) for high end devices.
    return grContext->getResourceCacheLimit();
}

class SkiaGLContext : public ThreadSafeRefCountedAndCanMakeThreadSafeWeakPtr<SkiaGLContext> {
public:
    static Ref<SkiaGLContext> create(PlatformDisplay& display)
    {
        return adoptRef(*new SkiaGLContext(display));
    }

    static Ref<SkiaGLContext> create(std::unique_ptr<GLContext>&& glContext)
    {
        return adoptRef(*new SkiaGLContext(WTF::move(glContext)));
    }

    ~SkiaGLContext()
    {
        auto glContext = WTF::move(m_skiaGLContext);
        auto grContext = WTF::move(m_skiaGrContext);
        if (!glContext)
            return;

        // The context of a thread is destroyed when the thread exits, which can happen while the main thread
        // terminates the display. Once it is terminated, drop the Skia resources without calling into GL.
        RefPtr display = glContext->display();
        bool didRelease = display && display->runIfNotTerminated([&](EGLDisplay) {
            glContext->makeContextCurrent();
            grContext->releaseResourcesAndAbandonContext();
            grContext = nullptr;
        });
        if (!didRelease)
            grContext->abandonContext();
    }

    GLContext* skiaGLContext() const
    {
        Locker locker { m_lock };
        return m_skiaGLContext.get();
    }

    GrDirectContext* skiaGrContext() const
    {
        Locker locker { m_lock };
        return m_skiaGrContext.get();
    }

    unsigned sampleCount() const
    {
        return m_sampleCount;
    }

    size_t maxResourceCacheBytes() const
    {
        return m_maxResourceCacheBytes;
    }

    void releaseUnusedResources(WTF::Critical critical)
    {
        GLContext* skiaGLContext;
        GrDirectContext* skiaGrContext;
        {
            Locker locker { m_lock };
            if (!m_skiaGLContext)
                return;

            skiaGLContext = m_skiaGLContext.get();
            skiaGrContext = m_skiaGrContext.get();
        }

        ASSERT(skiaGLContext);
        ASSERT(skiaGrContext);

        GLContext::ScopedGLContextCurrent scopedCurrent(*skiaGLContext);
        switch (critical) {
        case Critical::No:
            skiaGrContext->purgeUnlockedResources(GrPurgeResourceOptions::kScratchResourcesOnly);
            break;
        case Critical::Yes:
            skiaGrContext->freeGpuResources();
            break;
        }
    }

private:
    explicit SkiaGLContext(PlatformDisplay& display)
        : SkiaGLContext(GLContext::createOffscreen(display))
    {
    }

    explicit SkiaGLContext(std::unique_ptr<GLContext>&& glContext)
    {
        if (!glContext || !glContext->makeContextCurrent())
            return;

        // FIXME: Add shader cache.
        GrContextOptions options;
        options.fAllowMSAAOnNewIntel = shouldAllowMSAAOnNewIntel();
        // Skia defaults this to true, which alters the texture2D() calls in all generated shaders,
        // applying a so-called negative LOD bias, forcing texture2D() sampling into a LOD-computing
        // lookup which is a slow-path in certain tiled GPUs (such as Vivante/etnaviv). Since we
        // don't use any mipmapping, it's safe to disable that, and avoid performance hits.
        options.fSharpenMipmappedTextures = false;
        thread_local std::unique_ptr<SkExecutor> s_executor = SkExecutor::MakeFIFOThreadPool(2);
        options.fExecutor = s_executor.get();
        if (auto bytes = glyphCacheTextureMaximumBytes())
            options.fGlyphCacheTextureMaximumBytes = *bytes;

        if (auto grContext = GrDirectContexts::MakeGL(skiaGLInterface(), options)) {
            m_skiaGLContext = WTF::move(glContext);
            m_skiaGrContext = WTF::move(grContext);
            m_sampleCount = initializeMSAASampleCount(m_skiaGrContext.get());
            m_maxResourceCacheBytes = initializeMaxResourceCacheBytes(m_skiaGrContext.get());
        }
    }

    std::unique_ptr<GLContext> m_skiaGLContext WTF_GUARDED_BY_LOCK(m_lock);
    sk_sp<GrDirectContext> m_skiaGrContext WTF_GUARDED_BY_LOCK(m_lock);
    mutable Lock m_lock;
    unsigned m_sampleCount { 0 };
    size_t m_maxResourceCacheBytes { 0 };
};
#endif

#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
static bool isSkiaCPURenderingForced()
{
    const char* env = getenv("WEBKIT_SKIA_ENABLE_CPU_RENDERING");
    return env && !std::strcmp(env, "1");
}

struct ThreadLocalZawraSkiaVulkanState {
    sk_sp<GrDirectContext> grContext;
    unsigned sampleCount { 0 };
    size_t maxResourceCacheBytes { 0 };
    bool initAttempted { false };
};

static thread_local ThreadLocalZawraSkiaVulkanState t_zawraSkiaVulkanState;

static ZawraSkiaPersistentCache& sharedZawraSkiaPersistentCache()
{
    static ZawraSkiaPersistentCache s_persistentCache;
    return s_persistentCache;
}

static GrContextOptions createZawraSkiaVulkanGrContextOptions()
{
    GrContextOptions options;
    // Deliberately avoid shouldAllowMSAAOnNewIntel() because it calls eglGetCurrentDisplay().
    options.fSharpenMipmappedTextures = false;
    // Per-thread executor matching upstream SkiaGLContext (no cross-thread GrDirectContext access).
    thread_local std::unique_ptr<SkExecutor> s_executor = SkExecutor::MakeFIFOThreadPool(2);
    options.fExecutor = s_executor.get();
    // ZawraSkiaPersistentCache is internally mutex-protected and safe to share across threads.
    options.fPersistentCache = &sharedZawraSkiaPersistentCache();
    if (auto bytes = glyphCacheTextureMaximumBytes())
        options.fGlyphCacheTextureMaximumBytes = *bytes;
    return options;
}

void ZawraSkiaVulkanContextDeleter::operator()(ZawraSkiaVulkanContext* context) const
{
    delete context;
}

ZawraSkiaVulkanContext* PlatformDisplay::ensureZawraSkiaVulkanContext() const
{
    if (isSkiaCPURenderingForced())
        return nullptr;

    {
        Locker locker { m_zawraSkiaVulkanLock };
        if (m_zawraSkiaVulkanInitAttempted)
            return m_zawraSkiaVulkanContext.get();
    }

    // Create shared VkDevice/allocator outside m_zawraSkiaVulkanLock so z-graphics
    // init never re-enters the non-recursive WTF::Lock (WebKit bug 335155).
    auto created = ZawraSkiaVulkanContext::create();
    if (!created) {
        std::fprintf(stderr,
            "[ZAWRA-SKIA-VK] ERROR: PlatformDisplay failed to initialize shared Vulkan device; falling back to nullptr/CPU Skia\n");
        std::fflush(stderr);
    }

    std::unique_ptr<ZawraSkiaVulkanContext, ZawraSkiaVulkanContextDeleter> toDestroy;
    ZawraSkiaVulkanContext* active = nullptr;
    {
        Locker locker { m_zawraSkiaVulkanLock };
        if (!m_zawraSkiaVulkanInitAttempted) {
            m_zawraSkiaVulkanInitAttempted = true;
            m_zawraSkiaVulkanContext.reset(created.release());
            active = m_zawraSkiaVulkanContext.get();
        } else {
            // Another thread won the init race; destroy our duplicate outside the lock.
            toDestroy.reset(created.release());
            active = m_zawraSkiaVulkanContext.get();
        }
    }
    return active;
}
#endif

GLContext* PlatformDisplay::skiaGLContext()
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced()) {
        ensureZawraSkiaVulkanContext();
        return nullptr;
    }
#endif
#if PLATFORM(GTK) || PLATFORM(WPE) || (PLATFORM(PLAYSTATION) && !USE(COORDINATED_GRAPHICS))
    if (!s_skiaGLContext) {
        s_skiaGLContext = SkiaGLContext::create(*this);
        m_skiaGLContexts.add(*s_skiaGLContext);
    }
    return s_skiaGLContext->skiaGLContext();
#else
    // The PlayStation OpenGL implementation does not dispatch to the context bound to
    // the current thread so Skia cannot use OpenGL with coordinated graphics.
    return nullptr;
#endif
}

bool PlatformDisplay::isSkiaVulkanActive() const
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (isSkiaCPURenderingForced())
        return false;
    return ensureZawraSkiaVulkanContext() != nullptr;
#else
    return false;
#endif
}

bool PlatformDisplay::makeSkiaContextCurrent()
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced())
        return ensureZawraSkiaVulkanContext() != nullptr;
#endif
    auto* glContext = skiaGLContext();
    return glContext && glContext->makeContextCurrent();
}

#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
ZawraSkiaVulkanContext* PlatformDisplay::zawraSkiaVulkanContext() const
{
    return ensureZawraSkiaVulkanContext();
}
#endif

void PlatformDisplay::makeSkiaGLContextCurrentIfExists()
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced())
        return;
#endif
#if PLATFORM(WIN)
    auto* display = &sharedDisplay();
#else
    auto* display = sharedDisplayIfExists();
    if (!display)
        return;
#endif
    if (auto* glContext = display->skiaGLContext())
        glContext->makeContextCurrent();
}

void PlatformDisplay::setSkiaGLContextForCurrentThread(std::unique_ptr<GLContext>&& glContext)
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced())
        return;
#endif
    if (!glContext) {
        clearSkiaGLContext();
        return;
    }
    ASSERT(!s_skiaGLContext);
    s_skiaGLContext = SkiaGLContext::create(WTF::move(glContext));
    m_skiaGLContexts.add(*s_skiaGLContext);
}

static GrDirectContext* ensureThreadLocalZawraSkiaGrContext(const PlatformDisplay& display)
{
    if (isSkiaCPURenderingForced())
        return nullptr;

    if (t_zawraSkiaVulkanState.initAttempted)
        return t_zawraSkiaVulkanState.grContext.get();

    auto* sharedDevice = display.zawraSkiaVulkanContext();
    if (!sharedDevice) {
        t_zawraSkiaVulkanState.initAttempted = true;
        return nullptr;
    }

    GrContextOptions options = createZawraSkiaVulkanGrContextOptions();
    auto grContext = sharedDevice->createGrContext(options);
    if (grContext) {
        t_zawraSkiaVulkanState.sampleCount = initializeMSAASampleCount(grContext.get());
        t_zawraSkiaVulkanState.maxResourceCacheBytes = initializeMaxResourceCacheBytes(grContext.get());
        std::fprintf(stderr,
            "[ZAWRA-SKIA-VK] PlatformDisplay initialized thread-local Vulkan GrDirectContext (sampleCount=%u maxCacheBytes=%zu)\n",
            t_zawraSkiaVulkanState.sampleCount, t_zawraSkiaVulkanState.maxResourceCacheBytes);
        std::fflush(stderr);
    } else {
        std::fprintf(stderr,
            "[ZAWRA-SKIA-VK] ERROR: Failed to create thread-local Vulkan GrDirectContext\n");
        std::fflush(stderr);
    }

    t_zawraSkiaVulkanState.grContext = std::move(grContext);
    t_zawraSkiaVulkanState.initAttempted = true;
    return t_zawraSkiaVulkanState.grContext.get();
}

GrDirectContext* PlatformDisplay::skiaGrContext() const
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced())
        return ensureThreadLocalZawraSkiaGrContext(*this);
#endif
    RELEASE_ASSERT(s_skiaGLContext);
    return s_skiaGLContext->skiaGrContext();
}

unsigned PlatformDisplay::msaaSampleCount() const
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced()) {
        ensureThreadLocalZawraSkiaGrContext(*this);
        return t_zawraSkiaVulkanState.sampleCount;
    }
#endif
    return s_skiaGLContext ? s_skiaGLContext->sampleCount() : 0;
}

size_t PlatformDisplay::maxSkiaResourceCacheBytes() const
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced()) {
        ensureThreadLocalZawraSkiaGrContext(*this);
        return t_zawraSkiaVulkanState.maxResourceCacheBytes;
    }
#endif
    return s_skiaGLContext ? s_skiaGLContext->maxResourceCacheBytes() : 0;
}

std::unique_lock<std::recursive_mutex> PlatformDisplay::lockSkiaVulkanContext() const
{
    // Each thread now owns an independent GrDirectContext sharing the z-graphics VkDevice,
    // and VkQueue operations are synchronized inside ZawraSkiaVulkan's queue wrappers.
    return {};
}

void PlatformDisplay::setSkiaVulkanMemoryBudget(bool isVisible) const
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (isSkiaCPURenderingForced())
        return;
    auto* grContext = t_zawraSkiaVulkanState.grContext.get();
    if (!grContext)
        return;
    size_t fullLimit = t_zawraSkiaVulkanState.maxResourceCacheBytes;
    static constexpr size_t s_backgroundResourceCacheLimitBytes = 16u * 1024u * 1024u;
    if (isVisible) {
        grContext->setResourceCacheLimit(fullLimit);
        std::fprintf(stderr,
            "[ZAWRA-SKIA-VK] Memory budget transition: visible (limit=%zu bytes)\n",
            fullLimit);
    } else {
        size_t bgLimit = std::min<size_t>(fullLimit, s_backgroundResourceCacheLimitBytes);
        grContext->setResourceCacheLimit(bgLimit);
        grContext->purgeUnlockedResources(GrPurgeResourceOptions::kScratchResourcesOnly);
        sharedZawraSkiaPersistentCache().flush();
        std::fprintf(stderr,
            "[ZAWRA-SKIA-VK] Memory budget transition: background (limit=%zu bytes, purged scratch resources)\n",
            bgLimit);
    }
    std::fflush(stderr);
#else
    UNUSED_PARAM(isVisible);
#endif
}

void PlatformDisplay::skiaReleaseUnusedResources(WTF::Critical critical)
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (!isSkiaCPURenderingForced()) {
        if (auto* grContext = t_zawraSkiaVulkanState.grContext.get()) {
            switch (critical) {
            case Critical::No:
                grContext->purgeUnlockedResources(GrPurgeResourceOptions::kScratchResourcesOnly);
                break;
            case Critical::Yes:
                grContext->freeGpuResources();
                break;
            }
        }
        return;
    }
#endif
    if (RefPtr skiaGLContext = s_skiaGLContext)
        skiaGLContext->releaseUnusedResources(critical);
}

void PlatformDisplay::clearSkiaGLContext()
{
#if defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
    if (t_zawraSkiaVulkanState.grContext) {
        t_zawraSkiaVulkanState.grContext->releaseResourcesAndAbandonContext();
        t_zawraSkiaVulkanState.grContext.reset();
    }
    t_zawraSkiaVulkanState.sampleCount = 0;
    t_zawraSkiaVulkanState.maxResourceCacheBytes = 0;
    t_zawraSkiaVulkanState.initAttempted = false;
    std::unique_ptr<ZawraSkiaVulkanContext, ZawraSkiaVulkanContextDeleter> contextToDestroy;
    {
        Locker locker { m_zawraSkiaVulkanLock };
        contextToDestroy = WTF::move(m_zawraSkiaVulkanContext);
        m_zawraSkiaVulkanInitAttempted = false;
        m_zawraSkiaVulkanSampleCount = 0;
        m_zawraSkiaVulkanMaxResourceCacheBytes = 0;
    }
    // Destroy outside m_zawraSkiaVulkanLock so teardown callbacks never re-enter the lock.
    contextToDestroy = nullptr;
#endif
    s_skiaGLContext = nullptr;
}

} // namespace WebCore

#endif // USE(SKIA)
