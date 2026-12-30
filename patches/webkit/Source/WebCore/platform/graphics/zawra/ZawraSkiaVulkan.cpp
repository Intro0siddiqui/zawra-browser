#include "config.h"
#include "ZawraSkiaVulkan.h"

#if USE(SKIA) && defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN

#include "include/core/SkData.h"
#include "include/gpu/ganesh/GrContextOptions.h"
#include "include/gpu/ganesh/vk/GrVkDirectContext.h"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <sys/stat.h>
#include <unistd.h>

#define ZVK_LOG(msg, ...) do { \
    std::fprintf(stderr, "[ZAWRA-SKIA-VK] " msg "\n", ##__VA_ARGS__); \
    std::fflush(stderr); \
} while (0)

namespace WebCore {

namespace {

VkDeviceSize alignDown(VkDeviceSize value, VkDeviceSize alignment)
{
    if (alignment <= 1)
        return value;
    return (value / alignment) * alignment;
}

VkDeviceSize alignUp(VkDeviceSize value, VkDeviceSize alignment)
{
    if (alignment <= 1)
        return value;
    VkDeviceSize rem = value % alignment;
    return rem == 0 ? value : value + (alignment - rem);
}

constexpr uint32_t kInvalidMemoryTypeIndex = std::numeric_limits<uint32_t>::max();

} // namespace

sk_sp<ZawraSkiaVulkanMemoryAllocator> ZawraSkiaVulkanMemoryAllocator::create(const ZawraVulkanContext& ctx)
{
    if (!ctx.instance || !ctx.physical_device || !ctx.device
        || !ctx.get_instance_proc_addr || !ctx.get_device_proc_addr) {
        ZVK_LOG("ERROR: ZawraSkiaVulkanMemoryAllocator::create received null handle(s) in ZawraVulkanContext");
        return nullptr;
    }

    auto allocator = sk_sp<ZawraSkiaVulkanMemoryAllocator>(new ZawraSkiaVulkanMemoryAllocator(
        reinterpret_cast<VkInstance>(ctx.instance),
        reinterpret_cast<VkPhysicalDevice>(ctx.physical_device),
        reinterpret_cast<VkDevice>(ctx.device),
        reinterpret_cast<PFN_vkGetInstanceProcAddr>(ctx.get_instance_proc_addr),
        reinterpret_cast<PFN_vkGetDeviceProcAddr>(ctx.get_device_proc_addr)));

    if (!allocator->initProcsAndProperties()) {
        ZVK_LOG("ERROR: ZawraSkiaVulkanMemoryAllocator failed to resolve required Vulkan procs");
        return nullptr;
    }
    return allocator;
}

ZawraSkiaVulkanMemoryAllocator::ZawraSkiaVulkanMemoryAllocator(
    VkInstance instance,
    VkPhysicalDevice physicalDevice,
    VkDevice device,
    PFN_vkGetInstanceProcAddr getInstanceProcAddr,
    PFN_vkGetDeviceProcAddr getDeviceProcAddr)
    : m_instance(instance)
    , m_physicalDevice(physicalDevice)
    , m_device(device)
    , m_getInstanceProcAddr(getInstanceProcAddr)
    , m_getDeviceProcAddr(getDeviceProcAddr)
{
}

ZawraSkiaVulkanMemoryAllocator::~ZawraSkiaVulkanMemoryAllocator()
{
    std::lock_guard<std::mutex> lock(m_mutex);
    if (!m_allocations.empty()) {
        ZVK_LOG("WARNING: ZawraSkiaVulkanMemoryAllocator destroyed with %zu live allocation(s); freeing",
            m_allocations.size());
        for (auto& [key, alloc] : m_allocations) {
            if (alloc->mappedPtr && m_unmapMemory)
                m_unmapMemory(m_device, alloc->memory);
            if (alloc->memory != VK_NULL_HANDLE && m_freeMemory)
                m_freeMemory(m_device, alloc->memory, nullptr);
        }
        m_allocations.clear();
        m_totalAllocated = 0;
        m_totalUsed = 0;
    }
}

bool ZawraSkiaVulkanMemoryAllocator::initProcsAndProperties()
{
    auto loadInstanceProc = [this](const char* name) -> PFN_vkVoidFunction {
        return m_getInstanceProcAddr(m_instance, name);
    };
    auto loadDeviceProc = [this](const char* name) -> PFN_vkVoidFunction {
        return m_getDeviceProcAddr(m_device, name);
    };

    m_getMemoryProperties = reinterpret_cast<PFN_vkGetPhysicalDeviceMemoryProperties>(
        loadInstanceProc("vkGetPhysicalDeviceMemoryProperties"));
    m_getDeviceProperties = reinterpret_cast<PFN_vkGetPhysicalDeviceProperties>(
        loadInstanceProc("vkGetPhysicalDeviceProperties"));

    m_getImageMemoryRequirements = reinterpret_cast<PFN_vkGetImageMemoryRequirements>(
        loadDeviceProc("vkGetImageMemoryRequirements"));
    m_getBufferMemoryRequirements = reinterpret_cast<PFN_vkGetBufferMemoryRequirements>(
        loadDeviceProc("vkGetBufferMemoryRequirements"));
    m_allocateMemory = reinterpret_cast<PFN_vkAllocateMemory>(
        loadDeviceProc("vkAllocateMemory"));
    m_freeMemory = reinterpret_cast<PFN_vkFreeMemory>(
        loadDeviceProc("vkFreeMemory"));
    m_mapMemory = reinterpret_cast<PFN_vkMapMemory>(
        loadDeviceProc("vkMapMemory"));
    m_unmapMemory = reinterpret_cast<PFN_vkUnmapMemory>(
        loadDeviceProc("vkUnmapMemory"));
    m_flushMappedMemoryRanges = reinterpret_cast<PFN_vkFlushMappedMemoryRanges>(
        loadDeviceProc("vkFlushMappedMemoryRanges"));
    m_invalidateMappedMemoryRanges = reinterpret_cast<PFN_vkInvalidateMappedMemoryRanges>(
        loadDeviceProc("vkInvalidateMappedMemoryRanges"));

    if (!m_getMemoryProperties || !m_getDeviceProperties
        || !m_getImageMemoryRequirements || !m_getBufferMemoryRequirements
        || !m_allocateMemory || !m_freeMemory
        || !m_mapMemory || !m_unmapMemory
        || !m_flushMappedMemoryRanges || !m_invalidateMappedMemoryRanges) {
        ZVK_LOG("ERROR: One or more required Vulkan function pointers returned null");
        return false;
    }

    m_getMemoryProperties(m_physicalDevice, &m_memoryProperties);
    VkPhysicalDeviceProperties deviceProps {};
    m_getDeviceProperties(m_physicalDevice, &deviceProps);
    m_nonCoherentAtomSize = std::max<VkDeviceSize>(1, deviceProps.limits.nonCoherentAtomSize);
    ZVK_LOG("Allocator initialized: memoryTypes=%u nonCoherentAtomSize=%llu",
        m_memoryProperties.memoryTypeCount,
        static_cast<unsigned long long>(m_nonCoherentAtomSize));
    return true;
}

uint32_t ZawraSkiaVulkanMemoryAllocator::findMemoryTypeIndex(
    uint32_t typeFilter,
    VkMemoryPropertyFlags required,
    VkMemoryPropertyFlags preferred) const
{
    uint32_t fallback = kInvalidMemoryTypeIndex;
    for (uint32_t i = 0; i < m_memoryProperties.memoryTypeCount; ++i) {
        if (!(typeFilter & (1u << i)))
            continue;
        VkMemoryPropertyFlags props = m_memoryProperties.memoryTypes[i].propertyFlags;
        if ((props & required) != required)
            continue;
        if ((props & preferred) == preferred)
            return i;
        if (fallback == kInvalidMemoryTypeIndex)
            fallback = i;
    }
    return fallback;
}

VkResult ZawraSkiaVulkanMemoryAllocator::allocateFromRequirements(
    const VkMemoryRequirements& reqs,
    uint32_t memoryTypeIndex,
    uint32_t allocationPropertyFlags,
    VkImage dedicatedImage,
    VkBuffer dedicatedBuffer,
    skgpu::VulkanBackendMemory* outMemory)
{
    if (!outMemory) {
        ZVK_LOG("ERROR: allocateFromRequirements called with null outMemory");
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    if (memoryTypeIndex == kInvalidMemoryTypeIndex || memoryTypeIndex >= m_memoryProperties.memoryTypeCount) {
        ZVK_LOG("ERROR: No suitable Vulkan memory type (typeFilter=0x%x)", reqs.memoryTypeBits);
        return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    }

    VkMemoryDedicatedAllocateInfo dedicatedInfo {};
    VkMemoryAllocateInfo allocInfo {};
    allocInfo.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    allocInfo.allocationSize = reqs.size;
    allocInfo.memoryTypeIndex = memoryTypeIndex;

    if (allocationPropertyFlags & kDedicatedAllocation_AllocationPropertyFlag) {
        dedicatedInfo.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO;
        dedicatedInfo.image = dedicatedImage;
        dedicatedInfo.buffer = dedicatedBuffer;
        allocInfo.pNext = &dedicatedInfo;
    }

    VkDeviceMemory deviceMemory = VK_NULL_HANDLE;
    VkResult res = m_allocateMemory(m_device, &allocInfo, nullptr, &deviceMemory);
    if (res != VK_SUCCESS) {
        ZVK_LOG("ERROR: vkAllocateMemory failed (result=%d size=%llu memType=%u)",
            static_cast<int>(res),
            static_cast<unsigned long long>(reqs.size),
            memoryTypeIndex);
        return res;
    }

    VkMemoryPropertyFlags typeProps = m_memoryProperties.memoryTypes[memoryTypeIndex].propertyFlags;
    uint32_t allocFlags = 0;
    if (typeProps & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) {
        allocFlags |= skgpu::VulkanAlloc::kMappable_Flag;
        if (!(typeProps & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT))
            allocFlags |= skgpu::VulkanAlloc::kNoncoherent_Flag;
    }
    if (typeProps & VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT)
        allocFlags |= skgpu::VulkanAlloc::kLazilyAllocated_Flag;

    auto alloc = std::make_unique<Allocation>();
    alloc->memory = deviceMemory;
    alloc->size = reqs.size;
    alloc->offset = 0;
    alloc->flags = allocFlags;

    if (allocationPropertyFlags & kPersistentlyMapped_AllocationPropertyFlag) {
        if (!(allocFlags & skgpu::VulkanAlloc::kMappable_Flag)) {
            ZVK_LOG("ERROR: kPersistentlyMapped requested on non-mappable memory type %u", memoryTypeIndex);
            m_freeMemory(m_device, deviceMemory, nullptr);
            return VK_ERROR_MEMORY_MAP_FAILED;
        }
        void* mapped = nullptr;
        res = m_mapMemory(m_device, deviceMemory, 0, reqs.size, 0, &mapped);
        if (res != VK_SUCCESS) {
            ZVK_LOG("ERROR: vkMapMemory failed for persistent mapping (result=%d)", static_cast<int>(res));
            m_freeMemory(m_device, deviceMemory, nullptr);
            return res;
        }
        alloc->mappedPtr = mapped;
        alloc->persistentlyMapped = true;
    }

    auto backendHandle = reinterpret_cast<skgpu::VulkanBackendMemory>(alloc.get());
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        m_totalAllocated += reqs.size;
        m_totalUsed += reqs.size;
        m_allocations.emplace(backendHandle, std::move(alloc));
    }

    *outMemory = backendHandle;
    return VK_SUCCESS;
}

VkResult ZawraSkiaVulkanMemoryAllocator::allocateImageMemory(
    VkImage image,
    uint32_t allocationPropertyFlags,
    skgpu::VulkanBackendMemory* memory)
{
    if (image == VK_NULL_HANDLE) {
        ZVK_LOG("ERROR: allocateImageMemory called with VK_NULL_HANDLE image");
        return VK_ERROR_INITIALIZATION_FAILED;
    }

    VkMemoryRequirements reqs {};
    m_getImageMemoryRequirements(m_device, image, &reqs);

    VkMemoryPropertyFlags required = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    VkMemoryPropertyFlags preferred = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    if (allocationPropertyFlags & kProtected_AllocationPropertyFlag)
        required |= VK_MEMORY_PROPERTY_PROTECTED_BIT;
    if (allocationPropertyFlags & kLazyAllocation_AllocationPropertyFlag)
        preferred |= VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT;

    uint32_t memType = findMemoryTypeIndex(reqs.memoryTypeBits, required, preferred);
    if (memType == kInvalidMemoryTypeIndex && (required & VK_MEMORY_PROPERTY_PROTECTED_BIT))
        return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    if (memType == kInvalidMemoryTypeIndex)
        memType = findMemoryTypeIndex(reqs.memoryTypeBits, 0, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);

    return allocateFromRequirements(reqs, memType, allocationPropertyFlags, image, VK_NULL_HANDLE, memory);
}

VkResult ZawraSkiaVulkanMemoryAllocator::allocateBufferMemory(
    VkBuffer buffer,
    BufferUsage usage,
    uint32_t allocationPropertyFlags,
    skgpu::VulkanBackendMemory* memory)
{
    if (buffer == VK_NULL_HANDLE) {
        ZVK_LOG("ERROR: allocateBufferMemory called with VK_NULL_HANDLE buffer");
        return VK_ERROR_INITIALIZATION_FAILED;
    }

    VkMemoryRequirements reqs {};
    m_getBufferMemoryRequirements(m_device, buffer, &reqs);

    VkMemoryPropertyFlags required = 0;
    VkMemoryPropertyFlags preferred = 0;

    switch (usage) {
    case BufferUsage::kGpuOnly:
        required = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        preferred = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        if (allocationPropertyFlags & kLazyAllocation_AllocationPropertyFlag)
            preferred |= VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT;
        break;
    case BufferUsage::kCpuWritesGpuReads:
        required = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        preferred = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
        break;
    case BufferUsage::kTransfersFromCpuToGpu:
        required = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        preferred = required;
        break;
    case BufferUsage::kTransfersFromGpuToCpu:
        required = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT;
        preferred = VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
        break;
    }

    if (allocationPropertyFlags & kProtected_AllocationPropertyFlag)
        required |= VK_MEMORY_PROPERTY_PROTECTED_BIT;

    uint32_t memType = findMemoryTypeIndex(reqs.memoryTypeBits, required, preferred);
    if (memType == kInvalidMemoryTypeIndex && usage == BufferUsage::kTransfersFromGpuToCpu)
        memType = findMemoryTypeIndex(reqs.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT, 0);

    return allocateFromRequirements(reqs, memType, allocationPropertyFlags, VK_NULL_HANDLE, buffer, memory);
}

void ZawraSkiaVulkanMemoryAllocator::getAllocInfo(
    const skgpu::VulkanBackendMemory& memory,
    skgpu::VulkanAlloc* alloc) const
{
    if (!alloc)
        return;

    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_allocations.find(memory);
    if (it == m_allocations.end()) {
        ZVK_LOG("ERROR: getAllocInfo called with unknown backend memory handle");
        *alloc = skgpu::VulkanAlloc {};
        return;
    }
    const Allocation* entry = it->second.get();
    alloc->fMemory = entry->memory;
    alloc->fOffset = entry->offset;
    alloc->fSize = entry->size;
    alloc->fFlags = entry->flags;
    alloc->fBackendMemory = memory;
}

void* ZawraSkiaVulkanMemoryAllocator::mapMemory(const skgpu::VulkanBackendMemory& memory)
{
    void* data = nullptr;
    VkResult res = mapMemory(memory, &data);
    return res == VK_SUCCESS ? data : nullptr;
}

VkResult ZawraSkiaVulkanMemoryAllocator::mapMemory(const skgpu::VulkanBackendMemory& memory, void** data)
{
    if (!data)
        return VK_ERROR_INITIALIZATION_FAILED;
    *data = nullptr;

    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_allocations.find(memory);
    if (it == m_allocations.end()) {
        ZVK_LOG("ERROR: mapMemory called with unknown backend memory handle");
        return VK_ERROR_MEMORY_MAP_FAILED;
    }

    Allocation* entry = it->second.get();
    if (!(entry->flags & skgpu::VulkanAlloc::kMappable_Flag)) {
        ZVK_LOG("ERROR: mapMemory called on non-mappable allocation");
        return VK_ERROR_MEMORY_MAP_FAILED;
    }

    if (entry->mappedPtr) {
        ++entry->mapCount;
        *data = entry->mappedPtr;
        return VK_SUCCESS;
    }

    void* mapped = nullptr;
    VkResult res = m_mapMemory(m_device, entry->memory, entry->offset, entry->size, 0, &mapped);
    if (res != VK_SUCCESS) {
        ZVK_LOG("ERROR: vkMapMemory failed (result=%d)", static_cast<int>(res));
        return res;
    }

    entry->mappedPtr = mapped;
    entry->mapCount = 1;
    *data = mapped;
    return VK_SUCCESS;
}

void ZawraSkiaVulkanMemoryAllocator::unmapMemory(const skgpu::VulkanBackendMemory& memory)
{
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_allocations.find(memory);
    if (it == m_allocations.end()) {
        ZVK_LOG("ERROR: unmapMemory called with unknown backend memory handle");
        return;
    }

    Allocation* entry = it->second.get();
    if (entry->persistentlyMapped) {
        if (entry->mapCount > 0)
            --entry->mapCount;
        return;
    }

    if (entry->mapCount > 0)
        --entry->mapCount;

    if (entry->mapCount == 0 && entry->mappedPtr) {
        m_unmapMemory(m_device, entry->memory);
        entry->mappedPtr = nullptr;
    }
}

VkResult ZawraSkiaVulkanMemoryAllocator::flushOrInvalidate(
    const skgpu::VulkanBackendMemory& memory,
    VkDeviceSize offset,
    VkDeviceSize size,
    bool isFlush)
{
    VkDeviceMemory deviceMemory = VK_NULL_HANDLE;
    VkDeviceSize allocOffset = 0;
    VkDeviceSize allocSize = 0;
    bool nonCoherent = false;

    {
        std::lock_guard<std::mutex> lock(m_mutex);
        auto it = m_allocations.find(memory);
        if (it == m_allocations.end()) {
            ZVK_LOG("ERROR: %s called with unknown backend memory handle",
                isFlush ? "flushMemory" : "invalidateMemory");
            return VK_ERROR_INITIALIZATION_FAILED;
        }
        const Allocation* entry = it->second.get();
        deviceMemory = entry->memory;
        allocOffset = entry->offset;
        allocSize = entry->size;
        nonCoherent = (entry->flags & skgpu::VulkanAlloc::kNoncoherent_Flag) != 0;
    }

    if (!nonCoherent || size == 0)
        return VK_SUCCESS;

    if (offset >= allocSize) {
        ZVK_LOG("ERROR: %s offset (%llu) >= allocSize (%llu)",
            isFlush ? "flushMemory" : "invalidateMemory",
            static_cast<unsigned long long>(offset),
            static_cast<unsigned long long>(allocSize));
        return VK_ERROR_INITIALIZATION_FAILED;
    }

    VkDeviceSize rangeOffset = allocOffset + offset;
    VkDeviceSize rangeEnd = (size == VK_WHOLE_SIZE)
        ? (allocOffset + allocSize)
        : std::min<VkDeviceSize>(allocOffset + allocSize, rangeOffset + size);

    VkDeviceSize alignedOffset = alignDown(rangeOffset, m_nonCoherentAtomSize);
    VkDeviceSize alignedEnd = alignUp(rangeEnd, m_nonCoherentAtomSize);
    VkDeviceSize alignedSize = (alignedEnd >= allocOffset + allocSize)
        ? VK_WHOLE_SIZE
        : (alignedEnd - alignedOffset);

    VkMappedMemoryRange range {};
    range.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE;
    range.memory = deviceMemory;
    range.offset = alignedOffset;
    range.size = alignedSize;

    VkResult res = isFlush
        ? m_flushMappedMemoryRanges(m_device, 1, &range)
        : m_invalidateMappedMemoryRanges(m_device, 1, &range);

    if (res != VK_SUCCESS) {
        ZVK_LOG("ERROR: %s failed (result=%d offset=%llu size=%llu)",
            isFlush ? "vkFlushMappedMemoryRanges" : "vkInvalidateMappedMemoryRanges",
            static_cast<int>(res),
            static_cast<unsigned long long>(alignedOffset),
            static_cast<unsigned long long>(alignedSize));
    }
    return res;
}

VkResult ZawraSkiaVulkanMemoryAllocator::flushMemory(
    const skgpu::VulkanBackendMemory& memory,
    VkDeviceSize offset,
    VkDeviceSize size)
{
    return flushOrInvalidate(memory, offset, size, /*isFlush=*/true);
}

VkResult ZawraSkiaVulkanMemoryAllocator::invalidateMemory(
    const skgpu::VulkanBackendMemory& memory,
    VkDeviceSize offset,
    VkDeviceSize size)
{
    return flushOrInvalidate(memory, offset, size, /*isFlush=*/false);
}

void ZawraSkiaVulkanMemoryAllocator::freeMemory(const skgpu::VulkanBackendMemory& memory)
{
    std::unique_ptr<Allocation> entry;
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        auto it = m_allocations.find(memory);
        if (it == m_allocations.end()) {
            ZVK_LOG("ERROR: freeMemory called with unknown backend memory handle");
            return;
        }
        entry = std::move(it->second);
        m_allocations.erase(it);
        if (m_totalAllocated >= entry->size)
            m_totalAllocated -= entry->size;
        else
            m_totalAllocated = 0;
        if (m_totalUsed >= entry->size)
            m_totalUsed -= entry->size;
        else
            m_totalUsed = 0;
    }

