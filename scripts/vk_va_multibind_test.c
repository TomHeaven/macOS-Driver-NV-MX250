// Local Vulkan test for multi-binding a single VA range (no reboot needed): runs against a local
// libvulkan_nouveau.dylib through the system Vulkan loader + a private ICD json.
//
// NVK's contiguous memory arenas (the descriptor-table arenas that hold the bindless tables, and the heaps) and sparse
// resources bind several disjoint ranges of ONE VA range in sequence: nvkmd_va_bind_mem(va, va_offset_B != 0, ...).
// The nvk-va-cache patch's "unbind the previous binding before mapping a new one" rule must only apply to a VA that
// came back from the parked cache; on a multi-bind VA it unmapped every earlier chunk and the GPU faulted (Xid 31)
// reading it. This test creates a sparse buffer with 3 separately bound 64 KB regions, fills each region's backing
// memory with a different byte through the CPU mapping, copies the whole buffer back on the GPU and checks all three
// regions. A multi-bind bug shows up as VK_ERROR_DEVICE_LOST or wrong bytes.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static PFN_vkGetInstanceProcAddr g_gipa;
static PFN_vkGetPhysicalDeviceMemoryProperties g_gpmp;
static PFN_vkGetPhysicalDeviceProperties g_gpp;
#define CHECK(x) do { VkResult _r = (x); if (_r != VK_SUCCESS) { fprintf(stderr, "FAIL %s -> %d\n", #x, (int)_r); exit(1); } } while (0)

static uint32_t mem_type(VkPhysicalDevice pd, uint32_t bits, VkMemoryPropertyFlags want, VkMemoryPropertyFlags avoid) {
    VkPhysicalDeviceMemoryProperties mp; g_gpmp(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
        if (!(bits & (1u << i))) continue;
        VkMemoryPropertyFlags f = mp.memoryTypes[i].propertyFlags;
        if ((f & want) == want && !(f & avoid)) return i;
    }
    return UINT32_MAX;
}

