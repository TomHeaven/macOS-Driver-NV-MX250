// hostmem_probe: exercise NVRMLegacy's NVOS02 host-memory import (NV01_MEMORY_SYSTEM_OS_DESCRIPTOR, class 0x71)
// with the NVK host-pointer flags (LOCATION_PCI | MAPPING_NO_MAP | COHERENCY_CACHED | PHYSICALITY_NONCONTIGUOUS).
// Regression for the 2026-12-23 kernel panic: NVRMLegacy passed a kernel mapping address to NvRmAllocMemory64, but
// the 387 RM's osCreateMemFromOsDescriptor expects an IOMemoryDescriptor OSObject and read the caller's buffer
// contents (0x5a5a...) as a vtable. The fix hands the prepared IOMemoryDescriptor to the RM.
// Build: xcrun clang -O2 -arch x86_64 -framework IOKit -framework CoreFoundation -o tmp/hostmem_probe scripts/hostmem_probe.c
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

typedef uint32_t NvU32;
typedef struct { uint32_t hRoot, hObjectParent, hObjectNew, hClass; uint64_t pAllocParms; uint32_t paramsSize; int32_t status; } NVOS21;
typedef uint32_t NvU32;
typedef struct { uint32_t hRoot, hObjectParent, hObjectOld; int32_t status; } NVOS00;
typedef struct {
    uint32_t hRoot, hObjectParent, hObjectNew, hClass, flags;
    uint32_t _pad0;
    uint64_t pMemory;
    uint64_t limit;
    int32_t status;
    uint32_t _pad1;
    int32_t fd;
    uint32_t _pad2;
} NVOS02FD;
_Static_assert(sizeof(NVOS02FD) == 56, "nv_ioctl_nvos02_parameters_with_fd size");

static io_connect_t conn;
static int esc(uint32_t cmd, void *data, size_t size) {
    uint64_t in = cmd; size_t out = size;
    return IOConnectCallMethod(conn, 1, &in, 1, data, size, NULL, NULL, data, &out) == KERN_SUCCESS ? 0 : -1;
}
static int32_t alloc(NvU32 root, NvU32 parent, NvU32 *hnew, NvU32 cls, void *parms) {
    NVOS21 p; memset(&p, 0, sizeof p);
    p.hRoot = root; p.hObjectParent = parent; p.hObjectNew = *hnew; p.hClass = cls;
    p.pAllocParms = (uint64_t)(uintptr_t)parms;
    if (esc(0x2B, &p, sizeof p)) return -1;
    if (p.status == 0) *hnew = p.hObjectNew;
    return p.status;
}
static int32_t fre(NvU32 root, NvU32 parent, NvU32 h) {
    NVOS00 p; memset(&p, 0, sizeof p);
    p.hRoot = root; p.hObjectParent = parent; p.hObjectOld = h;
    if (esc(0x29, &p, sizeof p)) return -1;
    return p.status;
}
static int32_t alloc_hostmem(NvU32 root, NvU32 parent, NvU32 *hnew, void *buf, uint64_t len) {
    NVOS02FD p; memset(&p, 0, sizeof p);
    p.hRoot = root; p.hObjectParent = parent; p.hObjectNew = *hnew;
    p.hClass = 0x71; /* NV01_MEMORY_SYSTEM_OS_DESCRIPTOR */
    p.flags = 0x40001010u; /* MAPPING_NO_MAP | COHERENCY_CACHED | PHYSICALITY_NONCONTIGUOUS */
    p.pMemory = (uint64_t)(uintptr_t)buf;
    p.limit = len - 1;
    p.fd = -1;
    if (esc(0x27, &p, sizeof p)) return -1; /* NV_ESC_RM_ALLOC_MEMORY */
    if (p.status == 0) *hnew = p.hObjectNew;
    return p.status;
}

int main(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NVRMLegacy"));
    if (!svc) { printf("hostmem_probe: no NVRMLegacy service\n"); return 1; }
    if (IOServiceOpen(svc, mach_task_self(), 0, &conn) != KERN_SUCCESS) { printf("hostmem_probe: open failed\n"); return 1; }
    IOObjectRelease(svc);
    NvU32 root = 0;
    if (alloc(0, 0, &root, 0x41, NULL)) { printf("hostmem_probe: root alloc failed\n"); return 1; }
    NvU32 a80[14]; memset(a80, 0, sizeof a80); a80[1] = root;
    NvU32 dev = 0;
    if (alloc(root, root, &dev, 0x80, a80)) { printf("hostmem_probe: device alloc failed\n"); return 1; }
    NvU32 a20[1] = {0}; NvU32 sub = 0;
    if (alloc(root, dev, &sub, 0x2080, a20)) { printf("hostmem_probe: subdevice alloc failed\n"); return 1; }
    printf("root=0x%x dev=0x%x sub=0x%x\n", root, dev, sub);

    int fail = 0, ok = 0;
    for (int i = 0; i < 3; i++) {
        void *buf = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (buf == MAP_FAILED) { printf("mmap failed\n"); fail = 1; break; }
        memset(buf, 0x5a, 4096);
        NvU32 h = 0;
        int32_t st = alloc_hostmem(root, dev, &h, buf, 4096);
        printf("iter %d: NVOS02 host import -> status 0x%x handle 0x%x\n", i, (unsigned)st, h);
        if (st == 0) {
            int32_t fst = fre(root, dev, h);
            printf("iter %d: free -> status 0x%x\n", i, (unsigned)fst);
            if (fst == 0) ok++; else fail = 1;
        } else fail = 1;
        munmap(buf, 4096);
    }
    /* Two live imports at once, then free both. */
    if (!fail) {
        void *b1 = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        void *b2 = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (b1 != MAP_FAILED && b2 != MAP_FAILED) {
            memset(b1, 0x33, 8192); memset(b2, 0x44, 4096);
            NvU32 h1 = 0, h2 = 0;
            int32_t s1 = alloc_hostmem(root, dev, &h1, b1, 8192);
            int32_t s2 = alloc_hostmem(root, dev, &h2, b2, 4096);
            printf("pair: status 0x%x/0x%x handles 0x%x/0x%x\n", (unsigned)s1, (unsigned)s2, h1, h2);
            if (s1 == 0) { int32_t f = fre(root, dev, h1); printf("pair free1 -> 0x%x\n", (unsigned)f); if (f) fail = 1; }
            if (s2 == 0) { int32_t f = fre(root, dev, h2); printf("pair free2 -> 0x%x\n", (unsigned)f); if (f) fail = 1; }
            if (s1 || s2) fail = 1;
        }
        if (b1 != MAP_FAILED) munmap(b1, 8192);
        if (b2 != MAP_FAILED) munmap(b2, 4096);
    }
    IOServiceClose(conn);
    if (fail || ok < 3) { printf("RESULT FAIL\n"); return 1; }
    printf("RESULT OK\n");
    return 0;
}