    if (entry->mappedPtr)
        m_unmapMemory(m_device, entry->memory);
    if (entry->memory != VK_NULL_HANDLE)
        m_freeMemory(m_device, entry->memory, nullptr);
}

std::pair<uint64_t, uint64_t> ZawraSkiaVulkanMemoryAllocator::totalAllocatedAndUsedMemory() const
{
    std::lock_guard<std::mutex> lock(m_mutex);
    return { m_totalAllocated, m_totalUsed };
}

namespace {

// Per-thread GrDirectContexts share a single z-graphics VkDevice and VkQueue.
// Vulkan requires external synchronization on VkQueue operations; wrapping the
// queue entry points in fGetProc guarantees thread safety across WPEWebProcess
// and ThreadedCompositor without sharing GrResourceCache or shader compiler state.
std::mutex g_zawraVkQueueMutex;
PFN_vkQueueSubmit g_realVkQueueSubmit = nullptr;
PFN_vkQueueWaitIdle g_realVkQueueWaitIdle = nullptr;
PFN_vkQueueBindSparse g_realVkQueueBindSparse = nullptr;

VKAPI_ATTR VkResult VKAPI_CALL zawraVkQueueSubmit(
    VkQueue queue, uint32_t submitCount, const VkSubmitInfo* pSubmits, VkFence fence)
{
    std::lock_guard<std::mutex> lock(g_zawraVkQueueMutex);
    return g_realVkQueueSubmit ? g_realVkQueueSubmit(queue, submitCount, pSubmits, fence) : VK_ERROR_DEVICE_LOST;
}

VKAPI_ATTR VkResult VKAPI_CALL zawraVkQueueWaitIdle(VkQueue queue)
{
    std::lock_guard<std::mutex> lock(g_zawraVkQueueMutex);
    return g_realVkQueueWaitIdle ? g_realVkQueueWaitIdle(queue) : VK_ERROR_DEVICE_LOST;
}

VKAPI_ATTR VkResult VKAPI_CALL zawraVkQueueBindSparse(
    VkQueue queue, uint32_t bindInfoCount, const VkBindSparseInfo* pBindInfo, VkFence fence)
{
    std::lock_guard<std::mutex> lock(g_zawraVkQueueMutex);
    return g_realVkQueueBindSparse ? g_realVkQueueBindSparse(queue, bindInfoCount, pBindInfo, fence) : VK_ERROR_DEVICE_LOST;
}

} // namespace

