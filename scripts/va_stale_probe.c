// Vulkan test for the nvk-va-cache stale-binding fix (no reboot needed; runs against the NVK ICD json).
//
// Case 1 (normal order): allocate memory, create an image, bind, destroy the image (its VA range is parked in the
//   NVK VA cache still mapped to the memory), free the memory (forget_mem unmaps and clears the parked range), then
//   allocate a new memory and bind a new image of the same size. Expected OK before and after the fix.
// Case 2 (memory freed while the image is still alive): free the VkDeviceMemory before destroying the image (the
//   order NVMTL's heap/buffer teardown can produce around a deferred free). The parked range still names the dead
//   memory object; before the fix the next same-size bind tried to unmap that object and failed with
//   NV_ERR_OBJECT_NOT_FOUND (0x57) -> VK_ERROR_UNKNOWN. After the fix forget_mem clears the live range's binding and
//   the bind succeeds.
#define VK_NO_PROTOTYPES
#include <vulkan/vulkan.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

static PFN_vkGetPhysicalDeviceMemoryProperties g_gpmp;
#define CHECK(x) do { VkResult _r = (x); if (_r != VK_SUCCESS) { fprintf(stderr, "  %s -> %d\n", #x, (int)_r); return 0; } } while (0)

static uint32_t mem_type(VkPhysicalDevice pd, uint32_t bits, VkMemoryPropertyFlags want) {
    VkPhysicalDeviceMemoryProperties mp; g_gpmp(pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & want) == want) return i;
    return UINT32_MAX;
}

int main(void) {
    void *lh = dlopen("/Library/GPUBundles/nvmtl/libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lh) { fprintf(stderr, "no loader: %s\n", dlerror()); return 2; }
    PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(lh, "vkGetInstanceProcAddr");
    PFN_vkCreateInstance vkCreateInstance = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");
    VkApplicationInfo ai = { VK_STRUCTURE_TYPE_APPLICATION_INFO, NULL, "va_stale", 0, "va_stale", 0, VK_API_VERSION_1_3 };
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
    VkDevice dev = VK_NULL_HANDLE;
    if (vkCreateDevice(pd, &dci, NULL, &dev) != VK_SUCCESS) { fprintf(stderr, "device fail\n"); return 1; }
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)vkGetDeviceProcAddr;
    #define GD(name) PFN_##name name = (PFN_##name)gdpa(dev, #name)
    GD(vkCreateImage); GD(vkDestroyImage); GD(vkGetImageMemoryRequirements);
    GD(vkAllocateMemory); GD(vkFreeMemory); GD(vkBindImageMemory);

    VkImageCreateInfo ii = { VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, NULL, 0, VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM,
        { 512, 512, 1 }, 1, 1, VK_SAMPLE_COUNT_1_BIT, VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
        VK_SHARING_MODE_EXCLUSIVE, 0, NULL, VK_IMAGE_LAYOUT_UNDEFINED };
    VkImage tmp = VK_NULL_HANDLE;
    if (vkCreateImage(dev, &ii, NULL, &tmp) != VK_SUCCESS) { fprintf(stderr, "image create fail\n"); return 1; }
    VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev, tmp, &mr);
    vkDestroyImage(dev, tmp, NULL);
    uint32_t mt = mem_type(pd, mr.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    printf("image req %llu B align %llu, memory type %u\n",
           (unsigned long long)mr.size, (unsigned long long)mr.alignment, mt);
    VkMemoryAllocateInfo ma = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, mr.size, mt };
    int ok = 0;

    for (int kase = 0; kase < 2; kase++) {
        VkDeviceMemory m1 = VK_NULL_HANDLE, m2 = VK_NULL_HANDLE;
        VkImage i1 = VK_NULL_HANDLE, i2 = VK_NULL_HANDLE;
        int bad = 0;
        if (vkAllocateMemory(dev, &ma, NULL, &m1) != VK_SUCCESS) { printf("case %d: m1 alloc FAIL\n", kase); bad = 1; }
        if (!bad && vkCreateImage(dev, &ii, NULL, &i1) != VK_SUCCESS) { printf("case %d: i1 create FAIL\n", kase); bad = 1; }
        if (!bad && vkBindImageMemory(dev, i1, m1, 0) != VK_SUCCESS) { printf("case %d: i1 bind FAIL\n", kase); bad = 1; }
        if (kase == 0) {
            // normal teardown: image first (parks its VA), then the memory (forget_mem clears the parked range)
            if (i1) vkDestroyImage(dev, i1, NULL);
            if (m1) vkFreeMemory(dev, m1, NULL);
        } else {
            // memory freed while the image is still alive; the image dies afterwards with a stale binding record
            if (m1) vkFreeMemory(dev, m1, NULL);
            if (i1) vkDestroyImage(dev, i1, NULL);
        }
        if (!bad && vkAllocateMemory(dev, &ma, NULL, &m2) != VK_SUCCESS) { printf("case %d: m2 alloc FAIL\n", kase); bad = 1; }
        if (!bad && vkCreateImage(dev, &ii, NULL, &i2) != VK_SUCCESS) { printf("case %d: i2 create FAIL\n", kase); bad = 1; }
        if (!bad && vkBindImageMemory(dev, i2, m2, 0) != VK_SUCCESS) { printf("case %d: i2 bind FAIL\n", kase); bad = 1; }
        else if (!bad) printf("case %d (%s): reuse bind OK\n", kase, kase ? "memory freed before image" : "normal order");
        if (i2) vkDestroyImage(dev, i2, NULL);
        if (m2) vkFreeMemory(dev, m2, NULL);
        if (!bad) ok++;
    }
    printf("RESULT %s\n", ok == 2 ? "OK" : "FAIL");
    return ok == 2 ? 0 : 1;
}
