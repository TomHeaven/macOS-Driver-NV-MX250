// Local Vulkan test for 4-byte storage-buffer descriptor offsets (no reboot needed): runs against a local
// libvulkan_nouveau.dylib through the system Vulkan loader + a private ICD json.
//
// Metal binds buffers at 4-byte offsets (MPSMatrix binds the pivot index sub-buffer at +4 for the second pivot);
// a shader whose runtime-array access is data-dependent keeps that binding as a StorageBuffer descriptor (the
// address-lowering pass keeps such roots for robustBufferAccess), so NVK must report minStorageBufferOffsetAlignment
// 4 and place the descriptor base at buffer_address + offset. The 4-byte mode (upstream drirc nvk_ssbo_align_4b)
// keeps the full 64-bit base_addr. This test binds InBuf at offset 4 and OutBuf at offset 8, reads through
// data-dependent indices, writes back through offset 4 and verifies every value.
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

#include "ssbo_align_test_spv.h"

int main(void) {
    const uint32_t *spv = ssbo_align_test_spv;   // embedded SPIR-V of scripts/ssbo_align_test.comp
    const long spvsz = (long)ssbo_align_test_spv_size;

    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    g_gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    if (!g_gipa) { fprintf(stderr, "no vkGetInstanceProcAddr\n"); return 2; }
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)g_gipa(NULL, "vkCreateInstance");
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vk_ssbo_align", 0, "vk_ssbo_align", 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 0, NULL };
    VkInstance inst = VK_NULL_HANDLE; CHECK(vkCreateInstance(&ici, NULL, &inst));
    #define GI(name) PFN_##name name = (PFN_##name)g_gipa(inst, #name)
    GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceMemoryProperties); g_gpmp = vkGetPhysicalDeviceMemoryProperties;
    GI(vkGetPhysicalDeviceQueueFamilyProperties); GI(vkGetPhysicalDeviceProperties); g_gpp = vkGetPhysicalDeviceProperties;
    GI(vkGetPhysicalDeviceFeatures); GI(vkCreateDevice); GI(vkGetDeviceProcAddr); GI(vkDestroyDevice); GI(vkDestroyInstance);
    uint32_t np = 0; CHECK(vkEnumeratePhysicalDevices(inst, &np, NULL));
    VkPhysicalDevice *pds = calloc(np, sizeof *pds);
    CHECK(vkEnumeratePhysicalDevices(inst, &np, pds)); VkPhysicalDevice pd = pds[0];
    VkPhysicalDeviceProperties props; g_gpp(pd, &props);
    uint32_t align = props.limits.minStorageBufferOffsetAlignment;
    printf("device: %s minStorageBufferOffsetAlignment=%u\n", props.deviceName, align);
    VkPhysicalDeviceFeatures feats; memset(&feats, 0, sizeof feats); vkGetPhysicalDeviceFeatures(pd, &feats);
    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
    VkQueueFamilyProperties *qf = calloc(nq, sizeof *qf); vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf);
    uint32_t qf_idx = UINT32_MAX;
    for (uint32_t i = 0; i < nq; i++) if (qf[i].queueFlags & VK_QUEUE_COMPUTE_BIT) { qf_idx = i; break; }
    if (qf_idx == UINT32_MAX) { printf("RESULT FAIL (no compute queue family)\n"); return 1; }
    float prio = 1.0f; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qf_idx, 1, &prio };
    VkPhysicalDeviceFeatures use_feats = feats;
    use_feats.robustBufferAccess = feats.robustBufferAccess;
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, NULL, 0, 1, &qci, 0, NULL, 0, NULL, &use_feats };
    VkDevice dev = VK_NULL_HANDLE; CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(dev, #name)
    GD(vkGetDeviceQueue); GD(vkCreateBuffer); GD(vkDestroyBuffer); GD(vkGetBufferMemoryRequirements);
    GD(vkBindBufferMemory); GD(vkAllocateMemory); GD(vkFreeMemory); GD(vkMapMemory); GD(vkUnmapMemory);
    GD(vkCreateCommandPool); GD(vkDestroyCommandPool); GD(vkAllocateCommandBuffers); GD(vkFreeCommandBuffers);
    GD(vkBeginCommandBuffer); GD(vkEndCommandBuffer); GD(vkCmdBindPipeline); GD(vkCmdBindDescriptorSets); GD(vkCmdDispatch);
    GD(vkQueueSubmit); GD(vkCreateFence); GD(vkWaitForFences); GD(vkResetFences); GD(vkDestroyFence);
    GD(vkCreateShaderModule); GD(vkDestroyShaderModule); GD(vkCreateDescriptorSetLayout); GD(vkDestroyDescriptorSetLayout);
    GD(vkCreatePipelineLayout); GD(vkDestroyPipelineLayout); GD(vkCreateComputePipelines); GD(vkDestroyPipeline);
    GD(vkCreateDescriptorPool); GD(vkDestroyDescriptorPool); GD(vkAllocateDescriptorSets); GD(vkUpdateDescriptorSets);
    GD(vkDeviceWaitIdle);
    VkQueue q = VK_NULL_HANDLE; vkGetDeviceQueue(dev, qf_idx, 0, &q);

    const VkDeviceSize SZ = 64;
    VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, SZ, VK_BUFFER_USAGE_STORAGE_BUFFER_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
    VkBuffer inbuf = VK_NULL_HANDLE, outbuf = VK_NULL_HANDLE;
    CHECK(vkCreateBuffer(dev, &bci, NULL, &inbuf)); CHECK(vkCreateBuffer(dev, &bci, NULL, &outbuf));
    VkMemoryRequirements imr, omr;
    vkGetBufferMemoryRequirements(dev, inbuf, &imr); vkGetBufferMemoryRequirements(dev, outbuf, &omr);
    uint32_t mt = mem_type(pd, imr.memoryTypeBits & omr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0);
    if (mt == UINT32_MAX) { printf("RESULT FAIL (no host-visible coherent memory)\n"); return 1; }
    VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, imr.size > omr.size ? imr.size : omr.size, mt };
    VkDeviceMemory imem = VK_NULL_HANDLE, omem = VK_NULL_HANDLE;
    CHECK(vkAllocateMemory(dev, &mai, NULL, &imem)); CHECK(vkAllocateMemory(dev, &mai, NULL, &omem));
    CHECK(vkBindBufferMemory(dev, inbuf, imem, 0)); CHECK(vkBindBufferMemory(dev, outbuf, omem, 0));
    uint32_t *in = NULL, *out = NULL;
    CHECK(vkMapMemory(dev, imem, 0, SZ, 0, (void **)&in)); CHECK(vkMapMemory(dev, omem, 0, SZ, 0, (void **)&out));
    // VK_WHOLE_SIZE with offset 4: descriptor range is 60 bytes (v[0..14] = in[1..15]).
    in[0] = 0xdeadbeefu; in[1] = 6; in[2] = 3; in[3] = 0x11111111u; in[4] = 0x55aa55aau;
    in[5] = 0x22222222u; in[6] = 0x33333333u; in[7] = 0x1234abcdu; in[8] = 0x7777abcdu;
    in[9] = 0x44444444u; in[10] = 0x55555555u; in[11] = 0x66666666u; in[12] = 0x88888888u;
    in[13] = 0x99999999u; in[14] = 0xaaaaaaaau; in[15] = 0xbbbbbbbbu;
    memset(out, 0xcc, SZ);

    VkShaderModuleCreateInfo smci = { VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, NULL, 0, (size_t)spvsz, spv };
    VkShaderModule sm = VK_NULL_HANDLE; CHECK(vkCreateShaderModule(dev, &smci, NULL, &sm));
    VkDescriptorSetLayoutBinding binds[2] = {
        { 0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL },
        { 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, NULL },
    };
    VkDescriptorSetLayoutCreateInfo dslci = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, NULL, 0, 2, binds };
    VkDescriptorSetLayout dsl = VK_NULL_HANDLE; CHECK(vkCreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));
    VkPipelineLayoutCreateInfo plci = { VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, NULL, 0, 1, &dsl, 0, NULL };
    VkPipelineLayout pl = VK_NULL_HANDLE; CHECK(vkCreatePipelineLayout(dev, &plci, NULL, &pl));
    VkComputePipelineCreateInfo cpci = { VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO, NULL, 0,
        { VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, NULL, 0, VK_SHADER_STAGE_COMPUTE_BIT, sm, "main", NULL }, pl, VK_NULL_HANDLE, 0 };
    VkPipeline pipe = VK_NULL_HANDLE;
    VkResult pr = vkCreateComputePipelines(dev, VK_NULL_HANDLE, 1, &cpci, NULL, &pipe);
    if (pr != VK_SUCCESS) { printf("RESULT FAIL (vkCreateComputePipelines -> %d)\n", (int)pr); return 1; }
    VkDescriptorPoolSize psz = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 4 };
    VkDescriptorPoolCreateInfo dpci = { VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, NULL, 0, 1, 1, &psz };
    VkDescriptorPool dp = VK_NULL_HANDLE; CHECK(vkCreateDescriptorPool(dev, &dpci, NULL, &dp));
    VkDescriptorSetAllocateInfo dsai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL, dp, 1, &dsl };
    VkDescriptorSet ds = VK_NULL_HANDLE; CHECK(vkAllocateDescriptorSets(dev, &dsai, &ds));
    VkDescriptorBufferInfo bi[2] = { { inbuf, 4, VK_WHOLE_SIZE }, { outbuf, 8, VK_WHOLE_SIZE } };
    VkWriteDescriptorSet w[2] = {
        { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, NULL, ds, 0, 0, 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, NULL, &bi[0], NULL },
        { VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, NULL, ds, 1, 0, 1, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, NULL, &bi[1], NULL },
    };
    vkUpdateDescriptorSets(dev, 2, w, 0, NULL);

    VkCommandPoolCreateInfo cpoolci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, qf_idx };
    VkCommandPool cpool = VK_NULL_HANDLE; CHECK(vkCreateCommandPool(dev, &cpoolci, NULL, &cpool));
    VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, cpool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
    VkCommandBuffer cb = VK_NULL_HANDLE; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cb));
    VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
    CHECK(vkBeginCommandBuffer(cb, &cbi));
    vkCmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
    vkCmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pl, 0, 1, &ds, 0, NULL);
    vkCmdDispatch(cb, 1, 1, 1);
    CHECK(vkEndCommandBuffer(cb));
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0 };
    VkFence fence = VK_NULL_HANDLE; CHECK(vkCreateFence(dev, &fci, NULL, &fence));
    VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
    VkResult sr = vkQueueSubmit(q, 1, &si, fence);
    if (sr != VK_SUCCESS) { printf("RESULT FAIL (vkQueueSubmit -> %d)\n", (int)sr); return 1; }
    VkResult wr = vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull);
    if (wr != VK_SUCCESS) { printf("RESULT FAIL (fence wait -> %d; descriptor offset 4 faulted or lost the device)\n", (int)wr); return 1; }

    // InBuf at offset 4: v[k] = in[k+1]. i = v[0] = in[1] = 6, j = v[1] = in[2] = 3.
    // o[0] = v[6] = in[7]; o[1] = v[3] = in[4]; o[2] = v[7] = in[8]; v[0] = 106 -> in[1] = 106.
    // OutBuf at offset 8: o[k] = out[k+2].
    int bad = 0;
    if (out[2] != 0x1234abcdu) bad++;
    if (out[3] != 0x55aa55aau) bad++;
    if (out[4] != 0x7777abcdu) bad++;
    if (in[1] != 106u) bad++;
    if (in[0] != 0xdeadbeefu) bad++;
    printf("align=%u offset4_bind=%d out=[%08x,%08x,%08x] in1=%u in0=%08x bad=%d\n",
           align, out[2] == 0x1234abcdu && in[1] == 106u,
           out[2], out[3], out[4], in[1], in[0], bad);
    int ok = align == 4 && bad == 0;
    printf("RESULT %s\n", ok ? "OK" : "FAIL");
    vkDeviceWaitIdle(dev);
    return ok ? 0 : 1;
}