std::unique_ptr<ZawraSkiaVulkanContext> ZawraSkiaVulkanContext::create()
{
    if (!ZG_Initialize()) {
        ZVK_LOG("ERROR: ZG_Initialize() failed");
        return nullptr;
    }

    void* surface = ZG_CreateSurface(nullptr, 1, 1);
    if (!surface) {
        ZVK_LOG("ERROR: ZG_CreateSurface(nullptr, 1, 1) failed");
        return nullptr;
    }

    ZawraVulkanContext vkCtx {};
    if (!ZG_GetVulkanContext(surface, &vkCtx)) {
        ZVK_LOG("ERROR: ZG_GetVulkanContext() failed");
        ZG_DestroySurface(surface);
        return nullptr;
    }

    auto allocator = ZawraSkiaVulkanMemoryAllocator::create(vkCtx);
    if (!allocator) {
        ZVK_LOG("ERROR: Failed to create ZawraSkiaVulkanMemoryAllocator");
        ZG_DestroySurface(surface);
        return nullptr;
    }

    auto getDeviceProcAddr = reinterpret_cast<PFN_vkGetDeviceProcAddr>(vkCtx.get_device_proc_addr);
    auto vkDevice = reinterpret_cast<VkDevice>(vkCtx.device);
    {
        std::lock_guard<std::mutex> lock(g_zawraVkQueueMutex);
        if (!g_realVkQueueSubmit)
            g_realVkQueueSubmit = reinterpret_cast<PFN_vkQueueSubmit>(getDeviceProcAddr(vkDevice, "vkQueueSubmit"));
        if (!g_realVkQueueWaitIdle)
            g_realVkQueueWaitIdle = reinterpret_cast<PFN_vkQueueWaitIdle>(getDeviceProcAddr(vkDevice, "vkQueueWaitIdle"));
        if (!g_realVkQueueBindSparse)
            g_realVkQueueBindSparse = reinterpret_cast<PFN_vkQueueBindSparse>(getDeviceProcAddr(vkDevice, "vkQueueBindSparse"));
    }

    auto result = std::unique_ptr<ZawraSkiaVulkanContext>(new ZawraSkiaVulkanContext());
    result->m_zgSurface = surface;
    result->m_vkContext = vkCtx;
    result->m_allocator = std::move(allocator);
    result->resolveExportProcs();

    ZVK_LOG("Initialized shared z-graphics Vulkan device for per-thread GrDirectContexts (apiVersion=0x%x queueFamily=%u dmabufExport=%d)",
        vkCtx.api_version, vkCtx.graphics_queue_family, result->supportsDMABufExport() ? 1 : 0);
    return result;
}

