// test104: safe NVRMLegacy BIND guard probe.
// Creates one ordinary channel through the same minimal 610->387 path as nvrml_probe6, then sends BIND with an
// invalid engineType (0x49) and an oversized parameter block. The patched NVRMLegacy must reject both locally
// with NV_ERR_INVALID_ARGUMENT (0x1f) / NV_ERR_INVALID_PARAM_STRUCT (0x3a) and MUST NOT pass them to the 387 RM
// (the test103 bindprobe crash came from sending arbitrary engineType candidates to the RM).
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <nvos.h>
#include <class/cl0000.h>
#include <class/cl0080.h>
#include <class/cl2080.h>
#include <ctrl/ctrl0000/ctrl0000gpu.h>
#include <ctrl/ctrl0080/ctrl0080gpu.h>
#include <ctrl/ctrl2080/ctrl2080gpu.h>
#include <ctrl/ctrla06f/ctrla06fgpfifo.h>
#include <alloc/alloc_channel.h>

#define NV_ESC_RM_ALLOC 0x2Bu
#define NV_ESC_RM_CONTROL 0x2Au

static io_connect_t conn;
static int esc(uint32_t cmd, void *data, size_t size) {
    uint64_t in = cmd; size_t out = size;
    kern_return_t kr = IOConnectCallMethod(conn, 1, &in, 1, data, size, NULL, NULL, data, &out);
    if (kr != KERN_SUCCESS) { printf("IOConnect kr 0x%x\n", kr); return -1; }
    return 0;
}
static NV_STATUS alloc(NvU32 root, NvU32 parent, NvU32 *hnew, NvU32 cls, void *parms) {
    NVOS21_PARAMETERS p; memset(&p, 0, sizeof p);
    p.hRoot = root; p.hObjectParent = parent; p.hObjectNew = *hnew; p.hClass = cls; p.pAllocParms = (NvP64)(uintptr_t)parms;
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
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRMLegacy"));
    if (!svc) { printf("no NVRMLegacy service\n"); return 1; }
    if (IOServiceOpen(svc, mach_task_self(), 0, &conn) != KERN_SUCCESS) { printf("IOServiceOpen failed\n"); return 1; }
    NvU32 root = 0; if (alloc(0, 0, &root, NV01_ROOT_CLIENT, NULL)) { printf("root alloc failed\n"); return 1; }
    NV0000_CTRL_GPU_GET_ID_INFO_V2_PARAMS id; memset(&id, 0, sizeof id); id.gpuId = 0x100;
    if (ctl(root, root, NV0000_CTRL_CMD_GPU_GET_ID_INFO_V2, &id, sizeof id)) { printf("gpu id failed\n"); return 1; }
    NV0080_ALLOC_PARAMETERS a80; memset(&a80, 0, sizeof a80); a80.deviceId = id.deviceInstance; a80.hClientShare = root;
    NvU32 dev = 0; if (alloc(root, root, &dev, NV01_DEVICE_0, &a80)) { printf("dev alloc failed\n"); return 1; }
    NV2080_ALLOC_PARAMETERS a20; memset(&a20, 0, sizeof a20); a20.subDeviceId = id.subDeviceInstance;
    NvU32 sub = 0; if (alloc(root, dev, &sub, NV20_SUBDEVICE_0, &a20)) { printf("sub alloc failed\n"); return 1; }

    NV_MEMORY_ALLOCATION_PARAMS mp; memset(&mp, 0, sizeof mp);
    mp.owner = root; mp.type = NVOS32_TYPE_IMAGE;
    mp.flags = NVOS32_ALLOC_FLAGS_ALIGNMENT_FORCE;
    mp.attr = DRF_DEF(OS32, _ATTR, _PAGE_SIZE, _4KB) | DRF_DEF(OS32, _ATTR, _LOCATION, _PCI) | DRF_DEF(OS32, _ATTR, _COHERENCY, _CACHED);
    mp.size = 0x1000; mp.alignment = 0x1000;
    NvU32 hmem = 0; NV_STATUS st = alloc(root, dev, &hmem, 0x3e, &mp);
    if (st) { printf("mem alloc failed 0x%x\n", (unsigned)st); return 1; }
    NV_CONTEXT_DMA_ALLOCATION_PARAMS cd; memset(&cd, 0, sizeof cd);
    cd.hMemory = hmem; cd.limit = 0xfff; cd.flags = 0x3u;
    NvU32 hdma = 0; st = alloc(root, dev, &hdma, 0x2, &cd);
    if (st) { printf("ctxdma alloc failed 0x%x\n", (unsigned)st); return 1; }
    NV_CHANNEL_ALLOC_PARAMS chp; memset(&chp, 0, sizeof chp);
    chp.hObjectError = hdma; chp.gpFifoOffset = 0; chp.gpFifoEntries = 0x8000;
    NvU32 hch = 0; st = alloc(root, dev, &hch, 0xc06f, &chp);
    printf("channel 0xc06f -> status 0x%x handle 0x%x\n", (unsigned)st, (unsigned)hch);
    if (st) return 2;

    NVA06F_CTRL_BIND_PARAMS bad; bad.engineType = 0x49;
    NV_STATUS s1 = ctl(root, hch, NVA06F_CTRL_CMD_BIND, &bad, sizeof bad);
    printf("invalid BIND engineType 0x49 -> status 0x%x\n", (unsigned)s1);
    struct { NvU32 engineType; NvU32 pad; } over = { NV2080_ENGINE_TYPE_GRAPHICS, 0 };
    NV_STATUS s2 = ctl(root, hch, NVA06F_CTRL_CMD_BIND, &over, sizeof over);
    printf("oversized BIND -> status 0x%x\n", (unsigned)s2);
    int ok = (s1 == NV_ERR_INVALID_ARGUMENT && s2 == NV_ERR_INVALID_PARAM_STRUCT);
    printf("%s\n", ok ? "RESULT OK" : "RESULT FAIL");
    return ok ? 0 : 3;
}
