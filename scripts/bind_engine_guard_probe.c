// test104/105: safe NVRMLegacy BIND guard probe (root-only, no channel/ctxdma/memory allocations).
// The earlier full channel version crashed the kernel in NVRMLegacyClient::clientClose -> NvRmFree during the
// final RM client destroy: allocating a raw legacy channel with minimal zeroed parameters leaves the 387 RM's
// internal state broken. This probe only opens a normal root client (same as every NVK process) and sends BIND
// controls that the NVRMLegacy guard must reject locally before any RM call:
//   - invalid engineType 0x49 -> NV_ERR_INVALID_ARGUMENT (0x1f)
//   - oversized params block (8 bytes) -> NV_ERR_INVALID_PARAM_STRUCT (0x3a)
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <nvos.h>
#include <class/cl0000.h>
#include <class/cl2080_notification.h>
#include <ctrl/ctrla06f/ctrla06fgpfifo.h>

#define NV_ESC_RM_ALLOC 0x2Bu
#define NV_ESC_RM_CONTROL 0x2Au

static io_connect_t conn;
static int esc(uint32_t cmd, void *data, size_t size) {
    uint64_t in = cmd; size_t out = size;
    kern_return_t kr = IOConnectCallMethod(conn, 1, &in, 1, data, size, NULL, NULL, data, &out);
    if (kr != KERN_SUCCESS) { printf("IOConnect kr 0x%x\n", kr); return -1; }
    return 0;
}
static NV_STATUS alloc_root(NvU32 *hnew) {
    NVOS21_PARAMETERS p; memset(&p, 0, sizeof p);
    p.hClass = NV01_ROOT_CLIENT; p.hObjectNew = *hnew;
    if (esc(NV_ESC_RM_ALLOC, &p, sizeof p)) return 0xffffffff;
    if (p.status == NV_OK) *hnew = p.hObjectNew;
    return p.status;
}
static NV_STATUS ctl(NvU32 client, NvU32 obj, NvU32 cmd, void *parms, NvU32 size) {
    NVOS54_PARAMETERS p; memset(&p, 0, sizeof p);
    p.hClient = client; p.hObject = obj; p.cmd = cmd; p.params = (NvP64)(uintptr_t)parms; p.paramsSize = size;
    if (esc(NV_ESC_RM_CONTROL, &p, sizeof p)) return 0xffffffff;
    return p.status;
}
int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRMLegacy"));
    if (!svc) { printf("no NVRMLegacy service\n"); return 1; }
    if (IOServiceOpen(svc, mach_task_self(), 0, &conn) != KERN_SUCCESS) { printf("IOServiceOpen failed\n"); return 1; }
    NvU32 root = 0;
    NV_STATUS st = alloc_root(&root);
    printf("root client -> status 0x%x handle 0x%x\n", (unsigned)st, (unsigned)root);
    if (st) return 1;

    NVA06F_CTRL_BIND_PARAMS bad; bad.engineType = 0x49;
    NV_STATUS s1 = ctl(root, root, NVA06F_CTRL_CMD_BIND, &bad, sizeof bad);
    printf("invalid BIND engineType 0x49 -> status 0x%x\n", (unsigned)s1);

    struct { NvU32 engineType; NvU32 pad; } over = { NV2080_ENGINE_TYPE_GRAPHICS, 0 };
    NV_STATUS s2 = ctl(root, root, NVA06F_CTRL_CMD_BIND, &over, sizeof over);
    printf("oversized BIND -> status 0x%x\n", (unsigned)s2);

    int ok = (s1 == NV_ERR_INVALID_ARGUMENT && s2 == NV_ERR_INVALID_PARAM_STRUCT);
    printf("%s\n", ok ? "RESULT OK" : "RESULT FAIL");
    return ok ? 0 : 3;
}
