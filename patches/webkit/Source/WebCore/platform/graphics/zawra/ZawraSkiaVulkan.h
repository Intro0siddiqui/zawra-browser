#pragma once

#if USE(SKIA) && defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN

#include "include/core/SkRefCnt.h"
#include "include/gpu/ganesh/GrContextOptions.h"
#include "include/gpu/ganesh/GrDirectContext.h"
#include "include/gpu/vk/VulkanBackendContext.h"
#include "include/gpu/vk/VulkanMemoryAllocator.h"
#include "include/gpu/vk/VulkanTypes.h"
#include "include/private/gpu/vk/SkiaVulkan.h"

#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

extern "C" {
struct ZawraVulkanContext {
    void* instance;
    void* physical_device;
    void* device;
    void* queue;
    uint32_t graphics_queue_family;
    uint32_t api_version;
    void* get_instance_proc_addr;
    void* get_device_proc_addr;
};

bool ZG_Initialize();
void* ZG_CreateSurface(void* window, uint32_t width, uint32_t height);
void ZG_DestroySurface(void* surface);
bool ZG_GetVulkanContext(void* surface, ZawraVulkanContext* out_ctx);
}

static_assert(sizeof(void*) != 8 || sizeof(ZawraVulkanContext) == 56,
    "ZawraVulkanContext ABI size mismatch with z-graphics");

class GrDirectContext;
struct GrContextOptions;

namespace WebCore {

class ZawraSkiaVulkanMemoryAllocator final : public skgpu::VulkanMemoryAllocator {
public:
    static sk_sp<ZawraSkiaVulkanMemoryAllocator> create(const ZawraVulkanContext& ctx);
    ~ZawraSkiaVulkanMemoryAllocator() override;

    VkResult allocateImageMemory(VkImage image,
                                 uint32_t allocationPropertyFlags,
                                 skgpu::VulkanBackendMemory* memory) override;

    VkResult allocateBufferMemory(VkBuffer buffer,
                                  BufferUsage usage,
                                  uint32_t allocationPropertyFlags,
                                  skgpu::VulkanBackendMemory* memory) override;

    void getAllocInfo(const skgpu::VulkanBackendMemory& memory,
                      skgpu::VulkanAlloc* alloc) const override;

    void* mapMemory(const skgpu::VulkanBackendMemory& memory) override;
    VkResult mapMemory(const skgpu::VulkanBackendMemory& memory, void** data) override;
    void unmapMemory(const skgpu::VulkanBackendMemory& memory) override;

    VkResult flushMemory(const skgpu::VulkanBackendMemory& memory,
                         VkDeviceSize offset,
                         VkDeviceSize size) override;
    VkResult invalidateMemory(const skgpu::VulkanBackendMemory& memory,
                              VkDeviceSize offset,
                              VkDeviceSize size) override;

    void freeMemory(const skgpu::VulkanBackendMemory& memory) override;

    std::pair<uint64_t, uint64_t> totalAllocatedAndUsedMemory() const override;

private:
    struct Allocation {
        VkDeviceMemory memory { VK_NULL_HANDLE };
        VkDeviceSize size { 0 };
        VkDeviceSize offset { 0 };
        uint32_t flags { 0 };
        void* mappedPtr { nullptr };
        uint32_t mapCount { 0 };
        bool persistentlyMapped { false };
    };

    ZawraSkiaVulkanMemoryAllocator(VkInstance instance,
                                   VkPhysicalDevice physicalDevice,
                                   VkDevice device,
                                   PFN_vkGetInstanceProcAddr getInstanceProcAddr,
                                   PFN_vkGetDeviceProcAddr getDeviceProcAddr);

    bool initProcsAndProperties();
    uint32_t findMemoryTypeIndex(uint32_t typeFilter,
                                 VkMemoryPropertyFlags required,
                                 VkMemoryPropertyFlags preferred) const;
    VkResult allocateFromRequirements(const VkMemoryRequirements& reqs,
                                      uint32_t memoryTypeIndex,
                                      uint32_t allocationPropertyFlags,
                                      VkImage dedicatedImage,
                                      VkBuffer dedicatedBuffer,
                                      skgpu::VulkanBackendMemory* outMemory);
    VkResult flushOrInvalidate(const skgpu::VulkanBackendMemory& memory,
                               VkDeviceSize offset,
                               VkDeviceSize size,
                               bool isFlush);

    VkInstance m_instance { VK_NULL_HANDLE };
    VkPhysicalDevice m_physicalDevice { VK_NULL_HANDLE };
    VkDevice m_device { VK_NULL_HANDLE };
    PFN_vkGetInstanceProcAddr m_getInstanceProcAddr { nullptr };
    PFN_vkGetDeviceProcAddr m_getDeviceProcAddr { nullptr };