int main(void) {
    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    g_gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    if (!g_gipa) { fprintf(stderr, "no vkGetInstanceProcAddr\n"); return 2; }
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)g_gipa(NULL, "vkCreateInstance");
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vk_va_multibind", 0, "vk_va_multibind", 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 0, NULL };
    VkInstance inst = VK_NULL_HANDLE; CHECK(vkCreateInstance(&ici, NULL, &inst));
    #define GI(name) PFN_##name name = (PFN_##name)g_gipa(inst, #name)
    GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceMemoryProperties); g_gpmp = vkGetPhysicalDeviceMemoryProperties;
    GI(vkGetPhysicalDeviceQueueFamilyProperties); GI(vkGetPhysicalDeviceProperties); g_gpp = vkGetPhysicalDeviceProperties;
    GI(vkCreateDevice); GI(vkGetDeviceProcAddr); GI(vkDestroyDevice); GI(vkDestroyInstance);
    GI(vkGetPhysicalDeviceFeatures);
    uint32_t np = 0; CHECK(vkEnumeratePhysicalDevices(inst, &np, NULL));
    VkPhysicalDevice *pds = calloc(np, sizeof *pds);
    CHECK(vkEnumeratePhysicalDevices(inst, &np, pds)); VkPhysicalDevice pd = pds[0];
    VkPhysicalDeviceProperties props; g_gpp(pd, &props);
    VkPhysicalDeviceFeatures feats; memset(&feats, 0, sizeof feats); vkGetPhysicalDeviceFeatures(pd, &feats);
    printf("device: %s (api %u.%u) sparseBinding=%d\n", props.deviceName, VK_VERSION_MAJOR(props.apiVersion),
           VK_VERSION_MINOR(props.apiVersion), (int)feats.sparseBinding);
    if (!feats.sparseBinding) { printf("RESULT FAIL (no sparseBinding feature)\n"); return 1; }
    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
    VkQueueFamilyProperties *qf = calloc(nq, sizeof *qf); vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf);
    uint32_t qf_idx = UINT32_MAX;
    for (uint32_t i = 0; i < nq; i++)
        if ((qf[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) && (qf[i].queueFlags & VK_QUEUE_SPARSE_BINDING_BIT)) { qf_idx = i; break; }
    if (qf_idx == UINT32_MAX) { printf("RESULT FAIL (no graphics+sparse queue family)\n"); return 1; }
    float prio = 1.0f; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qf_idx, 1, &prio };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, NULL, 0, 1, &qci, 0, NULL, 0, NULL, NULL };
    VkDevice dev = VK_NULL_HANDLE; CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(dev, #name)
    GD(vkGetDeviceQueue); GD(vkCreateBuffer); GD(vkDestroyBuffer); GD(vkGetBufferMemoryRequirements);
    GD(vkBindBufferMemory); GD(vkAllocateMemory); GD(vkFreeMemory); GD(vkMapMemory); GD(vkUnmapMemory);
    GD(vkCreateCommandPool); GD(vkDestroyCommandPool); GD(vkAllocateCommandBuffers); GD(vkFreeCommandBuffers);
    GD(vkBeginCommandBuffer); GD(vkEndCommandBuffer); GD(vkCmdCopyBuffer); GD(vkCmdPipelineBarrier);
    GD(vkQueueSubmit); GD(vkQueueBindSparse); GD(vkCreateFence); GD(vkWaitForFences); GD(vkResetFences); GD(vkDestroyFence);
    GD(vkDeviceWaitIdle);
    VkQueue q = VK_NULL_HANDLE; vkGetDeviceQueue(dev, qf_idx, 0, &q);

    const VkDeviceSize BLK = 65536;
    const int NREG = 3;
    const unsigned char pat[3] = { 0x11, 0x22, 0x33 };
    VkBufferCreateInfo sbci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, VK_BUFFER_CREATE_SPARSE_BINDING_BIT,
        BLK * NREG, VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
    VkBuffer sbuf = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &sbci, NULL, &sbuf));
    VkMemoryRequirements smr; vkGetBufferMemoryRequirements(dev, sbuf, &smr);
    printf("sparse buffer: size %llu align %llu block %llu\n", (unsigned long long)smr.size,
           (unsigned long long)smr.alignment, (unsigned long long)BLK);
    uint32_t mt = mem_type(pd, smr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0);
    if (mt == UINT32_MAX) { printf("RESULT FAIL (no host-visible coherent memory for sparse buffer)\n"); return 1; }
    VkMemoryAllocateInfo smai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, BLK * NREG, mt };
    VkDeviceMemory smem = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &smai, NULL, &smem));
    void *smap = NULL; CHECK(vkMapMemory(dev, smem, 0, VK_WHOLE_SIZE, 0, &smap));
    for (int i = 0; i < NREG; i++) memset((unsigned char *)smap + i * BLK, pat[i], BLK);

    VkSparseMemoryBind binds[NREG];
    for (int i = 0; i < NREG; i++)
        binds[i] = (VkSparseMemoryBind){ i * BLK, BLK, smem, i * BLK, 0 };
    VkSparseBufferMemoryBindInfo sbmi = { sbuf, NREG, binds };
    VkBindSparseInfo bsi = { VK_STRUCTURE_TYPE_BIND_SPARSE_INFO, NULL, 0, NULL, 1, &sbmi, 0, NULL, 0, NULL };
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0 };
    VkFence fence = VK_NULL_HANDLE; CHECK(vkCreateFence(dev, &fci, NULL, &fence));
    VkResult r = vkQueueBindSparse(q, 1, &bsi, fence);
    if (r != VK_SUCCESS) { printf("vkQueueBindSparse -> %d: FAIL\n", (int)r); return 1; }
    r = vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull);
    if (r != VK_SUCCESS) { printf("bind fence wait -> %d: FAIL\n", (int)r); return 1; }

    // Destination: plain host-visible buffer, GPU copies the whole sparse buffer into it.
    VkBufferCreateInfo dbci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, BLK * NREG,
        VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
    VkBuffer dbuf = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &dbci, NULL, &dbuf));
    VkMemoryRequirements dmr; vkGetBufferMemoryRequirements(dev, dbuf, &dmr);
    uint32_t dmt = mem_type(pd, dmr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0);
    if (dmt == UINT32_MAX) { printf("RESULT FAIL (no host-visible coherent memory for dst)\n"); return 1; }
    VkMemoryAllocateInfo dmai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, dmr.size, dmt };
    VkDeviceMemory dmem = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &dmai, NULL, &dmem));
    CHECK(vkBindBufferMemory(dev, dbuf, dmem, 0));
    void *dmap = NULL; CHECK(vkMapMemory(dev, dmem, 0, VK_WHOLE_SIZE, 0, &dmap));
    memset(dmap, 0xEE, dmr.size);

    VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, qf_idx };
    VkCommandPool pool = VK_NULL_HANDLE; CHECK(vkCreateCommandPool(dev, &cpci, NULL, &pool));
    VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
    VkCommandBuffer cb = VK_NULL_HANDLE; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cb));
    VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
    CHECK(vkBeginCommandBuffer(cb, &cbi));
    VkBufferCopy region = { 0, 0, BLK * NREG };
    vkCmdCopyBuffer(cb, sbuf, dbuf, 1, &region);
    VkMemoryBarrier mb = { VK_STRUCTURE_TYPE_MEMORY_BARRIER, NULL, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_HOST_READ_BIT };
    vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
    CHECK(vkEndCommandBuffer(cb));
    CHECK(vkResetFences(dev, 1, &fence));
    VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
    r = vkQueueSubmit(q, 1, &si, fence);
    printf("submit copy: %d\n", (int)r);
    if (r == VK_SUCCESS) r = vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull);
    printf("copy fence wait: %d\n", (int)r);
    if (r != VK_SUCCESS) {
        printf("RESULT FAIL (queue faulted: multi-bind unmapped an earlier region)\n");
        return 3;
    }
    long bad[3] = { 0, 0, 0 };
    for (int i = 0; i < NREG; i++) {
        const unsigned char *p = (const unsigned char *)dmap + i * BLK;
        for (VkDeviceSize k = 0; k < BLK; k++) if (p[k] != pat[i]) bad[i]++;
    }
    printf("sparse multi-bind copy: region0 bad=%ld region1 bad=%ld region2 bad=%ld\n", bad[0], bad[1], bad[2]);
    int ok = bad[0] == 0 && bad[1] == 0 && bad[2] == 0;
    printf("RESULT %s\n", ok ? "OK" : "FAIL");
    vkDeviceWaitIdle(dev);
    return ok ? 0 : 1;
}