sk_sp<GrDirectContext> ZawraSkiaVulkanContext::createGrContext(const GrContextOptions& options) const
{
    auto getInstanceProcAddr = reinterpret_cast<PFN_vkGetInstanceProcAddr>(m_vkContext.get_instance_proc_addr);
    auto getDeviceProcAddr = reinterpret_cast<PFN_vkGetDeviceProcAddr>(m_vkContext.get_device_proc_addr);

    skgpu::VulkanBackendContext backendContext {};
    backendContext.fInstance = reinterpret_cast<VkInstance>(m_vkContext.instance);
    backendContext.fPhysicalDevice = reinterpret_cast<VkPhysicalDevice>(m_vkContext.physical_device);
    backendContext.fDevice = reinterpret_cast<VkDevice>(m_vkContext.device);
    backendContext.fQueue = reinterpret_cast<VkQueue>(m_vkContext.queue);
    backendContext.fGraphicsQueueIndex = m_vkContext.graphics_queue_family;
    backendContext.fMaxAPIVersion = m_vkContext.api_version;
    backendContext.fMemoryAllocator = m_allocator;
    backendContext.fGetProc = [getInstanceProcAddr, getDeviceProcAddr](
        const char* procName, VkInstance instance, VkDevice device) -> PFN_vkVoidFunction {
        if (device != VK_NULL_HANDLE && procName) {
            if (std::strcmp(procName, "vkQueueSubmit") == 0)
                return reinterpret_cast<PFN_vkVoidFunction>(&zawraVkQueueSubmit);
            if (std::strcmp(procName, "vkQueueWaitIdle") == 0)
                return reinterpret_cast<PFN_vkVoidFunction>(&zawraVkQueueWaitIdle);
            if (std::strcmp(procName, "vkQueueBindSparse") == 0)
                return reinterpret_cast<PFN_vkVoidFunction>(&zawraVkQueueBindSparse);
            return getDeviceProcAddr(device, procName);
        }
        return getInstanceProcAddr(instance, procName);
    };

    sk_sp<GrDirectContext> grContext = GrDirectContexts::MakeVulkan(backendContext, options);
    if (!grContext) {
        ZVK_LOG("ERROR: GrDirectContexts::MakeVulkan() returned null for thread (apiVersion=0x%x queueFamily=%u)",
            m_vkContext.api_version, m_vkContext.graphics_queue_family);
        return nullptr;
    }

    ZVK_LOG("Created thread-local GrDirectContext via z-graphics Vulkan (apiVersion=0x%x queueFamily=%u dmabufExport=%d)",
        m_vkContext.api_version, m_vkContext.graphics_queue_family, supportsDMABufExport() ? 1 : 0);
    return grContext;
}

