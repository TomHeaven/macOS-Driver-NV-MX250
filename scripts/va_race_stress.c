// Multi-threaded stress for the nvk-va-cache fix (scripts/va_race_stress.c, built to tmp/va_race_stress).
// Threads "free" allocate a VkDeviceMemory + image of a fixed size, destroy the image (parking its VA range in the
// NVK VA cache) and free the memory; threads "use" concurrently create/destroy images of the same size bound to a
// long-lived memory, popping those parked ranges while a free runs forget_mem. Before the fix (forget_mem only
// walked the parked list and bind_mem ran outside the cache lock) this race left a parked range naming the freed
// memory handle: the next bind failed with NV_ERR_OBJECT_NOT_FOUND (0x57) and, once the failed range was parked
// back, every later bind of that size failed too. Usage: va_race_stress [iters=1500] [free_threads=2] [use_threads=2]
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>

static PFN_vkGetPhysicalDeviceMemoryProperties g_gpmp;
static uint32_t g_mt;
static VkMemoryRequirements g_mr;
static VkImageCreateInfo g_ii;
static int g_iters = 1500;
static VkDevice g_dev;
static VkDeviceMemory g_keep;
static PFN_vkCreateImage pCreateImage; static PFN_vkDestroyImage pDestroyImage;
static PFN_vkAllocateMemory pAllocateMemory; static PFN_vkFreeMemory pFreeMemory;
static PFN_vkBindImageMemory pBindImageMemory;
static volatile int g_alloc_fail, g_bind_fail, g_create_fail;

static uint32_t mem_type(VkPhysicalDevice pd, uint32_t bits, VkMemoryPropertyFlags want) {
    VkPhysicalDeviceMemoryProperties mp; g_gpmp(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want) return i;
    return UINT32_MAX;
}

static void *thread_free(void *arg) {
    (void)arg;
    VkMemoryAllocateInfo ma = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, g_mr.size, g_mt };
    for (int k = 0; k < g_iters; k++) {
        VkDeviceMemory m = VK_NULL_HANDLE;
        if (pAllocateMemory(g_dev, &ma, NULL, &m) != VK_SUCCESS) { __sync_fetch_and_add(&g_alloc_fail, 1); continue; }
        VkImage im = VK_NULL_HANDLE;
        if (pCreateImage(g_dev, &g_ii, NULL, &im) == VK_SUCCESS) {
            if (pBindImageMemory(g_dev, im, m, 0) != VK_SUCCESS) __sync_fetch_and_add(&g_bind_fail, 1);
            pDestroyImage(g_dev, im, NULL);
        } else __sync_fetch_and_add(&g_create_fail, 1);
        pFreeMemory(g_dev, m, NULL);
    }
    return NULL;
}

static void *thread_use(void *arg) {
    (void)arg;
    for (int k = 0; k < g_iters; k++) {
        VkImage im = VK_NULL_HANDLE;
        if (pCreateImage(g_dev, &g_ii, NULL, &im) != VK_SUCCESS) { __sync_fetch_and_add(&g_create_fail, 1); continue; }
        if (pBindImageMemory(g_dev, im, g_keep, 0) != VK_SUCCESS) __sync_fetch_and_add(&g_bind_fail, 1);
        pDestroyImage(g_dev, im, NULL);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc > 1) g_iters = atoi(argv[1]);
    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "va_race", 0, "va_race", 0, VK_API_VERSION_1_3 };
    VkInstanceCreateInfo ici = { VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, NULL, 0, &ai, 0, NULL, 0, NULL };
    VkInstance inst = VK_NULL_HANDLE;
    if (vkCreateInstance(&ici, NULL, &inst) != VK_SUCCESS) { fprintf(stderr, "instance fail\n"); return 1; }
    #define GI(name) PFN_##name name = (PFN_##name)gipa(inst, #name)
    GI(vkEnumeratePhysicalDevices); GI(vkGetPhysicalDeviceMemoryProperties); g_gpmp = vkGetPhysicalDeviceMemoryProperties;
    GI(vkGetPhysicalDeviceQueueFamilyProperties); GI(vkCreateDevice); GI(vkGetDeviceProcAddr);
    uint32_t np = 0; vkEnumeratePhysicalDevices(inst, &np, NULL);
    VkPhysicalDevice pd = VK_NULL_HANDLE; vkEnumeratePhysicalDevices(inst, &np, &pd);
    uint32_t nq = 0; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, NULL);
    VkQueueFamilyProperties qf[8]; vkGetPhysicalDeviceQueueFamilyProperties(pd, &nq, qf);
    uint32_t qf_idx = 0; for (uint32_t i = 0; i < nq && i < 8; i++) if (qf[i].queueFlags & VK_QUEUE_GRAPHICS_BIT) { qf_idx = i; break; }
    float prio = 1.0f; VkDeviceQueueCreateInfo qci = { VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, NULL, 0, qf_idx, 1, &prio };
    VkDeviceCreateInfo dci = { VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, NULL, 0, 1, &qci, 0, NULL, 0, NULL, NULL };
    if (vkCreateDevice(pd, &dci, NULL, &g_dev) != VK_SUCCESS) { fprintf(stderr, "device fail\n"); return 1; }
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(g_dev, #name)
    GD(vkCreateImage); GD(vkDestroyImage); GD(vkGetImageMemoryRequirements);
    GD(vkAllocateMemory); GD(vkFreeMemory); GD(vkBindImageMemory);
    pCreateImage = vkCreateImage; pDestroyImage = vkDestroyImage; pAllocateMemory = vkAllocateMemory;
    pFreeMemory = vkFreeMemory; pBindImageMemory = vkBindImageMemory;
    g_ii = (VkImageCreateInfo){ VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
        { 512, 512, 1 }, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
        VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
    VkImage tmp = VK_NULL_HANDLE;
    if (vkCreateImage(g_dev, &g_ii, NULL, &tmp) != VK_SUCCESS) { fprintf(stderr, "create fail\n"); return 1; }
    vkGetImageMemoryRequirements(g_dev, tmp, &g_mr);
    vkDestroyImage(g_dev, tmp, NULL);
    g_mt = mem_type(pd, g_mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    VkMemoryAllocateInfo ma = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, g_mr.size, g_mt };
    if (vkAllocateMemory(g_dev, &ma, NULL, &g_keep) != VK_SUCCESS) { fprintf(stderr, "keep alloc fail\n"); return 1; }
    int nfree = argc > 2 ? atoi(argv[2]) : 2, nuse = argc > 3 ? atoi(argv[3]) : 2;
    printf("iters=%d free_threads=%d use_threads=%d image req %llu B align %llu\n", g_iters, nfree, nuse,
           (unsigned long long)g_mr.size, (unsigned long long)g_mr.alignment);
    pthread_t th[16];
    if (nfree > 8) nfree = 8;
    if (nuse > 8) nuse = 8;
    for (int i = 0; i < nfree; i++) pthread_create(&th[i], NULL, thread_free, NULL);
    for (int i = 0; i < nuse; i++) pthread_create(&th[nfree + i], NULL, thread_use, NULL);
    for (int i = 0; i < nfree + nuse; i++) pthread_join(th[i], NULL);
    pFreeMemory(g_dev, g_keep, NULL);
    int bad = g_alloc_fail + g_bind_fail + g_create_fail;
    printf("alloc_fail=%d bind_fail=%d create_fail=%d\n", g_alloc_fail, g_bind_fail, g_create_fail);
    printf("RESULT %s\n", bad ? "FAIL" : "OK");
    return bad ? 1 : 0;
}
