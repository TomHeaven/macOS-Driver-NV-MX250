// tiled_pool_probe: exercises NVK's nvmtl_nvk_alloc_tiled_memory_v1 / nvmtl_nvk_zero_memory_v1 and the tiled-block
// image VA reuse (nvk_image_plane_bind): zero fill through a bound buffer, non-uniform per-pixel pattern roundtrip
// for two RGBA8 images at different 64 KiB-aligned offsets in one tiled block, s=8 image bind, and the create+bind
// timing of 2131x695 images with the previous ones alive: tiled block VA reuse vs a linear block (per-image VA).
// Usage: NVK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=... NVMTL_PROCESS_ENV=1 tiled_pool_probe
// Prints RESULT OK on success.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static PFN_vkGetInstanceProcAddr g_gipa;
static PFN_vkGetPhysicalDeviceMemoryProperties g_gpmp;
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
typedef VkResult (*alloc_tiled_fn)(VkDevice, uint64_t, uint64_t, uint32_t, uint32_t, uint32_t *, VkDeviceMemory *);
typedef VkResult (*zero_mem_fn)(VkDevice, VkDeviceMemory);
static uint32_t pat(int x, int y, int seed) { return ((x * 7 + y * 3 + seed * 53) & 255) | (((x * 3 + y * 11 + seed * 17) & 255) << 8) | ((((x ^ y) + seed * 29) & 255) << 16) | (0xffu << 24); }
static size_t align_up(size_t v, size_t a) { return (v + a - 1) / a * a; }
int main(int argc, char **argv) {
    const char *lib = getenv("TILED_LIB");
    if (!lib || !*lib) lib = "/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib";
    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    g_gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)g_gipa(NULL, "vkCreateInstance");
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "vk_tiled", 0, "vk_tiled", 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 0, NULL };
    VkInstance inst = VK_NULL_HANDLE; CHECK(vkCreateInstance(&ici, NULL, &inst));
    #define GI(name) PFN_##name name = (PFN_##name)g_gipa(inst, #name)
    GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceMemoryProperties); g_gpmp = vkGetPhysicalDeviceMemoryProperties;
    GI(vkGetPhysicalDeviceQueueFamilyProperties); GI(vkGetPhysicalDeviceProperties); GI(vkCreateDevice); GI(vkGetDeviceProcAddr);
    uint32_t np = 0; CHECK(vkEnumeratePhysicalDevices(inst, &np, NULL));
    VkPhysicalDevice pd = VK_NULL_HANDLE; VkPhysicalDevice *pds = calloc(np, sizeof *pds);
    CHECK(vkEnumeratePhysicalDevices(inst, &np, pds)); pd = pds[0];
    VkPhysicalDeviceProperties props; vkGetPhysicalDeviceProperties(pd, &props);
    printf("device: %s\n", props.deviceName);
    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
    VkQueueFamilyProperties *qf = calloc(nq, sizeof *qf); vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf);
    uint32_t qf_idx = 0; for (uint32_t i = 0; i < nq; i++) if (qf[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qf_idx = i; break; }
    float prio = 1.0f; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qf_idx, 1, &prio };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, NULL, 0, 1, &qci, 0, NULL, 0, NULL, NULL };
    VkDevice dev = VK_NULL_HANDLE; CHECK(vkCreateDevice(pd, &dci, NULL, &dev));
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(dev, #name)
    GD(vkGetDeviceQueue); GD(vkCreateImage); GD(vkDestroyImage); GD(vkGetImageMemoryRequirements); GD(vkAllocateMemory); GD(vkFreeMemory);
    GD(vkBindImageMemory); GD(vkCreateBuffer); GD(vkDestroyBuffer); GD(vkGetBufferMemoryRequirements); GD(vkBindBufferMemory);
    GD(vkMapMemory); GD(vkUnmapMemory); GD(vkCreateCommandPool); GD(vkDestroyCommandPool); GD(vkAllocateCommandBuffers);
    GD(vkBeginCommandBuffer); GD(vkEndCommandBuffer); GD(vkCmdPipelineBarrier);
    GD(vkCmdCopyBufferToImage); GD(vkCmdCopyImageToBuffer); GD(vkCmdCopyBuffer);
    GD(vkQueueSubmit); GD(vkCreateFence); GD(vkWaitForFences); GD(vkResetFences); GD(vkDestroyFence); GD(vkDeviceWaitIdle);
    VkQueue q = VK_NULL_HANDLE; vkGetDeviceQueue(dev, qf_idx, 0, &q);
    void *nk = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
    if (!nk) { fprintf(stderr, "dlopen nvk: %s\n", dlerror()); return 2; }
    alloc_tiled_fn alloc_tiled = (alloc_tiled_fn)dlsym(nk, "nvmtl_nvk_alloc_tiled_memory_v1");
    zero_mem_fn zero_mem = (zero_mem_fn)dlsym(nk, "nvmtl_nvk_zero_memory_v1");
    if (!alloc_tiled || !zero_mem) { fprintf(stderr, "nvmtl_nvk_alloc_tiled_memory_v1 / nvmtl_nvk_zero_memory_v1 missing\n"); return 2; }
    const uint32_t DEV = mem_type(pd, 0xffffffffu, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
    const uint32_t HOST = mem_type(pd, 0xffffffffu, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0);
    int fail = 0;

    uint32_t mt = 999; VkDeviceMemory tblock = VK_NULL_HANDLE;
    double ta = ms();
    VkResult tr = alloc_tiled(dev, 16ull << 20, 65536, 0xfe, 1, &mt, &tblock);
    printf("tiled block 16 MiB: result %d memtype %u in %.1f ms\n", (int)tr, mt, ms() - ta);
    if (tr != VK_SUCCESS) { printf("RESULT FAIL (alloc)\n"); return 1; }
    uint32_t mt2 = 999; VkDeviceMemory tblock2 = VK_NULL_HANDLE;
    tr = alloc_tiled(dev, 8ull << 20, 65536, 0xfe, 0, &mt2, &tblock2);
    if (tr != VK_SUCCESS) { printf("tiled block2 8 MiB: FAILED %d\n", (int)tr); fail = 1; }
    else printf("tiled block2 8 MiB: memtype %u\n", mt2);

    VkCommandPoolCreateInfo cpci = { VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, NULL, VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT, qf_idx };
    VkCommandPool pool = VK_NULL_HANDLE; CHECK(vkCreateCommandPool(dev, &cpci, NULL, &pool));
    VkCommandBufferAllocateInfo cbai = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, pool, VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
    VkCommandBuffer cb = VK_NULL_HANDLE; CHECK(vkAllocateCommandBuffers(dev, &cbai, &cb));
    VkFenceCreateInfo fci = { VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, NULL, 0 };
    VkFence fence = VK_NULL_HANDLE; CHECK(vkCreateFence(dev, &fci, NULL, &fence));

    // ---- zero check through a bound buffer ----
    {
        VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, 4096, VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
        VkBuffer b = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &bci, NULL, &b));
        VkResult br = vkBindBufferMemory(dev, b, tblock, 0);
        printf("buffer bind on tiled block: %d\n", (int)br);
        if (br == VK_SUCCESS) {
            VkBuffer st = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &bci, NULL, &st));
            VkMemoryRequirements smr; vkGetBufferMemoryRequirements(dev, st, &smr);
            VkMemoryAllocateInfo smai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, smr.size, HOST };
            VkDeviceMemory sm = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &smai, NULL, &sm));
            CHECK(vkBindBufferMemory(dev, st, sm, 0));
            void *p = NULL; CHECK(vkMapMemory(dev, sm, 0, VK_WHOLE_SIZE, 0, &p));
            memset(p, 0xAB, 4096);
            VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
            CHECK(vkBeginCommandBuffer(cb, &cbi));
            VkBufferCopy reg = { 0, 0, 4096 };
            vkCmdCopyBuffer(cb, b, st, 1, &reg);
            CHECK(vkEndCommandBuffer(cb));
            VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
            CHECK(vkQueueSubmit(q, 1, &si, fence)); CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull)); CHECK(vkResetFences(dev, 1, &fence));
            unsigned char *b8 = (unsigned char *)p; int nz = 0;
            for (int i = 0; i < 4096; i++) if (b8[i]) nz++;
            printf("zero fill check: %s (%d nonzero bytes)\n", nz ? "FAIL" : "PASS", nz);
            if (nz) fail = 1;
            vkUnmapMemory(dev, sm); vkDestroyBuffer(dev, st, NULL); vkFreeMemory(dev, sm, NULL);
        } else fail = 1;
        vkDestroyBuffer(dev, b, NULL);
    }

    // ---- two images at different offsets, full pattern roundtrip + independence ----
    {
        const int NI = 2;
        uint32_t W[2] = { 1536, 1024 }, H[2] = { 1024, 768 };
        VkImage im[2]; uint32_t *want[2]; size_t nbytes[2]; VkDeviceMemory smem[2];
        VkBuffer src[2], dst[2];
        uint64_t next_off = 0;
        for (int i = 0; i < NI; i++) {
            VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
                { W[i], H[i], 1 }, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
                VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
            CHECK(vkCreateImage(dev, &ii, NULL, &im[i]));
            VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev, im[i], &mr);
            uint64_t off = align_up(next_off, mr.alignment); next_off = off + mr.size;
            CHECK(vkBindImageMemory(dev, im[i], tblock, off));
            printf("image %d: %ux%u at tiled-block offset %.2f MiB (req %llu align %llu)\n", i, W[i], H[i], off / 1048576.0, (unsigned long long)mr.size, (unsigned long long)mr.alignment);
            size_t n = (size_t)W[i] * H[i]; nbytes[i] = n * 4; want[i] = malloc(nbytes[i]);
            for (uint32_t y = 0; y < H[i]; y++) for (uint32_t x = 0; x < W[i]; x++) want[i][y * W[i] + x] = pat(x, y, i + 1);
            VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, nbytes[i], VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
            CHECK(vkCreateBuffer(dev, &bci, NULL, &src[i])); CHECK(vkCreateBuffer(dev, &bci, NULL, &dst[i]));
            VkMemoryRequirements bmr; vkGetBufferMemoryRequirements(dev, src[i], &bmr);
            size_t off2 = align_up(nbytes[i], bmr.alignment);
            VkMemoryAllocateInfo mai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, off2 + nbytes[i], HOST };
            CHECK(vkAllocateMemory(dev, &mai, NULL, &smem[i]));
            CHECK(vkBindBufferMemory(dev, src[i], smem[i], 0)); CHECK(vkBindBufferMemory(dev, dst[i], smem[i], off2));
            void *p = NULL; CHECK(vkMapMemory(dev, smem[i], 0, VK_WHOLE_SIZE, 0, &p));
            memcpy(p, want[i], nbytes[i]);
        }
        VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
        CHECK(vkBeginCommandBuffer(cb, &cbi));
        for (int i = 0; i < NI; i++) {
            VkImageMemoryBarrier b1 = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, NULL, 0, VK_ACCESS_TRANSFER_WRITE_BIT, VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, im[i], { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
            vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b1);
            VkBufferImageCopy reg = { 0, 0, 0, { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 }, { 0, 0, 0 }, { W[i], H[i], 1 } };
            vkCmdCopyBufferToImage(cb, src[i], im[i], VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &reg);
            VkImageMemoryBarrier b2 = { VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, NULL, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_QUEUE_FAMILY_IGNORED, VK_QUEUE_FAMILY_IGNORED, im[i], { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
            vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &b2);
            vkCmdCopyImageToBuffer(cb, im[i], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, dst[i], 1, &reg);
        }
        CHECK(vkEndCommandBuffer(cb));
        VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
        CHECK(vkQueueSubmit(q, 1, &si, fence)); CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull)); CHECK(vkResetFences(dev, 1, &fence));
        for (int i = 0; i < NI; i++) {
            VkMemoryRequirements bmr; vkGetBufferMemoryRequirements(dev, dst[i], &bmr);
            size_t off2 = align_up(nbytes[i], bmr.alignment);
            void *p = NULL; CHECK(vkMapMemory(dev, smem[i], 0, VK_WHOLE_SIZE, 0, &p));
            uint32_t *got = (uint32_t *)((unsigned char *)p + off2);
            int bad = 0;
            for (size_t k = 0; k < nbytes[i] / 4; k++) if (got[k] != want[i][k]) { if (bad < 3) printf("  img%d mismatch at %zu: got %08x want %08x\n", i, k, got[k], want[i][k]); bad++; }
            printf("image %d pattern roundtrip: %s (%d bad of %zu)\n", i, bad ? "FAIL" : "PASS", bad, nbytes[i] / 4);
            if (bad) fail = 1;
            vkUnmapMemory(dev, smem[i]);
            vkDestroyBuffer(dev, src[i], NULL); vkDestroyBuffer(dev, dst[i], NULL); vkFreeMemory(dev, smem[i], NULL); free(want[i]);
            vkDestroyImage(dev, im[i], NULL);
        }
    }

    // ---- s=8 image bind in the tiled block2 ----
    {
        VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
            { 512, 512, 1 }, 1, 1, VK_SAMPLE_COUNT_8_BIT, VK_IMAGE_TILING_OPTIMAL,
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
            VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
        VkImage ms = VK_NULL_HANDLE; CHECK(vkCreateImage(dev, &ii, NULL, &ms));
        VkResult br = vkBindImageMemory(dev, ms, tblock2, 0);
        printf("s=8 image bind on tiled block2: %d\n", (int)br);
        if (br != VK_SUCCESS) fail = 1;
        vkDestroyImage(dev, ms, NULL);
    }

    // ---- nvmtl_nvk_zero_memory_v1: dirty the block, clear it through the export, verify ----
    {
        VkBufferCreateInfo bci = { VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, NULL, 0, 4096, VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL };
        VkBuffer b = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &bci, NULL, &b));
        if (vkBindBufferMemory(dev, b, tblock2, 0) != VK_SUCCESS) { printf("zero export: buffer bind failed\n"); fail = 1; }
        else {
            VkBuffer st = VK_NULL_HANDLE; CHECK(vkCreateBuffer(dev, &bci, NULL, &st));
            VkMemoryRequirements smr; vkGetBufferMemoryRequirements(dev, st, &smr);
            VkMemoryAllocateInfo smai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, smr.size, HOST };
            VkDeviceMemory sm = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &smai, NULL, &sm));
            CHECK(vkBindBufferMemory(dev, st, sm, 0));
            void *p = NULL; CHECK(vkMapMemory(dev, sm, 0, VK_WHOLE_SIZE, 0, &p));
            memset(p, 0x5A, 4096);
            VkCommandBufferBeginInfo cbi = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL };
            CHECK(vkBeginCommandBuffer(cb, &cbi));
            VkBufferCopy reg = { 0, 0, 4096 };
            vkCmdCopyBuffer(cb, st, b, 1, &reg);
            CHECK(vkEndCommandBuffer(cb));
            VkSubmitInfo si = { VK_STRUCTURE_TYPE_SUBMIT_INFO, NULL, 0, NULL, NULL, 1, &cb, 0, NULL };
            CHECK(vkQueueSubmit(q, 1, &si, fence)); CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull)); CHECK(vkResetFences(dev, 1, &fence));
            zero_mem(dev, tblock2);
            CHECK(vkBeginCommandBuffer(cb, &cbi));
            vkCmdCopyBuffer(cb, b, st, 1, &reg);
            CHECK(vkEndCommandBuffer(cb));
            CHECK(vkQueueSubmit(q, 1, &si, fence)); CHECK(vkWaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ull)); CHECK(vkResetFences(dev, 1, &fence));
            unsigned char *b8 = (unsigned char *)p; int bad = 0;
            for (int i = 0; i < 4096; i++) if (b8[i] != 0) bad++;
            printf("zero export check (nvmtl_nvk_zero_memory_v1 clears a dirty block): %s (%d nonzero bytes)\n", bad ? "FAIL" : "PASS", bad);
            if (bad) fail = 1;
            vkUnmapMemory(dev, sm); vkDestroyBuffer(dev, st, NULL); vkFreeMemory(dev, sm, NULL);
        }
        vkDestroyBuffer(dev, b, NULL);
    }

    // ---- timing: 2131x695 image create+bind+destroy ----
    {
        VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
            { 2131, 695, 1 }, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
            VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT, VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
        uint32_t mtt = 999; VkDeviceMemory big = VK_NULL_HANDLE;
        CHECK(alloc_tiled(dev, 32ull << 20, 65536, 0xfe, 1, &mtt, &big));
        VkMemoryAllocateInfo lmai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, 32ull << 20, DEV };
        VkDeviceMemory lin = VK_NULL_HANDLE; CHECK(vkAllocateMemory(dev, &lmai, NULL, &lin));
        double tt = 0, tl = 0; int n = 40;
        VkImage keep[3] = {0};
        for (int i = 0; i < n; i++) { // tiled: 3 live images cycling offsets 0, 8, 16 MiB
            double a = ms();
            VkImage im = VK_NULL_HANDLE; CHECK(vkCreateImage(dev, &ii, NULL, &im));
            CHECK(vkBindImageMemory(dev, im, big, (uint64_t)(i % 3) * (8ull << 20)));
            if (keep[i % 3]) vkDestroyImage(dev, keep[i % 3], NULL);
            keep[i % 3] = im;
            tt += ms() - a;
        }
        for (int i = 0; i < 3; i++) { if (keep[i]) vkDestroyImage(dev, keep[i], NULL); keep[i] = VK_NULL_HANDLE; }
        for (int i = 0; i < n; i++) { // linear block: separate VA per image, 3 live at alternating offsets
            double a = ms();
            VkImage im = VK_NULL_HANDLE; CHECK(vkCreateImage(dev, &ii, NULL, &im));
            CHECK(vkBindImageMemory(dev, im, lin, (uint64_t)(i % 3) * (8ull << 20)));
            if (keep[i % 3]) vkDestroyImage(dev, keep[i % 3], NULL);
            keep[i % 3] = im;
            tl += ms() - a;
        }
        for (int i = 0; i < 3; i++) if (keep[i]) vkDestroyImage(dev, keep[i], NULL);
        printf("timing 2131x695 create+bind(+destroy prev): tiled %.3f ms/iter, linear %.3f ms/iter (n=%d)\n", tt / n, tl / n, n);
    }
    printf("RESULT %s\n", fail ? "FAIL" : "OK");
    return fail ? 1 : 0;
}