ZawraSkiaVulkanContext::~ZawraSkiaVulkanContext()
{
    m_allocator.reset();
    if (m_zgSurface) {
        ZG_DestroySurface(m_zgSurface);
        m_zgSurface = nullptr;
    }
}

void ZawraSkiaVulkanContext::resolveExportProcs()
{
    auto instance = reinterpret_cast<VkInstance>(m_vkContext.instance);
    auto device = reinterpret_cast<VkDevice>(m_vkContext.device);
    auto getInstanceProc = reinterpret_cast<PFN_vkGetInstanceProcAddr>(m_vkContext.get_instance_proc_addr);
    auto getDeviceProc = reinterpret_cast<PFN_vkGetDeviceProcAddr>(m_vkContext.get_device_proc_addr);
    if (!instance || !device || !getInstanceProc || !getDeviceProc)
        return;

    m_getMemoryProperties = reinterpret_cast<PFN_vkGetPhysicalDeviceMemoryProperties>(
        getInstanceProc(instance, "vkGetPhysicalDeviceMemoryProperties"));
    m_createImage = reinterpret_cast<PFN_vkCreateImage>(getDeviceProc(device, "vkCreateImage"));
    m_destroyImage = reinterpret_cast<PFN_vkDestroyImage>(getDeviceProc(device, "vkDestroyImage"));
    m_getImageMemoryRequirements = reinterpret_cast<PFN_vkGetImageMemoryRequirements>(
        getDeviceProc(device, "vkGetImageMemoryRequirements"));
    m_allocateMemory = reinterpret_cast<PFN_vkAllocateMemory>(getDeviceProc(device, "vkAllocateMemory"));
    m_freeMemory = reinterpret_cast<PFN_vkFreeMemory>(getDeviceProc(device, "vkFreeMemory"));
    m_bindImageMemory = reinterpret_cast<PFN_vkBindImageMemory>(getDeviceProc(device, "vkBindImageMemory"));
    m_getImageSubresourceLayout = reinterpret_cast<PFN_vkGetImageSubresourceLayout>(
        getDeviceProc(device, "vkGetImageSubresourceLayout"));
    m_getMemoryFdKHR = reinterpret_cast<PFN_vkGetMemoryFdKHR>(getDeviceProc(device, "vkGetMemoryFdKHR"));
    m_createFence = reinterpret_cast<PFN_vkCreateFence>(getDeviceProc(device, "vkCreateFence"));
    m_destroyFence = reinterpret_cast<PFN_vkDestroyFence>(getDeviceProc(device, "vkDestroyFence"));
    m_getFenceFdKHR = reinterpret_cast<PFN_vkGetFenceFdKHR>(getDeviceProc(device, "vkGetFenceFdKHR"));
}