    PFN_vkGetPhysicalDeviceMemoryProperties m_getMemoryProperties { nullptr };
    PFN_vkGetPhysicalDeviceProperties m_getDeviceProperties { nullptr };
    PFN_vkGetImageMemoryRequirements m_getImageMemoryRequirements { nullptr };
    PFN_vkGetBufferMemoryRequirements m_getBufferMemoryRequirements { nullptr };
    PFN_vkAllocateMemory m_allocateMemory { nullptr };
    PFN_vkFreeMemory m_freeMemory { nullptr };
    PFN_vkMapMemory m_mapMemory { nullptr };
    PFN_vkUnmapMemory m_unmapMemory { nullptr };
    PFN_vkFlushMappedMemoryRanges m_flushMappedMemoryRanges { nullptr };
    PFN_vkInvalidateMappedMemoryRanges m_invalidateMappedMemoryRanges { nullptr };

    VkPhysicalDeviceMemoryProperties m_memoryProperties {};
    VkDeviceSize m_nonCoherentAtomSize { 1 };

    mutable std::mutex m_mutex;
    std::unordered_map<skgpu::VulkanBackendMemory, std::unique_ptr<Allocation>> m_allocations;
    uint64_t m_totalAllocated { 0 };
    uint64_t m_totalUsed { 0 };
};


struct ZawraVulkanExportableImage {
    VkImage image { VK_NULL_HANDLE };
    VkDeviceMemory memory { VK_NULL_HANDLE };
    VkFormat format { VK_FORMAT_B8G8R8A8_UNORM };
    uint32_t width { 0 };
    uint32_t height { 0 };
    uint32_t drmFormat { 0x34325241u }; // DRM_FORMAT_ARGB8888
    uint64_t drmModifier { 0 };         // DRM_FORMAT_MOD_LINEAR
    uint32_t stride { 0 };
    uint32_t offset { 0 };
    int dmabufFd { -1 };
};

class ZawraSkiaPersistentCache final : public GrContextOptions::PersistentCache {
public:
    static std::string defaultCachePath();

    explicit ZawraSkiaPersistentCache(std::string cachePath = defaultCachePath());
    ~ZawraSkiaPersistentCache() override;

    sk_sp<SkData> load(const SkData& key) override;
    void store(const SkData& key, const SkData& data) override;

    void flush();

private:
    void loadFromDisk();
    bool saveToDiskLocked() const;

    std::string m_cachePath;
    mutable std::mutex m_mutex;
    std::unordered_map<std::string, std::vector<uint8_t>> m_entries;
    bool m_dirty { false };
    size_t m_unsavedStores { 0 };
};

class ZawraSkiaVulkanContext {
public:
    static std::unique_ptr<ZawraSkiaVulkanContext> create();
    ~ZawraSkiaVulkanContext();

    ZawraSkiaVulkanContext(const ZawraSkiaVulkanContext&) = delete;
    ZawraSkiaVulkanContext& operator=(const ZawraSkiaVulkanContext&) = delete;

    sk_sp<GrDirectContext> createGrContext(const GrContextOptions& options) const;
    const ZawraVulkanContext& vulkanContext() const { return m_vkContext; }
    void* zgSurface() const { return m_zgSurface; }
    std::recursive_mutex& contextMutex() const { return m_contextMutex; }

    bool supportsDMABufExport() const { return m_getMemoryFdKHR != nullptr; }
    std::optional<ZawraVulkanExportableImage> createExportableImage(uint32_t width, uint32_t height) const;
    void destroyExportableImage(ZawraVulkanExportableImage& image) const;

    bool supportsExternalFenceFd() const { return m_createFence && m_destroyFence && m_getFenceFdKHR; }
    VkFence createExportableFence() const;
    int exportQueueSyncFenceFd(VkFence fence) const;
    void destroyExportableFence(VkFence& fence) const;

private:
    ZawraSkiaVulkanContext() = default;
    void resolveExportProcs();

    mutable std::recursive_mutex m_contextMutex;
    void* m_zgSurface { nullptr };
    ZawraVulkanContext m_vkContext {};
    sk_sp<ZawraSkiaVulkanMemoryAllocator> m_allocator;

    PFN_vkGetPhysicalDeviceMemoryProperties m_getMemoryProperties { nullptr };
    PFN_vkCreateImage m_createImage { nullptr };
    PFN_vkDestroyImage m_destroyImage { nullptr };
    PFN_vkGetImageMemoryRequirements m_getImageMemoryRequirements { nullptr };
    PFN_vkAllocateMemory m_allocateMemory { nullptr };
    PFN_vkFreeMemory m_freeMemory { nullptr };
    PFN_vkBindImageMemory m_bindImageMemory { nullptr };
    PFN_vkGetImageSubresourceLayout m_getImageSubresourceLayout { nullptr };
    PFN_vkGetMemoryFdKHR m_getMemoryFdKHR { nullptr };
    PFN_vkCreateFence m_createFence { nullptr };
    PFN_vkDestroyFence m_destroyFence { nullptr };
    PFN_vkGetFenceFdKHR m_getFenceFdKHR { nullptr };
};

} // namespace WebCore

#endif // USE(SKIA) && defined(ZAWRA_SKIA_VULKAN) && ZAWRA_SKIA_VULKAN
