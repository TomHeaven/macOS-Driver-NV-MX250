// Local Vulkan test for the nvk-va-cache patch (no reboot needed): runs against a local libvulkan_nouveau.dylib
// through the system Vulkan loader + a private ICD json. Measures repeated image create/bind/destroy with one
// shared VkDeviceMemory (the MSAA pool's shape), and checks pixel correctness of clear+readback across two
// different bind offsets of a reused VA range.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static PFN_vkGetInstanceProcAddr g_gipa;
static PFN_vkGetPhysicalDeviceMemoryProperties g_gpmp;
static PFN_vkGetPhysicalDeviceProperties g_gpp;
static double ms(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC_RAW,&ts); return ts.tv_sec*1000.0 + ts.tv_nsec/1e6; }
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

int main(int argc, char **argv) {
    int n_2131 = argc > 1 ? atoi(argv[1]) : 10, n_3000 = argc > 2 ? atoi(argv[2]) : 6;
    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    g_gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    if (!g_gipa) { fprintf(stderr, "no vkGetInstanceProcAddr\n"); return 2; }
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)g_gipa(NULL, "vkCreateInstance");
    if (!vkCreateInstance) { fprintf(stderr, "no vkCreateInstance\n"); return 2; }
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vk_va_test", 0, "vk_va_test", 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 0, NULL };
    VkInstance inst = VK_NULL_HANDLE;
    CHECK(vkCreateInstance(&ici, NULL, &inst));
    #define GI(name) PFN_##name name = (PFN_##name)g_gipa(inst, #name)
    GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceMemoryProperties); g_gpmp = vkGetPhysicalDeviceMemoryProperties; GI(vkGetPhysicalDeviceQueueFamilyProperties); GI(vkGetPhysicalDeviceProperties); g_gpp = vkGetPhysicalDeviceProperties;
    GI(vkCreateDevice); GI(vkGetDeviceProcAddr); GI(vkDestroyInstance);
    uint32_t np = 0; CHECK(vkEnumeratePhysicalDevices(inst, &np, NULL));
    VkPhysicalDevice pd = VK_NULL_HANDLE; VkPhysicalDevice *pds = calloc(np, sizeof *pds);
    CHECK(vkEnumeratePhysicalDevices(inst, &np, pds)); pd = pds[0];
    VkPhysicalDeviceProperties props; g_gpp(pd, &props);
    printf("device: %s (api %u.%u)\n", props.deviceName, VK_VERSION_MAJOR(props.apiVersion), VK_VERSION_MINOR(props.apiVersion));
    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
    VkQueueFamilyProperties *qf = calloc(nq, sizeof *qf); vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf);
    uint32_t qf_idx = 0; for (uint32_t i = 0; i < nq; i++) if (qf[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qf_idx = i; break; }
    float prio = 1.0f; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qf_idx, 1, &prio };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, NULL, 0, 1, &qci, 0, NULL, 0, NULL, NULL };
    VkDevice dev = VK_NULL_HANDLE; CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(dev, #name)
    GD(vkGetDeviceQueue); GD(vkCreateImage); GD(vkDestroyImage); GD(vkGetImageMemoryRequirements);
    GD(vkAllocateMemory); GD(vkFreeMemory); GD(vkBindImageMemory); GD(vkBindBufferMemory); GD(vkCreateImageView); GD(vkDestroyImageView);
    GD(vkCreateBuffer); GD(vkDestroyBuffer); GD(vkGetBufferMemoryRequirements); GD(vkMapMemory); GD(vkUnmapMemory);
    GD(vkCreateCommandPool); GD(vkDestroyCommandPool); GD(vkAllocateCommandBuffers); GD(vkBeginCommandBuffer);
    GD(vkEndCommandBuffer); GD(vkCmdPipelineBarrier); GD(vkCmdClearColorImage); GD(vkCmdCopyImageToBuffer);
    GD(vkQueueSubmit); GD(vkCreateFence); GD(vkWaitForFences); GD(vkResetFences); GD(vkDestroyFence); GD(vkDeviceWaitIdle);
    VkQueue q = VK_NULL_HANDLE; vkGetDeviceQueue(dev, qf_idx, 0, &q);
    uint32_t ok = 0;

    // One shared VRAM block, the MSAA pool's shape.
    VkImageCreateInfo ici_ = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
        { 3000, 1689, 1 }, 1, 1, VK_SAMPLE_COUNT_8_BIT, VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
        VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
    VkImage probe = VK_NULL_HANDLE; CHECK(vkCreateImage(dev, &ici_, NULL, &probe));
    VkMemoryRequirements pr; vkGetImageMemoryRequirements(dev, probe, &pr);
    vkDestroyImage(dev, probe, NULL);
    VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, pr.size + pr.alignment + (64ull << 20),
        mem_type(pd, pr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0) };
    VkDeviceMemory block = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &mai, NULL, &block));
    printf("block: %.1f MB (image req %llu B align %llu)\n", mai.allocationSize / 1048576.0,
           (unsigned long long)pr.size, (unsigned long long)pr.alignment);

    struct { uint32_t w, h, s; int n; const char *tag; } cfgs[] = {
        { 2131, 695, 8, n_2131, "2131x695 s=8" },
        { 3000, 1689, 8, n_3000, "3000x1689 s=8" },
        { 2131, 695, 1, n_2131, "2131x695 s=1" },
    };
    for (int ci = 0; ci < 3; ci++) {
        VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
            { cfgs[ci].w, cfgs[ci].h, 1 }, 1, 1, (VkSampleCountFlagBits)cfgs[ci].s, VK_IMAGE_TILING_OPTIMAL,
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
        VkImageViewCreateInfo vi = { VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, NULL, 0, VK_NULL_HANDLE, VK_IMAGE_VIEW_TYPE_2D,
            VK_FORMAT_R8G8B8A8_UNORM, { 0, 0, 0, 0 }, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
        { // warm
            VkImage im = VK_NULL_HANDLE; CHECK(vkCreateImage(dev, &ii, NULL, &im));
            VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev, im, &mr);
            CHECK(vkBindImageMemory(dev, im, block, 0));
            vi.image = im; VkImageView v = VK_NULL_HANDLE; CHECK(vkCreateImageView(dev, &vi, NULL, &v));
            vkDestroyImageView(dev, v, NULL); vkDestroyImage(dev, im, NULL);
        }
        double tc = 0, tf = 0; int bad = 0;
        for (int k = 0; k < cfgs[ci].n; k++) {
            double a = ms();
            VkImage im = VK_NULL_HANDLE; if (vkCreateImage(dev, &ii, NULL, &im) != VK_SUCCESS) { bad++; continue; }
            VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev, im, &mr);
            if (vkBindImageMemory(dev, im, block, 0) != VK_SUCCESS) { bad++; vkDestroyImage(dev, im, NULL); continue; }
            vi.image = im; VkImageView v = VK_NULL_HANDLE; if (vkCreateImageView(dev, &vi, NULL, &v) != VK_SUCCESS) { bad++; vkDestroyImage(dev, im, NULL); continue; }
            double b = ms();
            vkDestroyImageView(dev, v, NULL); vkDestroyImage(dev, im, NULL);
            double c = ms();
            tc += b - a; tf += c - b;
        }
        printf("loop %s: %d iters, create %.2f ms, free %.2f ms, avg %.2f ms/iter, bad=%d\n",
               cfgs[ci].tag, cfgs[ci].n, tc / cfgs[ci].n, tf / cfgs[ci].n, (tc + tf) / cfgs[ci].n, bad);
        if (!bad) ok++;
    }

    // Correctness: 1x image clear+readback with the VA range reused across two different bind offsets.
    VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
        { 64, 64, 1 }, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
        VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
    VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, 64 * 64 * 4, VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
    VkBuffer buf = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &bci, NULL, &buf));
    VkMemoryRequirements bmr; vkGetBufferMemoryRequirements(dev, buf, &bmr);
    VkMemoryAllocateInfo bmai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, bmr.size,
        mem_type(pd, bmr.memoryTypeBits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0) };
    VkDeviceMemory bmem = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &bmai, NULL, &bmem));
    CHECK(vkBindBufferMemory(dev, buf, bmem, 0));
    void *bmap = NULL; CHECK(vkMapMemory(dev, bmem, 0, VK_WHOLE_SIZE, 0, &bmap));
    VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, qf_idx };
    VkCommandPool pool = VK_NULL_HANDLE; CHECK(vkCreateCommandPool(dev, &cpci, NULL, &pool));
    VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
    VkCommandBuffer cb = VK_NULL_HANDLE; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cb));
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0 };
    VkFence fence = VK_NULL_HANDLE; CHECK(vkCreateFence(dev, &fci, NULL, &fence));
    VkImage im2 = VK_NULL_HANDLE; CHECK(vkCreateImage(dev, &ii, NULL, &im2));
    VkMemoryRequirements mr2; vkGetImageMemoryRequirements(dev, im2, &mr2);
    uint64_t offs[2] = { 0, 64ull << 20 };
    float cols[2][4] = { { 0.2f, 0.4f, 0.6f, 1.0f }, { 0.8f, 0.6f, 0.4f, 1.0f } };
    int pix_ok = 1;
    for (int k = 0; k < 2; k++) {
        if (k == 1) {
            // destroy and recreate the same-size image, binding the cached VA to a different offset
            vkDestroyImage(dev, im2, NULL);
            CHECK(vkCreateImage(dev, &ii, NULL, &im2));
            vkGetImageMemoryRequirements(dev, im2, &mr2);
        }
        CHECK(vkBindImageMemory(dev, im2, block, offs[k]));
        VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
        CHECK(vkBeginCommandBuffer(cb, &cbi));
        VkImageMemoryBarrier b1 = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, NULL, 0, VK_ACCESS_TRANSFER_WRITE_BIT, VK_IMAGE_LAYOUT_UNDEFINED,
            VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, im2, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
        vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b1);
        VkClearColorValue cv = {{ cols[k][0], cols[k][1], cols[k][2], cols[k][3] }};
        VkImageSubresourceRange rng = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
        vkCmdClearColorImage(cb, im2, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &cv, 1, &rng);
        VkImageMemoryBarrier b2 = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, NULL, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT,
            VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, im2, rng };
        vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b2);
        VkBufferImageCopy reg = { 0, 0, 0, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, { 0, 0, 0 }, { 64, 64, 1 } };
        vkCmdCopyImageToBuffer(cb, im2, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &reg);
        CHECK(vkEndCommandBuffer(cb));
        VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
        CHECK(vkQueueSubmit(q, 1, &si, fence));
        CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull));
        CHECK(vkResetFences(dev, 1, &fence));
        unsigned char *px = (unsigned char *)bmap;
        int er = (int)(cols[k][0] * 255 + 0.5f), eg = (int)(cols[k][1] * 255 + 0.5f), eb = (int)(cols[k][2] * 255 + 0.5f);
        for (int p = 0; p < 64 * 64; p++) {
            unsigned char *q4 = px + p * 4;
            if (abs((int)q4[0] - er) > 3 || abs((int)q4[1] - eg) > 3 || abs((int)q4[2] - eb) > 3 || q4[3] < 250) { pix_ok = 0; break; }
        }
        printf("pixel check offset %.0f MB: %s (expect r=%d g=%d b=%d, got r=%u g=%u b=%u a=%u)\n",
               offs[k] / 1048576.0, pix_ok ? "PASS" : "FAIL", er, eg, eb, px[0], px[1], px[2], px[3]);
        if (!pix_ok) break;
    }
    vkDeviceWaitIdle(dev);
    printf("RESULT %s\n", (ok == 3 && pix_ok) ? "OK" : "FAIL");
    return (ok == 3 && pix_ok) ? 0 : 1;
}