std::optional<ZawraVulkanExportableImage> ZawraSkiaVulkanContext::createExportableImage(uint32_t width, uint32_t height) const
{
    if (!width || !height) {
        ZVK_LOG("ERROR: createExportableImage called with zero extent (%ux%u)", width, height);
        return std::nullopt;
    }
    if (!m_getMemoryProperties || !m_createImage || !m_destroyImage || !m_getImageMemoryRequirements
        || !m_allocateMemory || !m_freeMemory || !m_bindImageMemory || !m_getImageSubresourceLayout
        || !m_getMemoryFdKHR) {
        ZVK_LOG("ERROR: createExportableImage unavailable (missing Vulkan DMA-BUF export procs)");
        return std::nullopt;
    }

    auto physicalDevice = reinterpret_cast<VkPhysicalDevice>(m_vkContext.physical_device);
    auto device = reinterpret_cast<VkDevice>(m_vkContext.device);

    VkExternalMemoryImageCreateInfo externalInfo {};
    externalInfo.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO;
    externalInfo.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;

    VkImageCreateInfo imageInfo {};
    imageInfo.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO;
    imageInfo.pNext = &externalInfo;
    imageInfo.imageType = VK_IMAGE_TYPE_2D;
    imageInfo.format = VK_FORMAT_B8G8R8A8_UNORM;
    imageInfo.extent = { width, height, 1 };
    imageInfo.mipLevels = 1;
    imageInfo.arrayLayers = 1;
    imageInfo.samples = VK_SAMPLE_COUNT_1_BIT;
    imageInfo.tiling = VK_IMAGE_TILING_LINEAR;
    imageInfo.usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT
        | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    imageInfo.sharingMode = VK_SHARING_MODE_EXCLUSIVE;
    imageInfo.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;

    VkImage image = VK_NULL_HANDLE;
    VkResult res = m_createImage(device, &imageInfo, nullptr, &image);
    if (res != VK_SUCCESS) {
        ZVK_LOG("ERROR: vkCreateImage (exportable %ux%u) failed (result=%d)", width, height, static_cast<int>(res));
        return std::nullopt;
    }

    VkMemoryRequirements memReqs {};
    m_getImageMemoryRequirements(device, image, &memReqs);

    VkPhysicalDeviceMemoryProperties memProps {};
    m_getMemoryProperties(physicalDevice, &memProps);

    uint32_t memTypeIndex = kInvalidMemoryTypeIndex;
    for (uint32_t i = 0; i < memProps.memoryTypeCount; ++i) {
        if (!(memReqs.memoryTypeBits & (1u << i)))
            continue;
        if (memProps.memoryTypes[i].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) {
            memTypeIndex = i;
            break;
        }
        if (memTypeIndex == kInvalidMemoryTypeIndex)
            memTypeIndex = i;
    }
    if (memTypeIndex == kInvalidMemoryTypeIndex) {
        ZVK_LOG("ERROR: No suitable Vulkan memory type for exportable image (bits=0x%x)", memReqs.memoryTypeBits);
        m_destroyImage(device, image, nullptr);
        return std::nullopt;
    }

    VkExportMemoryAllocateInfo exportAllocInfo {};
    exportAllocInfo.sType = VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO;
    exportAllocInfo.handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;

    VkMemoryDedicatedAllocateInfo dedicatedInfo {};
    dedicatedInfo.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO;
    dedicatedInfo.pNext = &exportAllocInfo;
    dedicatedInfo.image = image;

    VkMemoryAllocateInfo allocInfo {};
    allocInfo.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO;
    allocInfo.pNext = &dedicatedInfo;
    allocInfo.allocationSize = memReqs.size;
    allocInfo.memoryTypeIndex = memTypeIndex;

    VkDeviceMemory memory = VK_NULL_HANDLE;
    res = m_allocateMemory(device, &allocInfo, nullptr, &memory);
    if (res != VK_SUCCESS) {
        ZVK_LOG("ERROR: vkAllocateMemory (exportable %ux%u) failed (result=%d)", width, height, static_cast<int>(res));
        m_destroyImage(device, image, nullptr);
        return std::nullopt;
    }

    res = m_bindImageMemory(device, image, memory, 0);
    if (res != VK_SUCCESS) {
        ZVK_LOG("ERROR: vkBindImageMemory (exportable %ux%u) failed (result=%d)", width, height, static_cast<int>(res));
        m_freeMemory(device, memory, nullptr);
        m_destroyImage(device, image, nullptr);
        return std::nullopt;
    }

    VkImageSubresource subresource {};
    subresource.aspectMask = VK_IMAGE_ASPECT_COLOR_BIT;
    subresource.mipLevel = 0;
    subresource.arrayLayer = 0;
    VkSubresourceLayout layout {};
    m_getImageSubresourceLayout(device, image, &subresource, &layout);

    VkMemoryGetFdInfoKHR fdInfo {};
    fdInfo.sType = VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR;
    fdInfo.memory = memory;
    fdInfo.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT;

    int dmabufFd = -1;
    res = m_getMemoryFdKHR(device, &fdInfo, &dmabufFd);
    if (res != VK_SUCCESS || dmabufFd < 0) {
        ZVK_LOG("ERROR: vkGetMemoryFdKHR (DMA-BUF %ux%u) failed (result=%d fd=%d)", width, height, static_cast<int>(res), dmabufFd);
        m_freeMemory(device, memory, nullptr);
        m_destroyImage(device, image, nullptr);
        return std::nullopt;
    }

    ZawraVulkanExportableImage out {};
    out.image = image;
    out.memory = memory;
    out.format = VK_FORMAT_B8G8R8A8_UNORM;
    out.width = width;
    out.height = height;
    out.drmFormat = 0x34325241u; // DRM_FORMAT_ARGB8888
    out.drmModifier = 0;         // DRM_FORMAT_MOD_LINEAR
    out.stride = static_cast<uint32_t>(layout.rowPitch);
    out.offset = static_cast<uint32_t>(layout.offset);
    out.dmabufFd = dmabufFd;
    return out;
}

void ZawraSkiaVulkanContext::destroyExportableImage(ZawraVulkanExportableImage& img) const
{
    auto device = reinterpret_cast<VkDevice>(m_vkContext.device);
    if (img.dmabufFd >= 0) {
        ::close(img.dmabufFd);
        img.dmabufFd = -1;
    }
    if (img.image != VK_NULL_HANDLE && device && m_destroyImage) {
        m_destroyImage(device, img.image, nullptr);
        img.image = VK_NULL_HANDLE;
    }
    if (img.memory != VK_NULL_HANDLE && device && m_freeMemory) {
        m_freeMemory(device, img.memory, nullptr);
        img.memory = VK_NULL_HANDLE;
    }
    img.width = 0;
    img.height = 0;
    img.stride = 0;
    img.offset = 0;
}

namespace {

constexpr uint8_t kShaderCacheMagic[8] = { 'Z', 'W', 'S', 'K', 'V', 'K', '0', '1' };
constexpr uint32_t kShaderCacheVersion = 1;
constexpr uint32_t kMaxShaderCacheEntries = 65536;
constexpr uint32_t kMaxShaderCacheKeySize = 1024u * 1024u;
constexpr uint32_t kMaxShaderCacheValueSize = 64u * 1024u * 1024u;

bool ensureParentDirectory(const std::string& filePath)
{
    auto lastSlash = filePath.find_last_of('/');
    if (lastSlash == std::string::npos || lastSlash == 0)
        return true;

    std::string dirPath = filePath.substr(0, lastSlash);
    std::string current;
    current.reserve(dirPath.size());

    size_t pos = 0;
    while (pos < dirPath.size()) {
        size_t next = dirPath.find('/', pos);
        if (next == std::string::npos)
            next = dirPath.size();

        std::string segment = dirPath.substr(pos, next - pos);
        if (next == 0) {
            current.push_back('/');
        } else if (!segment.empty()) {
            if (current.empty() && dirPath[0] == '/')
                current.push_back('/');
            else if (!current.empty() && current.back() != '/')
                current.push_back('/');
            current += segment;

            if (::mkdir(current.c_str(), 0700) != 0 && errno != EEXIST) {
                ZVK_LOG("WARNING: Failed to create shader cache directory '%s' (errno=%d)",
                    current.c_str(), errno);
                return false;
            }
        }
        pos = next + 1;
    }
    return true;
}

} // namespace

