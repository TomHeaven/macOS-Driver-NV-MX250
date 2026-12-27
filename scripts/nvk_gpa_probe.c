// GetInstanceProcAddr / GetDeviceProcAddr semantics probe for the installed NVK dylib, using only the
// minimal Vulkan ABI (no Vulkan headers). Unimplemented entrypoints must stay NULL after the weak-stub
// change (the entrypoint table now holds stub pointers into __TEXT,__vkstub instead of unresolved weak
// imports), while implemented ones must still be returned.
#define VK_NO_PROTOTYPES
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef void *VkInstance, *VkPhysicalDevice, *VkDevice, *VkAllocationCallbacks, *PFN_vkVoidFunction;
typedef int32_t VkResult;
typedef struct { int sType; const void *pNext; const char *pApplicationName; uint32_t applicationVersion;
                 const char *pEngineName; uint32_t engineVersion; uint32_t apiVersion; } VkApplicationInfo;
typedef struct { int sType; const void *pNext; uint32_t flags; const VkApplicationInfo *pApplicationInfo;
                 uint32_t enabledLayerCount; const char *const *ppEnabledLayerNames;
                 uint32_t enabledExtensionCount; const char *const *ppEnabledExtensionNames; } VkInstanceCreateInfo;
typedef struct { int sType; const void *pNext; uint32_t flags; uint32_t queueFamilyIndex; uint32_t queueCount;
                 const float *pQueuePriorities; } VkDeviceQueueCreateInfo;
typedef struct { int sType; const void *pNext; uint32_t flags; uint32_t queueCreateInfoCount;
                 const VkDeviceQueueCreateInfo *pQueueCreateInfos; uint32_t enabledLayerCount;
                 const char *const *ppEnabledLayerNames; uint32_t enabledExtensionCount;
                 const char *const *ppEnabledExtensionNames; const void *pEnabledFeatures; } VkDeviceCreateInfo;
