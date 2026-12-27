// Local Vulkan test for predicated global loads on Pascal (SM50/61) (no reboot needed): runs against a local
// libvulkan_nouveau.dylib through the system Vulkan loader + a private ICD json.
//
// NAK's predicated-load pass (nak_cg_predload) hoists a small divergent if with global loads into load_global_nv
// with a source predicate ("no access and returns 0 when false"). The SM50-69 backend has no such LDG form, so
// NAK lowers a non-true-predicate load to a predicate-guarded LDG plus a select to zero over each destination
// register. This shader exercises scalar, in-bounds-guard, uvec4 and uvec2 predicated loads and checks every
// lane's result (the true lanes load and compute; the false lanes must keep their else value).
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static PFN_vkGetInstanceProcAddr g_gipa;
static PFN_vkGetPhysicalDeviceMemoryProperties g_gpmp;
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

#include "predload_test_spv.h"

typedef struct { VkBuffer buf; VkDeviceMemory mem; void *map; VkDeviceSize size; uint32_t *bits; } Buf;

int main(void) {
    const uint32_t *spv = predload_test_spv;
    const long spvsz = (long)predload_test_spv_size;
    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    g_gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    if (!g_gipa) { fprintf(stderr, "no vkGetInstanceProcAddr\n"); return 2; }
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)g_gipa(NULL, "vkCreateInstance");
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vk_predload", 0, "vk_predload", 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 0, NULL };
    VkInstance inst = VK_NULL_HANDLE; CHECK(vkCreateInstance(&ici, NULL, &inst));
    #define GI(name) PFN_##name name = (PFN_##name)g_gipa(inst, #name)
    GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceMemoryProperties); g_gpmp = vkGetPhysicalDeviceMemoryProperties;
    GI(vkGetPhysicalDeviceQueueFamilyProperties); GI(vkGetPhysicalDeviceProperties);
    GI(vkGetPhysicalDeviceFeatures); GI(vkCreateDevice); GI(vkGetDeviceProcAddr); GI(vkDestroyDevice); GI(vkDestroyInstance);
    uint32_t np = 0; CHECK(vkEnumeratePhysicalDevices(inst, &np, NULL));
    VkPhysicalDevice *pds = calloc(np, sizeof *pds);
    CHECK(vkEnumeratePhysicalDevices(inst, &np, pds)); VkPhysicalDevice pd = pds[0];
    VkPhysicalDeviceProperties props; vkGetPhysicalDeviceProperties(pd, &props);
    printf("device: %s\n", props.deviceName);
    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
    VkQueueFamilyProperties *qf = calloc(nq, sizeof *qf); vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf);
    uint32_t qf_idx = UINT32_MAX;
    for (uint32_t i = 0; i < nq; i++) if (qf[i].queueFlags & VK_QUEUE_COMPUTE_BIT) { qf_idx = i; break; }
    if (qf_idx == UINT32_MAX) { printf("RESULT FAIL (no compute queue family)\n"); return 1; }
    float prio = 1.0f; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qf_idx, 1, &prio };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, NULL, 0, 1, &qci, 0, NULL, 0, NULL, NULL };
    VkDevice dev = VK_NULL_HANDLE; CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(dev, #name)
    GD(vkGetDeviceQueue); GD(vkCreateBuffer); GD(vkDestroyBuffer); GD(vkGetBufferMemoryRequirements);
    GD(vkBindBufferMemory); GD(vkAllocateMemory); GD(vkFreeMemory); GD(vkMapMemory); GD(vkUnmapMemory);
    GD(vkCreateCommandPool); GD(vkDestroyCommandPool); GD(vkAllocateCommandBuffers); GD(vkFreeCommandBuffers);
    GD(vkBeginCommandBuffer); GD(vkEndCommandBuffer); GD(vkCmdBindPipeline); GD(vkCmdBindDescriptorSets);
    GD(vkCmdPushConstants); GD(vkCmdDispatch);
    GD(vkQueueSubmit); GD(vkCreateFence); GD(vkWaitForFences); GD(vkResetFences); GD(vkDestroyFence);
    GD(vkCreateShaderModule); GD(vkDestroyShaderModule); GD(vkCreateDescriptorSetLayout); GD(vkDestroyDescriptorSetLayout);
    GD(vkCreatePipelineLayout); GD(vkDestroyPipelineLayout); GD(vkCreateComputePipelines); GD(vkDestroyPipeline);
    GD(vkCreateDescriptorPool); GD(vkDestroyDescriptorPool); GD(vkAllocateDescriptorSets); GD(vkUpdateDescriptorSets);
    GD(vkDeviceWaitIdle);
    VkQueue q = VK_NULL_HANDLE; vkGetDeviceQueue(dev, qf_idx, 0, &q);

    const VkDeviceSize sizes[6] = { 64*4, 192*4, 32*16, 64*16, 32*8, 64*8 };
    Buf bufs[6]; memset(bufs, 0, sizeof bufs);
    uint32_t *amap = NULL;
    for (int k = 0; k < 6; k++) {
        VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, sizes[k], VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
        CHECK(vkCreateBuffer(dev, &bci, NULL, &bufs[k].buf));
        VkMemoryRequirements mr; vkGetBufferMemoryRequirements(dev, bufs[k].buf, &mr);
        uint32_t mt = mem_type(pd, mr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0);
        if (mt == UINT32_MAX) { printf("RESULT FAIL (no host-visible coherent memory)\n"); return 1; }
        VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, mr.size, mt };
        CHECK(vkAllocateMemory(dev, &mai, NULL, &bufs[k].mem));
        CHECK(vkBindBufferMemory(dev, bufs[k].buf, bufs[k].mem, 0));
        CHECK(vkMapMemory(dev, bufs[k].mem, 0, sizes[k], 0, &bufs[k].map));
        bufs[k].size = sizes[k]; bufs[k].bits = bufs[k].map;
    }
    uint32_t *A = bufs[0].bits, *B = bufs[1].bits;
    uint32_t *A4 = bufs[2].bits, *B4 = bufs[3].bits;
    uint32_t *A64 = bufs[4].bits, *B64 = bufs[5].bits;
    for (uint32_t i = 0; i < 64; i++) A[i] = 0x1000u + i * 7u;
    for (uint32_t k = 0; k < 32; k++) {
        A4[k*4+0] = 0x100u + k*16u; A4[k*4+1] = 0x101u + k*16u; A4[k*4+2] = 0x102u + k*16u; A4[k*4+3] = 0x103u + k*16u;
        A64[k*2+0] = 0x20000000u + k*8u; A64[k*2+1] = 0x30000000u + k*16u;
    }
    memset(B, 0, 192*4); memset(B4, 0, 64*16); memset(B64, 0, 64*8);

    VkShaderModuleCreateInfo smci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, NULL, 0, (size_t)spvsz, spv };
    VkShaderModule sm = VK_NULL_HANDLE; CHECK(vkCreateShaderModule(dev, &smci, NULL, &sm));
    VkDescriptorSetLayoutBinding binds[6];
    for (int k = 0; k < 6; k++) {
        binds[k] = (VkDescriptorSetLayoutBinding){ (uint32_t)k, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL };
    }
    VkDescriptorSetLayoutCreateInfo dslci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, NULL, 0, 6, binds };
    VkDescriptorSetLayout dsl = VK_NULL_HANDLE; CHECK(vkCreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));
    VkPushConstantRange pcr = { VK_SHADER_STAGE_COMPUTE_BIT, 0, 4 };
    VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, NULL, 0, 1, &dsl, 1, &pcr };
    VkPipelineLayout pl = VK_NULL_HANDLE; CHECK(vkCreatePipelineLayout(dev, &plci, NULL, &pl));
    VkComputePipelineCreateInfo cpci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, NULL, 0,
        { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0, VK_SHADER_STAGE_COMPUTE_BIT, sm, "main", NULL }, pl, VK_NULL_HANDLE, 0 };
    VkPipeline pipe = VK_NULL_HANDLE;
    VkResult pr = vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cpci, NULL, &pipe);
    if (pr != VK_SUCCESS) { printf("RESULT FAIL (vkCreateComputePipelines -> %d)\n", (int)pr); return 1; }
    VkDescriptorPoolSize psz = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 6 };
    VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, NULL, 0, 1, 1, &psz };
    VkDescriptorPool dp = VK_NULL_HANDLE; CHECK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
    VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL, dp, 1, &dsl };
    VkDescriptorSet ds = VK_NULL_HANDLE; CHECK(vkAllocateDescriptorSets(dev, &dsai, &ds));
    VkDescriptorBufferInfo bi[6]; VkWriteDescriptorSet w[6];
    for (int k = 0; k < 6; k++) {
        bi[k] = (VkDescriptorBufferInfo){ bufs[k].buf, 0, VK_WHOLE_SIZE };
        w[k] = (VkWriteDescriptorSet){ VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, NULL, ds, (uint32_t)k, 0, 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, NULL, &bi[k], NULL };
    }
    vkUpdateDescriptorSets(dev, 6, w, 0, NULL);

    VkCommandPoolCreateInfo cpoolci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, qf_idx };
    VkCommandPool cpool = VK_NULL_HANDLE; CHECK(vkCreateCommandPool(dev, &cpoolci, NULL, &cpool));
    VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, cpool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
    VkCommandBuffer cb = VK_NULL_HANDLE; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cb));
    uint32_t n = 32;
    VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
    CHECK(vkBeginCommandBuffer(cb, &cbi));
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
    vkCmdPushConstants(cb, pl, VK_SHADER_STAGE_COMPUTE_BIT, 0, 4, &n);
    vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
    vkCmdDispatch(cb, 1, 1, 1);
    CHECK(vkEndCommandBuffer(cb));
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0 };
    VkFence fence = VK_NULL_HANDLE; CHECK(vkCreateFence(dev, &fci, NULL, &fence));
    VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
    VkResult sr = vkQueueSubmit(q, 1, &si, fence);
    if (sr != VK_SUCCESS) { printf("RESULT FAIL (vkQueueSubmit -> %d)\n", (int)sr); return 1; }
    VkResult wr = vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull);
    if (wr != VK_SUCCESS) { printf("RESULT FAIL (fence wait -> %d)\n", (int)wr); return 1; }

    int bad = 0; char first[160] = "";
    for (uint32_t i = 0; i < 64; i++) {
        uint32_t ev = (i & 1u) ? 0xdeadbeefu : A[i] * 3u + 1u;
        if (B[i] != ev) { if (!bad) snprintf(first, sizeof first, "scalar i=%u got=%08x want=%08x", i, B[i], ev); bad++; }
        uint32_t ew = (i < n) ? A[i] + 5u : 0u;
        if (B[64+i] != ew) { if (!bad) snprintf(first, sizeof first, "guard i=%u got=%08x want=%08x", i, B[64+i], ew); bad++; }
        uint32_t *q4 = &B4[i*4], *a4 = &A4[(i>>1)*4];
        uint32_t e4[4] = { (i & 1u) ? 9u : a4[0]+1u, (i & 1u) ? 8u : a4[1]+2u, (i & 1u) ? 7u : a4[2]+3u, (i & 1u) ? 6u : a4[3]+4u };
        for (int c = 0; c < 4; c++) if (q4[c] != e4[c]) { if (!bad) snprintf(first, sizeof first, "vec4 i=%u c=%d got=%08x want=%08x", i, c, q4[c], e4[c]); bad++; }
        uint32_t *q2 = &B64[i*2], *a2 = &A64[(i>>1)*2];
        uint32_t e2[2] = { (i & 1u) ? 0x11223344u : (a2[0] ^ 0x0f0f0f0fu), (i & 1u) ? 0x55667788u : (a2[1] ^ 0x01010101u) };
        for (int c = 0; c < 2; c++) if (q2[c] != e2[c]) { if (!bad) snprintf(first, sizeof first, "vec2 i=%u c=%d got=%08x want=%08x", i, c, q2[c], e2[c]); bad++; }
    }
    uint32_t eextra = A[0] + A4[0] + A64[0];
    for (uint32_t i = 0; i < 64; i++) if (B[128+i] != eextra) { if (!bad) snprintf(first, sizeof first, "extra i=%u got=%08x want=%08x", i, B[128+i], eextra); bad++; }
    printf("scalar/guard/vec4/vec2 predicated loads: bad=%d%s%s\n", bad, bad ? " first: " : "", first);
    int ok = bad == 0;
    printf("RESULT %s\n", ok ? "OK" : "FAIL");
    vkDeviceWaitIdle(dev);
    return ok ? 0 : 1;
}