std::string ZawraSkiaPersistentCache::defaultCachePath()
{
    const char* xdgCacheHome = std::getenv("XDG_CACHE_HOME");
    if (xdgCacheHome && *xdgCacheHome)
        return std::string(xdgCacheHome) + "/zawra/skia_vk_shader_cache.bin";

    const char* home = std::getenv("HOME");
    if (home && *home)
        return std::string(home) + "/.cache/zawra/skia_vk_shader_cache.bin";

    return {};
}

ZawraSkiaPersistentCache::ZawraSkiaPersistentCache(std::string cachePath)
    : m_cachePath(std::move(cachePath))
{
    loadFromDisk();
}

ZawraSkiaPersistentCache::~ZawraSkiaPersistentCache()
{
    flush();
}

sk_sp<SkData> ZawraSkiaPersistentCache::load(const SkData& key)
{
    if (!key.data() || !key.size())
        return nullptr;

    std::string keyStr(static_cast<const char*>(key.data()), key.size());
    std::lock_guard<std::mutex> lock(m_mutex);
    auto it = m_entries.find(keyStr);
    if (it == m_entries.end())
        return nullptr;

    return SkData::MakeWithCopy(it->second.data(), it->second.size());
}

void ZawraSkiaPersistentCache::store(const SkData& key, const SkData& data)
{
    if (!key.data() || !key.size() || !data.data() || !data.size())
        return;
    if (key.size() > kMaxShaderCacheKeySize || data.size() > kMaxShaderCacheValueSize) {
        ZVK_LOG("WARNING: Skipping oversized shader cache entry (key=%zu val=%zu)",
            key.size(), data.size());
        return;
    }

    std::string keyStr(static_cast<const char*>(key.data()), key.size());
    std::vector<uint8_t> value(data.size());
    std::memcpy(value.data(), data.data(), data.size());

    std::lock_guard<std::mutex> lock(m_mutex);
    if (m_entries.find(keyStr) == m_entries.end() && m_entries.size() >= kMaxShaderCacheEntries) {
        ZVK_LOG("WARNING: Shader cache entry limit (%u) reached; dropping new entry",
            kMaxShaderCacheEntries);
        return;
    }
    m_entries.insert_or_assign(std::move(keyStr), std::move(value));
    m_dirty = true;
    // WPEWebProcess exits via _exit(0) on IPC disconnect without running static destructors,
    // so flush incrementally every 8 newly compiled shaders (atomic write + rename).
    if (++m_unsavedStores >= 8)
        saveToDiskLocked();
}

void ZawraSkiaPersistentCache::flush()
{
    std::lock_guard<std::mutex> lock(m_mutex);
    if (!m_dirty)
        return;
    saveToDiskLocked();
}

void ZawraSkiaPersistentCache::loadFromDisk()
{
    if (m_cachePath.empty())
        return;

    std::FILE* file = std::fopen(m_cachePath.c_str(), "rb");
    if (!file) {
        if (errno != ENOENT) {
            ZVK_LOG("WARNING: Could not open shader cache '%s' for reading (errno=%d)",
                m_cachePath.c_str(), errno);
        }
        return;
    }

    struct stat st {};
    if (::fstat(::fileno(file), &st) != 0 || st.st_size < 0) {
        ZVK_LOG("WARNING: Could not stat shader cache '%s' (errno=%d)",
            m_cachePath.c_str(), errno);
        std::fclose(file);
        return;
    }
    const uint64_t fileSize = static_cast<uint64_t>(st.st_size);
    if (fileSize < sizeof(kShaderCacheMagic) + sizeof(uint32_t) * 2) {
        ZVK_LOG("WARNING: Ignoring truncated shader cache '%s' (size=%llu)",
            m_cachePath.c_str(), static_cast<unsigned long long>(fileSize));
        std::fclose(file);
        return;
    }

    uint8_t magic[sizeof(kShaderCacheMagic)] {};
    uint32_t version = 0;
    uint32_t entryCount = 0;
    if (std::fread(magic, 1, sizeof(magic), file) != sizeof(magic)
        || std::memcmp(magic, kShaderCacheMagic, sizeof(kShaderCacheMagic)) != 0
        || std::fread(&version, sizeof(version), 1, file) != 1
        || version != kShaderCacheVersion
        || std::fread(&entryCount, sizeof(entryCount), 1, file) != 1
        || entryCount > kMaxShaderCacheEntries) {
        ZVK_LOG("WARNING: Ignoring corrupt or incompatible shader cache header in '%s'",
            m_cachePath.c_str());
        std::fclose(file);
        return;
    }

    uint64_t remaining = fileSize - (sizeof(kShaderCacheMagic) + sizeof(uint32_t) * 2);
    std::unordered_map<std::string, std::vector<uint8_t>> loaded;
    loaded.reserve(std::min<size_t>(entryCount, 4096));

    for (uint32_t i = 0; i < entryCount; ++i) {
        if (remaining < sizeof(uint32_t) * 2) {
            ZVK_LOG("WARNING: Truncated entry header in shader cache '%s'; discarding cache",
                m_cachePath.c_str());
            std::fclose(file);
            return;
        }
        uint32_t keyLen = 0;
        uint32_t valLen = 0;
        if (std::fread(&keyLen, sizeof(keyLen), 1, file) != 1
            || std::fread(&valLen, sizeof(valLen), 1, file) != 1) {
            ZVK_LOG("WARNING: Failed reading entry header in shader cache '%s'; discarding cache",
                m_cachePath.c_str());
            std::fclose(file);
            return;
        }
        remaining -= sizeof(uint32_t) * 2;

        if (keyLen == 0 || keyLen > kMaxShaderCacheKeySize
            || valLen == 0 || valLen > kMaxShaderCacheValueSize
            || static_cast<uint64_t>(keyLen) + static_cast<uint64_t>(valLen) > remaining) {
            ZVK_LOG("WARNING: Out-of-bounds entry in shader cache '%s' (key=%u val=%u rem=%llu); discarding cache",
                m_cachePath.c_str(), keyLen, valLen, static_cast<unsigned long long>(remaining));
            std::fclose(file);
            return;
        }

        std::string key(keyLen, '\0');
        std::vector<uint8_t> val(valLen);
        if (std::fread(key.data(), 1, keyLen, file) != keyLen
            || std::fread(val.data(), 1, valLen, file) != valLen) {
            ZVK_LOG("WARNING: Short read in shader cache '%s'; discarding cache",
                m_cachePath.c_str());
            std::fclose(file);
            return;
        }
        remaining -= static_cast<uint64_t>(keyLen) + static_cast<uint64_t>(valLen);
        loaded.insert_or_assign(std::move(key), std::move(val));
    }

    std::fclose(file);
    size_t loadedCount = loaded.size();
    {
        std::lock_guard<std::mutex> lock(m_mutex);
        m_entries = std::move(loaded);
        m_dirty = false;
    }
    ZVK_LOG("Loaded %zu shader cache entries from '%s'", loadedCount, m_cachePath.c_str());
}