typedef VkResult (*PFN_vkCreateInstance)(const VkInstanceCreateInfo *, const VkAllocationCallbacks *, VkInstance *);
typedef VkResult (*PFN_vkEnumeratePhysicalDevices)(VkInstance, uint32_t *, VkPhysicalDevice *);
typedef VkResult (*PFN_vkCreateDevice)(VkPhysicalDevice, const VkDeviceCreateInfo *, const VkAllocationCallbacks *, VkDevice *);
typedef PFN_vkVoidFunction (*PFN_vkGetInstanceProcAddr)(VkInstance, const char *);
typedef PFN_vkVoidFunction (*PFN_vkGetDeviceProcAddr)(VkDevice, const char *);
typedef void (*PFN_vkDestroyDevice)(VkDevice, const VkAllocationCallbacks *);
typedef void (*PFN_vkDestroyInstance)(VkInstance, const VkAllocationCallbacks *);
static int fails;
static void check(const char *kind, PFN_vkVoidFunction fn, const char *name, int want) {
    int have = fn != NULL;
    if (have != want) { printf("FAIL: %s %s -> %s (want %s)\n", kind, name, have ? "non-NULL" : "NULL", want ? "non-NULL" : "NULL"); fails++; }
    else printf("PASS: %s %s -> %s\n", kind, name, have ? "non-NULL" : "NULL");
}
int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s <lib>\n", argv[0]); return 2; }
    void *dl = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!dl) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 2; }
    PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(dl, "vk_icdGetInstanceProcAddr");
    if (!gipa) gipa = (PFN_vkGetInstanceProcAddr)dlsym(dl, "vkGetInstanceProcAddr");
    if (!gipa) { fprintf(stderr, "FAIL: no vk_icdGetInstanceProcAddr\n"); return 2; }
    PFN_vkCreateInstance create_instance = (PFN_vkCreateInstance)gipa(NULL, "vkCreateInstance");
    VkApplicationInfo app = { 0, NULL, "nvk_gpa_probe", 0, "nvk_gpa_probe", 0, (1u << 22) | (2u << 12) };
    VkInstanceCreateInfo ici = { 1, NULL, 0, &app, 0, NULL, 0, NULL };
    VkInstance inst = NULL;
    VkResult r = create_instance ? create_instance(&ici, NULL, &inst) : -1;
    if (r != 0 || !inst) { printf("FAIL: vkCreateInstance -> %d\n", r); return 3; }
    static const struct { const char *name; int want; } inst_names[] = {
        { "vkCreateInstance", 1 }, { "vkDestroyInstance", 1 }, { "vkEnumeratePhysicalDevices", 1 },
        { "vkGetPhysicalDeviceProperties", 1 }, { "vkGetInstanceProcAddr", 1 }, { "vkGetDeviceProcAddr", 1 },
        { "vkEnumerateDeviceExtensionProperties", 1 }, { "vkCreateVideoSessionKHR", 1 },
        { "vkGetPhysicalDeviceCooperativeMatrixPropertiesKHR", 1 },
        { "vkEnumerateInstanceLayerProperties", 0 }, { "vkGetPhysicalDeviceDisplayPropertiesKHR", 0 },
        { "vkCreateDisplayPlaneSurfaceKHR", 0 }, { "vkAcquireDrmDisplayEXT", 0 },
        { "vkCreateAndroidSurfaceKHR", 0 }, { "vkCreateWin32SurfaceKHR", 0 },
        { "vkGetPhysicalDeviceSurfaceCapabilitiesKHR", 0 }, { "vkDestroySurfaceKHR", 0 },
    };
    for (size_t i = 0; i < sizeof inst_names / sizeof *inst_names; i++)
        check("I", gipa(inst, inst_names[i].name), inst_names[i].name, inst_names[i].want);
    PFN_vkEnumeratePhysicalDevices epd = (PFN_vkEnumeratePhysicalDevices)gipa(inst, "vkEnumeratePhysicalDevices");
    PFN_vkCreateDevice create_device = (PFN_vkCreateDevice)gipa(inst, "vkCreateDevice");
    uint32_t n = 1; VkPhysicalDevice pd = NULL;
    if (!epd || !create_device || epd(inst, &n, &pd) != 0 || !pd) { printf("FAIL: no physical device\n"); return 4; }
    float prio = 1.0f;
    VkDeviceQueueCreateInfo qci = { 2, NULL, 0, 0, 1, &prio };
    VkDeviceCreateInfo dci = { 3, NULL, 0, 1, &qci, 0, NULL, 0, NULL, NULL };
    VkDevice dev = NULL;
    r = create_device(pd, &dci, NULL, &dev);
    if (r != 0 || !dev) { printf("FAIL: vkCreateDevice -> %d\n", r); return 4; }
    PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)gipa(inst, "vkGetDeviceProcAddr");
    static const struct { const char *name; int want; } dev_names[] = {
        { "vkGetDeviceProcAddr", 1 }, { "vkDestroyDevice", 1 }, { "vkCreateBuffer", 1 }, { "vkCmdDraw", 1 },
        { "vkCmdDispatch", 1 }, { "vkCreateRenderPass2", 1 }, { "vkCmdDispatchIndirect", 1 },
        { "vkCmdBeginRenderPass", 1 }, { "vkQueueSubmit", 1 }, { "vkWaitForFences", 1 },
        { "vkCreatePipelineLayout", 1 },
        { "vkAcquireNextImageKHR", 0 }, { "vkCreateAccelerationStructure2KHR", 0 },
        { "vkCmdDispatchIndirect2KHR", 0 }, { "vkCmdSetDispatchParametersARM", 0 },
        { "vkCreateVideoSessionKHR", 0 },
    };
    for (size_t i = 0; i < sizeof dev_names / sizeof *dev_names; i++)
        check("D", gdpa(dev, dev_names[i].name), dev_names[i].name, dev_names[i].want);
    PFN_vkDestroyDevice destroy_device = (PFN_vkDestroyDevice)gipa(inst, "vkDestroyDevice");
    PFN_vkDestroyInstance destroy_instance = (PFN_vkDestroyInstance)gipa(inst, "vkDestroyInstance");
    if (destroy_device) destroy_device(dev, NULL);
    if (destroy_instance) destroy_instance(inst, NULL);
    if (fails) { printf("GPA FAIL (%d)\n", fails); return 1; }
    printf("GPA OK\n");
    return 0;
}