bool ZawraSkiaPersistentCache::saveToDiskLocked() const
{
    if (m_cachePath.empty())
        return false;

    if (!ensureParentDirectory(m_cachePath))
        return false;

    std::string tmpPath = m_cachePath + ".tmp." + std::to_string(static_cast<long long>(::getpid()));
    std::FILE* file = std::fopen(tmpPath.c_str(), "wb");
    if (!file) {
        ZVK_LOG("WARNING: Could not open temp shader cache '%s' for writing (errno=%d)",
            tmpPath.c_str(), errno);
        return false;
    }

    bool ok = true;
    uint32_t version = kShaderCacheVersion;
    uint32_t entryCount = static_cast<uint32_t>(std::min<size_t>(m_entries.size(), kMaxShaderCacheEntries));
    if (std::fwrite(kShaderCacheMagic, 1, sizeof(kShaderCacheMagic), file) != sizeof(kShaderCacheMagic)
        || std::fwrite(&version, sizeof(version), 1, file) != 1
        || std::fwrite(&entryCount, sizeof(entryCount), 1, file) != 1) {
        ok = false;
    }

    uint32_t written = 0;
    for (const auto& [key, val] : m_entries) {
        if (!ok || written >= entryCount)
            break;
        uint32_t keyLen = static_cast<uint32_t>(key.size());
        uint32_t valLen = static_cast<uint32_t>(val.size());
        if (std::fwrite(&keyLen, sizeof(keyLen), 1, file) != 1
            || std::fwrite(&valLen, sizeof(valLen), 1, file) != 1
            || std::fwrite(key.data(), 1, keyLen, file) != keyLen
            || std::fwrite(val.data(), 1, valLen, file) != valLen) {
            ok = false;
            break;
        }
        ++written;
    }

    if (ok && (std::ferror(file) != 0 || std::fflush(file) != 0))
        ok = false;

    if (std::fclose(file) != 0)
        ok = false;

    if (!ok) {
        ::unlink(tmpPath.c_str());
        ZVK_LOG("WARNING: Failed writing shader cache '%s'", tmpPath.c_str());
        return false;
    }

    if (std::rename(tmpPath.c_str(), m_cachePath.c_str()) != 0) {
        int err = errno;
        ::unlink(tmpPath.c_str());
        ZVK_LOG("WARNING: Failed renaming shader cache '%s' -> '%s' (errno=%d)",
            tmpPath.c_str(), m_cachePath.c_str(), err);
        return false;
    }

    const_cast<ZawraSkiaPersistentCache*>(this)->m_dirty = false;
    const_cast<ZawraSkiaPersistentCache*>(this)->m_unsavedStores = 0;
    ZVK_LOG("Saved %u shader cache entries to '%s'", written, m_cachePath.c_str());
    return true;
}

VkFence ZawraSkiaVulkanContext::createExportableFence() const
{
    if (!supportsExternalFenceFd())
        return VK_NULL_HANDLE;

    auto device = reinterpret_cast<VkDevice>(m_vkContext.device);
    if (!device)
        return VK_NULL_HANDLE;

    VkExportFenceCreateInfo exportInfo {};
    exportInfo.sType = VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO;
    exportInfo.handleTypes = VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT;

    VkFenceCreateInfo fenceInfo {};
    fenceInfo.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO;
    fenceInfo.pNext = &exportInfo;

    VkFence fence = VK_NULL_HANDLE;
    VkResult res = m_createFence(device, &fenceInfo, nullptr, &fence);
    if (res != VK_SUCCESS) {
        ZVK_LOG("WARN: vkCreateFence(SYNC_FD) failed (VkResult=%d); falling back to synchronous flush", static_cast<int>(res));
        return VK_NULL_HANDLE;
    }
    return fence;
}

int ZawraSkiaVulkanContext::exportQueueSyncFenceFd(VkFence fence) const
{
    if (fence == VK_NULL_HANDLE || !m_getFenceFdKHR)
        return -1;

    auto device = reinterpret_cast<VkDevice>(m_vkContext.device);
    auto queue = reinterpret_cast<VkQueue>(m_vkContext.queue);
    if (!device || !queue)
        return -1;

    {
        std::lock_guard<std::mutex> lock(g_zawraVkQueueMutex);
        if (!g_realVkQueueSubmit)
            return -1;
        VkResult submitRes = g_realVkQueueSubmit(queue, 0, nullptr, fence);
        if (submitRes != VK_SUCCESS) {
            ZVK_LOG("WARN: vkQueueSubmit(fence-only) failed (VkResult=%d); falling back to synchronous flush", static_cast<int>(submitRes));
            return -1;
        }
    }

    VkFenceGetFdInfoKHR getFdInfo {};
    getFdInfo.sType = VK_STRUCTURE_TYPE_FENCE_GET_FD_INFO_KHR;
    getFdInfo.fence = fence;
    getFdInfo.handleType = VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT;

    int syncFd = -1;
    VkResult fdRes = m_getFenceFdKHR(device, &getFdInfo, &syncFd);
    if (fdRes != VK_SUCCESS || syncFd < 0) {
        ZVK_LOG("WARN: vkGetFenceFdKHR(SYNC_FD) failed (VkResult=%d, fd=%d); falling back to synchronous flush", static_cast<int>(fdRes), syncFd);
        return -1;
    }
    return syncFd;
}

void ZawraSkiaVulkanContext::destroyExportableFence(VkFence& fence) const
{
    if (fence == VK_NULL_HANDLE)
        return;

    auto device = reinterpret_cast<VkDevice>(m_vkContext.device);
    auto queue = reinterpret_cast<VkQueue>(m_vkContext.queue);
    if (queue) {
        std::lock_guard<std::mutex> lock(g_zawraVkQueueMutex);
        if (g_realVkQueueWaitIdle)
            g_realVkQueueWaitIdle(queue);
    }
    if (device && m_destroyFence)
        m_destroyFence(device, fence, nullptr);
    fence = VK_NULL_HANDLE;
}

} // namespace WebCore

#endif // USE(SKIA) && defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
