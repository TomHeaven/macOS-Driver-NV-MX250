// NVRMLegacy: runs the NullMoth Vulkan/Metal stack on GeForce cards that the open NVIDIA kernel driver does not
// support (Kepler, Maxwell, Pascal), on top of NVIDIA's own Resource Manager from the 387.10.10.10.40.140 web driver.
//
// NVDAResmanWeb.kext exports the RM API to other kexts (NvRmAlloc, NvRmControl, NvRmMapMemory, ...). Each export is a
// thin wrapper that fills the classic NVOS parameter block and calls the RM dispatcher with the same function numbers
// the Linux escapes use, so the requests our userland driver already sends map onto them one to one.
//
// This kext gives userland the same connection contract as NVRM.kext (selectors 0-3 and 6, escape payloads,
// clientMemoryForType for mappings), so the userland driver needs no second transport.
//
// Security: the RM trusts every pointer a kernel caller hands it. Userland pointers therefore never reach it:
//   - controls and object classes are allow-listed, and only pointer-free parameter blocks pass through;
//   - the few requests that carry pointers (V1 list controls, host memory import) are rebuilt here with kernel buffers;
//   - each connection may only use RM clients it created itself;
//   - CPU mappings are made into the caller's task here and torn down here (redirected, then unmapped) before the
//     RM mapping or the memory object behind them is released, so no user mapping outlives its pages.

#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IORegistryEntry.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <IOKit/IOSubMemoryDescriptor.h>
#include <IOKit/pci/IOPCIDevice.h>
#include <libkern/OSAtomic.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSData.h>
#include <sys/proc.h>
#include <sys/kauth.h>
#include <pexpert/pexpert.h>
#include "nvrml_policy.h"

extern "C" {
#include "nvtypes.h"
#include "nvos.h"
#include "nvstatus.h"
#include "nv_escape.h"
#include "nv-ioctl.h"
#include "nv-unix-nvos-params-wrappers.h"
#include "class/cl0000.h"
#include "class/cl0080.h"
#include "class/cl2080.h"
#include "class/cl2080_notification.h"
#include "class/cl0071.h"
#include "alloc/alloc_channel.h"
#include "ctrl/ctrl0000/ctrl0000gpu.h"
#include "ctrl/ctrl0080/ctrl0080gpu.h"
#include "ctrl/ctrl0080/ctrl0080gr.h"
#include "ctrl/ctrl2080/ctrl2080fb.h"
#include "ctrl/ctrl2080/ctrl2080gpu.h"
#include "ctrl/ctrl2080/ctrl2080gr.h"
#include "ctrl/ctrl2080/ctrl2080mc.h"
#include "ctrl/ctrl2080/ctrl2080perf.h"
#include "ctrl/ctrl2080/ctrl2080tmr.h"
#include "ctrl/ctrl0080/ctrl0080fifo.h"
#include "ctrl/ctrl906f.h"
#include "ctrl/ctrla06f.h"
#include "ctrl/ctrlc36f.h"

// The exports of com.nvidia.web.NVDAResmanWeb (387.10.10.10.40.140). Argument order read from each wrapper's
// prologue, where it stores its arguments into the NVOS block it passes to the dispatcher.
NvU32 NvRmAllocRoot(NvU32 *phClient);
NvU32 NvRmAlloc(NvU32 hClient, NvU32 hParent, NvU32 hObject, NvU32 hClass, void *pAllocParms);
NvU32 NvRmAllocMemory64(NvU32 hClient, NvU32 hParent, NvU32 hMemory, NvU32 hClass, NvU32 flags,
                        void **ppAddress, NvU64 *pLimit);
// Legacy NVOS39 wrapper (NVDAResmanWeb 0x65814): (hObjectParent, hObjectNew, hClass, flags, hMemory, offset, limit).
// Same call shape NVIDIA's own OBJSCHEDMGR uses in NVDAResmanWeb to create the pushbuffer context DMA.
NvU32 NvRmAllocContextDma2(NvU32 hObjectParent, NvU32 hObjectNew, NvU32 hClass, NvU32 flags, NvU32 hMemory,
                           NvU64 offset, NvU64 limit);
NvU32 NvRmFree(NvU32 hClient, NvU32 hParent, NvU32 hObject);
NvU32 NvRmControl(NvU32 hClient, NvU32 hObject, NvU32 cmd, void *pParams, NvU32 paramsSize);
NvU32 NvRmMapMemory(NvU32 hClient, NvU32 hDevice, NvU32 hMemory, NvU64 offset, NvU64 length,
                    void **ppLinearAddress, NvU32 flags);
NvU32 NvRmUnmapMemory(NvU32 hClient, NvU32 hDevice, NvU32 hMemory, void *pLinearAddress, NvU32 flags);
NvU32 NvRmMapMemoryDma(NvU32 hClient, NvU32 hDevice, NvU32 hDma, NvU32 hMemory, NvU64 offset, NvU64 length,
                       NvU32 flags, NvU64 *pDmaOffset);
NvU32 NvRmUnmapMemoryDma(NvU32 hClient, NvU32 hDevice, NvU32 hDma, NvU32 hMemory, NvU32 flags, NvU64 dmaOffset);
NvU32 NvRmDupObject(NvU32 hClient, NvU32 hParent, NvU32 hObjectDest, NvU32 hClientSrc, NvU32 hObjectSrc,
                    NvU32 flags);
NvU32 NvRmIsInitialized(void);

extern struct pmap *kernel_pmap;
ppnum_t pmap_find_phys(struct pmap *map, addr64_t va);
}

#define LOG(fmt, ...) IOLog("NVRMLegacy: " fmt "\n", ##__VA_ARGS__)

static_assert(DRF_SHIFTMASK(NVOS04_FLAGS_PRIVILEGED_CHANNEL) == kNvrmlChanPrivileged, "nvrml_policy.h flag bit");
static_assert(DRF_SHIFTMASK(NVOS04_FLAGS_CHANNEL_DENY_PHYSICAL_MODE_CE) == kNvrmlChanDenyPhysCE, "nvrml_policy.h flag bit");
// boot-arg nvrmlchan: channels for accounts other than root and the window server (nvrml_channel_admit). Read once at start.
static uint32_t gChanValve = 0;

// Connection types, as the userland driver opens them: 0 = control node, 1 = device node.
enum { kTypeCtl = 0, kTypeDev = 1 };
// test163 (s4): the service-wide map and host-import tables grow on demand from small initial capacities
// (kMapInit / kHostInit) up to their hard caps (kMaxMaps / kMaxHostMem), like the per-connection object table and
// the fVirts/fDmas tables. The old fixed 4096-map / 1024-host-import arrays were shared by every process and left
// only ~7x headroom over the constant desktop baseline (mapCount ~440 with the window server and services running);
// growth costs kernel memory only when actually used and keeps the per-request scan small for ordinary processes.
// Ordinary users keep their 3/4 share quota of the hard cap, system accounts may hold all of it. Refusals and
// high-water crossings are observable: mapCap/hostMemCap/mapLimitHits/hostMemLimitHits/mapGrowFails/
// hostMemGrowFails ioreg keys, plus one-shot LOG alerts at 75% and 90% of the hard cap.
enum { kMaxClients = 16, kMaxMaps = 16384, kMapInit = 1024, kMaxRanges = 64, kMaxHostMem = 4096, kHostInit = 256,
       kMaxObjs = 65536, kObjInit = 1024, kMaxVirt = 65536, kVirtInit = 256, kMaxDmas = 65536, kDmaInit = 256 };
// The connection, mapping and import tables are shared by every process. Without a reserve one ordinary process could
// fill each of them and leave the window server unable to open a connection or map anything. Callers with uid >= 500
// may use at most three quarters of each table, and one such process at most kConnsPerPid connections; system
// accounts (root, _windowserver) may use all of it. The same split NVRM.kext's client table uses.
// 512 connection slots: an ordinary app keeps ~3 connections (channels/mappings pool), so the old 64 slots left only
// 48 user slots = 16 apps and Chrome/Geekbench Helpers were refused once the desktop's services had filled them.
enum { kConnSlots = 512, kConnsPerPid = 64 };
static inline bool userShareFull(unsigned used, unsigned total) { return used >= total - total / 4; }

class NVRMLegacy;

// One host-memory import: user pages wired and mapped into the kernel for the RM, released on free or close.
struct HostMem { NvU32 hClient, hMemory; IOMemoryDescriptor *md; IOMemoryMap *map; };
// One CPU mapping the RM made: the user sees only `cookie`.
struct MapRec { NvU64 cookie; NvU32 hClient, hDevice, hMemory; void *kva; NvU64 len;
                IOMemoryDescriptor *md; IOMemoryMap *umap; bool synth; };

// Kernel-only ABI shared with NVAccel's PerformanceStatistics publisher: bytes currently allocated in RM memory
// objects (0x003e system / 0x0040 local), for the GPU memory meter in iStat Menus.
struct NvrmlLegacyStats { unsigned int version; unsigned int util; unsigned long long memUsed; unsigned long long memTotal; };
static volatile SInt64 gNvrmlMemUsedBytes = 0;
static volatile SInt32 gNvrmlGpuUtilPct = 0;
static volatile UInt64 gNvrmlGpuUtilTime = 0;
static inline bool nvrmlStatsMemClass(NvU32 cls) { return cls == 0x003e || cls == 0x0040; }
extern "C" uint64_t mach_absolute_time(void);
extern "C" void absolutetime_to_nanoseconds(uint64_t abstime, uint64_t *result);

class NVRMLegacyClient : public IOUserClient {
    OSDeclareDefaultStructors(NVRMLegacyClient)
public:
    bool initWithTask(task_t owningTask, void *securityID, UInt32 type, OSDictionary *properties) override;
    bool start(IOService *provider) override;
    IOReturn clientClose(void) override;
    void free(void) override;
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args, IOExternalMethodDispatch *dispatch,
                            OSObject *target, void *reference) override;
    IOReturn clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory) override;

    static IOReturn sGo(OSObject *, void *, IOExternalMethodArguments *);
    static IOReturn sEsc(OSObject *, void *, IOExternalMethodArguments *);
    static IOReturn sGetFd(OSObject *, void *, IOExternalMethodArguments *);
    static IOReturn sBindFd(OSObject *, void *, IOExternalMethodArguments *);
    static IOReturn sReportStats(OSObject *, void *, IOExternalMethodArguments *);
    static IOReturn sSetNvdecProbe(OSObject *, void *, IOExternalMethodArguments *);
    static IOReturn sUnsupported(OSObject *, void *, IOExternalMethodArguments *);
    // Development probe (test43): opt-in, one pid at a time, for the 387 RM's BSP/NVDEC engine. The RM's class
    // DB drops class 0xc2b0 because the BSP engine preinit reports it unsupported, so the probe adds the class to
    // this pid's classlist, emulates the Turing usermode doorbell object and Volta work-submit token controls,
    // and lets the NVDEC object allocation reach the RM to measure what the 387 RM accepts. Off otherwise.
    bool probeOn() const;
    bool probeConn(NvU32 hClient) const;
    // NVAccel (the Metal accelerator) creates connections through nvNewAccelClient and attaches them to one of its own
    // carrier services, so the owner is set by the creator rather than taken from the provider.
    void setOwner(NVRMLegacy *o) { fOwner = o; }

    task_t fTask = nullptr;
    int fPid = 0;
    bool fSystem = false;        // uid < 500 when the connection was opened (root, _windowserver)
    uint32_t fUid = ~0u;         // the opener's uid, for the channel policy (nvrml_policy.h)
    int fBound = -1;
    // Pending mapping for this connection's IOConnectMapMemory64(memoryType 0): RM_MAP_MEMORY on a control
    // connection names a companion connection by fd (w->fd); that connection's clientMemoryForType(0) hands out
    // these pages. Retained here until IOKit takes it (or the connection closes). Protected by fOwner->fLock.
    IOMemoryDescriptor *fMapDesc = nullptr;
    void setPendingMap(IOMemoryDescriptor *md);
    UInt32 fType = kTypeCtl;
    // NV_ESC_REGISTER_FD on a device-node connection names the control connection whose RM clients it may act for
    // (NVIDIA's RM resolves a device file's client through its registered control file). Cleared when either
    // connection closes or is rebound; protected by fOwner->fLock.
    NVRMLegacyClient *fCtlPeer = nullptr;
    NVRMLegacyClient *ownerConn(NvU32 hRoot);
    NVRMLegacy *fOwner = nullptr;
    IOLock *fLock = nullptr;
    volatile UInt32 fClosed = 0;

    // RM clients this connection created; nothing else may be named in its requests.
    NvU32 fClients[kMaxClients] = {};
    // Class of every object this connection allocated successfully. A free stays narrow (only that object's own
    // mappings) when the handle is positively known to be a leaf class; anything else - client, device, subdevice,
    // or a handle not in this table - tears down all of the client's mappings first (fail safe).
    // Dynamically grown (1024 -> 2048 -> ... -> kMaxObjs) and kept compact, so small connections do not reserve
    // megabytes and every scan stops at fObjCount rather than walking a huge fixed array.
    struct Obj { NvU32 hClient, h, parent, cls; NvU64 bytes; };
    Obj *fObjs = nullptr;
    NvU32 fObjCap = 0, fObjCount = 0, fObjHighWater = 0;
    void notifyObjStats(NvU32 cap, NvU32 connHigh, SInt64 delta, bool force = false);
    void notifyObjGrowFail();
    void notifyObjConn(int delta);
    bool growObjs(NvU32 need) {
        if (need <= fObjCap) return true;
        if (need > (NvU32)kMaxObjs) return false;
        NvU32 nc = fObjCap ? fObjCap : (NvU32)kObjInit;
        while (nc < need && nc < (NvU32)kMaxObjs) nc *= 2;
        if (nc > (NvU32)kMaxObjs) nc = (NvU32)kMaxObjs;
        if (nc < need) return false;
        Obj *n = (Obj *)IOMallocZero((vm_size_t)nc * sizeof(Obj));
        if (!n) {
            static int nlog; if (nlog++ < 8) LOG("pid %d object table grow %u -> %u failed", fPid, fObjCap, nc);
            notifyObjGrowFail();
            return false;
        }
        if (fObjs) {
            if (fObjCount) bcopy(fObjs, n, (size_t)fObjCount * sizeof(Obj));
            IOFree(fObjs, (vm_size_t)fObjCap * sizeof(Obj));
        }
        fObjs = n; fObjCap = nc;
        notifyObjStats(fObjCap, fObjHighWater, 0, false);
        return true;
    }
    bool hasRoom() { return fObjCount < fObjCap || growObjs(fObjCount + 1); }
    static void releaseObjBytes(const Obj &o) {
        if (o.bytes) OSAddAtomic64(-(SInt64)o.bytes, &gNvrmlMemUsedBytes);
    }
    // A handle number recorded again (the RM reused it) replaces the old record.
    bool recordObj(NvU32 c, NvU32 h, NvU32 parent, NvU32 cls, NvU64 bytes = 0) {
        if (!nvrmlStatsMemClass(cls)) bytes = 0;
        for (NvU32 i = 0; i < fObjCount; i++) {
            Obj &o = fObjs[i];
            if (o.hClient == c && o.h == h) {
                if (o.bytes != bytes) OSAddAtomic64((SInt64)bytes - (SInt64)o.bytes, &gNvrmlMemUsedBytes);
                o = Obj{ c, h, parent, cls, bytes }; return true;
            }
        }
        if (!growObjs(fObjCount + 1)) return false;
        if (bytes) OSAddAtomic64((SInt64)bytes, &gNvrmlMemUsedBytes);
        const bool wasEmpty = fObjCount == 0;
        fObjs[fObjCount++] = Obj{ c, h, parent, cls, bytes };
        if (fObjCount > fObjHighWater) fObjHighWater = fObjCount;
        if (wasEmpty) notifyObjConn(+1);
        notifyObjStats(fObjCap, fObjHighWater, 1, false);
        return true;
    }
    // Drops h and every record that descends from it (h == 0: the whole client), so no stale child record can
    // later make a free of a reused handle number look narrow. Compacts the table afterwards.
    void dropObjs(NvU32 c, NvU32 h) {
        const bool hadAny = fObjCount != 0;
        if (!h) {
            NvU32 w = 0, removed = 0;
            for (NvU32 i = 0; i < fObjCount; i++) {
                const Obj &o = fObjs[i];
                if (o.hClient == c) { releaseObjBytes(o); removed++; continue; }
                if (w != i) fObjs[w] = o;
                w++;
            }
            fObjCount = w;
            if (removed) notifyObjStats(fObjCap, fObjHighWater, -(SInt64)removed, false);
            if (hadAny && fObjCount == 0) notifyObjConn(-1);
            return;
        }
        // Handles already scheduled for removal: stack for the common small case, heap only when large.
        NvU32 stackGone[64];
        const NvU32 maxGone = fObjCount + 1;
        NvU32 *gone = maxGone <= 64 ? stackGone : (NvU32 *)IOMalloc((vm_size_t)maxGone * sizeof(NvU32));
        if (!gone) {
            static int nlog; if (nlog++ < 8) LOG("dropObjs pid %d: no memory for %u handles, forgetting client %u", fPid, maxGone, c);
            dropObjs(c, 0);   // fail safe: forget the client
            return;
        }
        NvU32 n = 0; gone[n++] = h;
        for (bool more = true; more; ) {
            more = false;
            for (NvU32 i = 0; i < fObjCount; i++) {
                Obj &o = fObjs[i];
                if (!o.h || o.hClient != c) continue;
                bool hit = o.h == h;
                for (NvU32 j = 0; !hit && j < n; j++) hit = o.parent == gone[j];
                if (!hit) continue;
                if (o.h != h && n < maxGone) gone[n++] = o.h;
                releaseObjBytes(o);
                o = Obj{}; more = true;
            }
        }
        if (gone != stackGone) IOFree(gone, (vm_size_t)maxGone * sizeof(NvU32));
        NvU32 w = 0, removed = 0;
        for (NvU32 i = 0; i < fObjCount; i++) {
            if (!fObjs[i].h) { removed++; continue; }
            if (w != i) fObjs[w] = fObjs[i];
            w++;
        }
        fObjCount = w;
        if (removed) notifyObjStats(fObjCap, fObjHighWater, -(SInt64)removed, false);
        if (hadAny && fObjCount == 0) notifyObjConn(-1);
    }
    // Narrow only when exactly one record matches and it is not a device or subdevice.
    bool isLeaf(NvU32 c, NvU32 h) const {
        int hits = 0; bool container = false;
        for (NvU32 i = 0; i < fObjCount; i++) {
            const Obj &o = fObjs[i];
            if (o.hClient == c && o.h == h) { hits++; container |= o.cls == 0x0080 || o.cls == 0x2080; }
        }
        return hits == 1 && !container;
    }

    bool ownsClient(NvU32 h) const { if (!h) return false; for (NvU32 c : fClients) if (c == h) return true; return false; }
    bool addClient(NvU32 h) { for (NvU32 &c : fClients) if (!c) { c = h; return true; } return false; }
    void dropClient(NvU32 h) { for (NvU32 &c : fClients) if (c == h) c = 0; }
    // The 387 RM's kernel-API NvRmAlloc takes hObjectNew as an INPUT (the caller picks the handle); its wrapper
    // returns only the status and never writes an allocated handle back. Userland (NVK) leaves hObjectNew 0 for
    // "generate one", so pick a per-client unique nonzero handle here and hand it back in p->hObjectNew.
    NvU32 fNextHandle = 0x10000001u;
    bool genHandle(NvU32 c, NvU32 *out) {
        for (int tries = 0; tries < 65536; tries++) {
            NvU32 h = fNextHandle++;
            if (h < 0x10000001u) { fNextHandle = 0x10000001u; h = fNextHandle++; }
            if (h == 0 || h == c) continue;
            bool used = false;
            for (NvU32 i = 0; i < fObjCount; i++) {
                const Obj &o = fObjs[i];
                if (o.hClient == c && o.h == h) { used = true; break; }
            }
            if (!used) { *out = h; return true; }
        }
        return false;
    }
    // 387 RM compatibility: NVK's legacy path targets the 610 RM's "device default VA space" (hVASpace = 0 on
    // both NV50_MEMORY_VIRTUAL allocations and the channel). The 387 RM's channel allocation instead requires an
    // explicit VA space handle (hVASpace) or a legacy VA-space context DMA in hObjectBuffer; with both zero it
    // fails with NV_ERR_OBJECT_NOT_FOUND (0x57). Keep one FERMI_VASPACE_A (class 0x90f1) per device and supply its
    // handle to both the VA reservations and the channel parameters.
    struct DevVA { NvU32 hClient, hDevice, hVA; } fDevVA[16] = {};
    NvU32 findVA(NvU32 c, NvU32 dev) const {
        for (const DevVA &e : fDevVA) if (e.hVA && e.hClient == c && e.hDevice == dev) return e.hVA;
        return 0;
    }
    void setVA(NvU32 c, NvU32 dev, NvU32 va) {
        for (DevVA &e : fDevVA) if (e.hClient == c && e.hDevice == dev) { e.hVA = va; return; }
        for (DevVA &e : fDevVA) if (!e.hVA) { e = DevVA{ c, dev, va }; return; }
    }
    void clearVA(NvU32 c, NvU32 onlyDevice) {
        for (DevVA &e : fDevVA) if (e.hClient == c && (!onlyDevice || e.hDevice == onlyDevice)) e = DevVA{};
    }
    // Walks the recorded parent chain until the device (class 0x0080) that owns object h.
    NvU32 deviceOf(NvU32 c, NvU32 h) const {
        for (int depth = 0; depth < 16 && h; depth++) {
            NvU32 par = 0, cls = 0; bool ok = false;
            for (NvU32 i = 0; i < fObjCount; i++) {
                const Obj &o = fObjs[i];
                if (o.hClient == c && o.h == h) { par = o.parent; cls = o.cls; ok = true; break; }
            }
            if (!ok) return 0;
            if (cls == 0x0080) return h;
            h = par;
        }
        return 0;
    }
    void ensureVASpace(NvU32 hRoot, NvU32 hDev);
    bool objIsClass(NvU32 c, NvU32 h, NvU32 cls) const {
        for (NvU32 i = 0; i < fObjCount; i++) {
            const Obj &o = fObjs[i];
            if (o.hClient == c && o.h == h) return o.cls == cls;
        }
        return false;
    }
    // Most recently allocated child of hParent whose class is cls (0 if none).
    NvU32 findChildClass(NvU32 c, NvU32 hParent, NvU32 cls) const {
        NvU32 found = 0;
        for (NvU32 i = 0; i < fObjCount; i++) {
            const Obj &o = fObjs[i];
            if (o.hClient == c && o.parent == hParent && o.cls == cls) found = o.h;
        }
        return found;
    }
    // The 387 RM only implements GR information on a subdevice (NV2080 interface); NVK asks on the device.
    NvU32 findSubdevice(NvU32 c, NvU32 h) const {
        for (NvU32 i = 0; i < fObjCount; i++) {
            const Obj &o = fObjs[i];
            if (o.hClient != c) continue;
            if (o.h == h && o.cls == 0x2080) return h;
            if (o.parent == h && o.cls == 0x2080) return o.h;
        }
        return 0;
    }
    IOReturn esc(uint32_t cmd, void *data, uint32_t size);
    NV_STATUS control(NVOS54_PARAMETERS *p, void *userParams);
    NV_STATUS alloc(NVOS21_PARAMETERS *p);
    NV_STATUS allocMemory(nv_ioctl_nvos02_parameters_with_fd *p);
    NV_STATUS mapMemory(nv_ioctl_nvos33_parameters_with_fd *p);
    NV_STATUS unmapMemory(NVOS34_PARAMETERS *p);
    void releaseHostMem(NvU32 hClient, NvU32 hMemory);
    void releaseMaps(NvU32 hClient, NvU32 hMemory);
};

class NVRMLegacy : public IOService {
    OSDeclareDefaultStructors(NVRMLegacy)
public:
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;
    IOReturn newUserClient(task_t owningTask, void *securityID, UInt32 type, OSDictionary *properties,
                           IOUserClient **handler) override;
    IOReturn callPlatformFunction(const OSSymbol *fn, bool wait, void *p1, void *p2, void *p3, void *p4) override;
    // Runtime diagnostics readable with `ioreg -c NVRMLegacy -l` (IOLog output can be lost before log collection).
    void setNum(const char *key, unsigned long long v) {
        OSNumber *n = OSNumber::withNumber(v, 64);
        if (n) { setProperty(key, n); n->release(); }
    }
    // Copy the 387 RM's in-memory nvlog ring into an IORegistry property after a failed allocation. The RM's
    // NV_RMNvLog override keeps records of every NV_PRINTF (failed checks, error messages); its own dump helper
    // prints them as base64 to the kernel log (often lost), so read the same buffers directly. Offsets are from the
    // installed NVDAResmanWeb (387.10.10.10.40.140, sha256 44c9b457...); the image slide is derived from the
    // exported NvRmIsInitialized symbol (offsets relative to it stay constant under the slide).
    void dumpRmNvlog() {
        enum : uintptr_t { kSymNvRmIsInitialized = 0x81c, kHdrOff = 0x61f270, kTblOff = 0x61ea60 };
        const uintptr_t sym = (uintptr_t)(void *)&NvRmIsInitialized;
        const uintptr_t base = sym - kSymNvRmIsInitialized;
        const uint8_t *hdr = (const uint8_t *)(base + kHdrOff);
        if (!sym || !base || hdr[0] != 0x0b || hdr[1] != 0 || hdr[2] != 0 || hdr[3] != 0) {
            setNum("nvlogErr", 1);
            setNum("nvlogSym", (unsigned long long)sym);
            return;
        }
        const size_t cap = 96 * 1024;
        uint8_t *buf = (uint8_t *)IOMalloc(cap);
        if (!buf) { setNum("nvlogErr", 2); return; }
        bcopy(hdr, buf, 352);
        size_t n = 352;
        const uintptr_t *tbl = (const uintptr_t *)(base + kTblOff);
        unsigned nb = 0;
        for (int i = 0; i < 256; i++) {
            const uint8_t *p = (const uint8_t *)tbl[i];
            if (!p) continue;
            const NvU32 sz = *(const NvU32 *)(p + 8);
            if (!sz || sz > 0x8000 || n + (size_t)sz + 32 > cap) continue;
            bcopy(p, buf + n, (size_t)sz + 32);
            n += (size_t)sz + 32;
            nb++;
        }
        OSData *d = OSData::withBytes(buf, (unsigned)n);
        if (d) { setProperty("nvlogData", d); d->release(); }
        IOFree(buf, cap);
        setNum("nvlogLen", (unsigned long long)n);
        setNum("nvlogBufs", nb);
        setNum("nvlogSym", (unsigned long long)sym);
    }
    // 387 channel buffer resolution: kchannelConstruct looks up hObjectBuffer in the client's resource map (a
    // ContextDma or a memory object's DMA mapping) and requires the pushbuffer it describes to be a real DMA
    // mapping at gpFifoOffset. NVK's 610 path leaves hObjectBuffer 0, so remember every 0x50a0 VA reservation
    // (handle, returned GPU VA range) and every NVOS46 hDma->hMemory binding so the channel can be given a
    // suitable 387 object. Both tables grow on demand (256 -> 512 -> ... -> kMaxVirt/kMaxDmas) and stay compact:
    // the old fixed 4096-slot arrays silently evicted the oldest record once a client held more live entries, and
    // every lookup/insert scanned all 4096 slots. A failed growth is counted (virtGrowFails/dmaGrowFails) and
    // logged instead of overwriting a live record.
    struct VirtEnt { NvU32 c, h, dev; NvU64 off, lim, size; };
    VirtEnt *fVirts = nullptr;
    NvU32 fVirtCap = 0, fVirtCount = 0, fVirtHighWater = 0, fVirtGrowFails = 0;
    struct DmaEnt { NvU32 c, hDma, hMemory; NvU64 off, len; };
    DmaEnt *fDmas = nullptr;
    NvU32 fDmaCap = 0, fDmaCount = 0, fDmaHighWater = 0, fDmaGrowFails = 0;
    // Service-wide map / host-import occupancy high-water marks, published with the table diagnostics below.
    NvU32 fMapUsed = 0, fMapHighWater = 0, fHostUsed = 0, fHostHighWater = 0;
    NvU32 fMapCap = 0, fHostCap = 0, fMapLimitHits = 0, fHostLimitHits = 0, fMapGrowFails = 0, fHostGrowFails = 0;
    NvU32 fMapAlertStage = 0, fHostAlertStage = 0;   // 0 none, 1 logged 75%, 2 logged 90%
    // Last published values, so diagnostics never pay an OSNumber allocation per operation.
    NvU32 fPubVirtCap = 0, fPubVirtCount = 0, fPubVirtHigh = 0, fPubVirtFail = 0;
    NvU32 fPubDmaCap = 0, fPubDmaCount = 0, fPubDmaHigh = 0, fPubDmaFail = 0;
    NvU32 fPubMapUsed = 0, fPubMapHigh = 0, fPubHostUsed = 0, fPubHostHigh = 0;
    NvU32 fPubMapCap = 0, fPubHostCap = 0, fPubMapLimit = 0, fPubHostLimit = 0, fPubMapGrowFail = 0, fPubHostGrowFail = 0;
    NvU32 fPubObjFail = 0;
    void pubStep(const char *key, NvU32 cur, NvU32 &last, bool force) {
        if (!force && cur < last + 64 && last < cur + 64) return;
        if (cur == last && !force) return;
        setNum(key, cur); last = cur;
    }
    void publishTables(bool force = false) {
        if (force || fVirtCap != fPubVirtCap) { setNum("virtCap", fVirtCap); fPubVirtCap = fVirtCap; }
        if (force || fVirtGrowFails != fPubVirtFail) { setNum("virtGrowFails", fVirtGrowFails); fPubVirtFail = fVirtGrowFails; }
        pubStep("virtCount", fVirtCount, fPubVirtCount, force);
        pubStep("virtHighWater", fVirtHighWater, fPubVirtHigh, force);
        if (force || fDmaCap != fPubDmaCap) { setNum("dmaCap", fDmaCap); fPubDmaCap = fDmaCap; }
        if (force || fDmaGrowFails != fPubDmaFail) { setNum("dmaGrowFails", fDmaGrowFails); fPubDmaFail = fDmaGrowFails; }
        // Per-connection object-table growth failures are recorded on the service (same counter as virt/dma):
        // publish it from boot too, so ioreg always carries objGrowFails=0 instead of omitting the key until
        // the first (never expected) failure.
        if (force || fObjGrowFails != fPubObjFail) { setNum("objGrowFails", fObjGrowFails); fPubObjFail = fObjGrowFails; }
        pubStep("dmaCount", fDmaCount, fPubDmaCount, force);
        pubStep("dmaHighWater", fDmaHighWater, fPubDmaHigh, force);
        pubStep("mapCount", fMapUsed, fPubMapUsed, force);
        pubStep("mapHighWater", fMapHighWater, fPubMapHigh, force);
        pubStep("hostMemCount", fHostUsed, fPubHostUsed, force);
        pubStep("hostMemHighWater", fHostHighWater, fPubHostHigh, force);
        if (force || fMapCap != fPubMapCap) { setNum("mapCap", fMapCap); fPubMapCap = fMapCap; }
        if (force || fHostCap != fPubHostCap) { setNum("hostMemCap", fHostCap); fPubHostCap = fHostCap; }
        if (force || fMapLimitHits != fPubMapLimit) { setNum("mapLimitHits", fMapLimitHits); fPubMapLimit = fMapLimitHits; }
        if (force || fHostLimitHits != fPubHostLimit) { setNum("hostMemLimitHits", fHostLimitHits); fPubHostLimit = fHostLimitHits; }
        if (force || fMapGrowFails != fPubMapGrowFail) { setNum("mapGrowFails", fMapGrowFails); fPubMapGrowFail = fMapGrowFails; }
        if (force || fHostGrowFails != fPubHostGrowFail) { setNum("hostMemGrowFails", fHostGrowFails); fPubHostGrowFail = fHostGrowFails; }
    }
    // test163: grow the service-wide map / host-import tables on demand (initial kMapInit / kHostInit, doubling up
    // to the hard caps) and find a free slot. Called with fLock held.
    bool growMaps(NvU32 need) {
        if (need <= fMapCap) return true;
        if (need > (NvU32)kMaxMaps) return false;
        NvU32 nc = fMapCap ? fMapCap : (NvU32)kMapInit;
        while (nc < need && nc < (NvU32)kMaxMaps) nc *= 2;
        if (nc > (NvU32)kMaxMaps) nc = (NvU32)kMaxMaps;
        if (nc < need) return false;
        MapRec *n = (MapRec *)IOMallocZero((vm_size_t)nc * sizeof(MapRec));
        if (!n) { fMapGrowFails++; publishTables(); return false; }
        if (fMaps) {
            if (fMapCap) bcopy(fMaps, n, (size_t)fMapCap * sizeof(MapRec));
            IOFree(fMaps, (vm_size_t)fMapCap * sizeof(MapRec));
        }
        fMaps = n; fMapCap = nc;
        publishTables();
        return true;
    }
    bool growHosts(NvU32 need) {
        if (need <= fHostCap) return true;
        if (need > (NvU32)kMaxHostMem) return false;
        NvU32 nc = fHostCap ? fHostCap : (NvU32)kHostInit;
        while (nc < need && nc < (NvU32)kMaxHostMem) nc *= 2;
        if (nc > (NvU32)kMaxHostMem) nc = (NvU32)kMaxHostMem;
        if (nc < need) return false;
        HostMem *n = (HostMem *)IOMallocZero((vm_size_t)nc * sizeof(HostMem));
        if (!n) { fHostGrowFails++; publishTables(); return false; }
        if (fHost) {
            if (fHostCap) bcopy(fHost, n, (size_t)fHostCap * sizeof(HostMem));
            IOFree(fHost, (vm_size_t)fHostCap * sizeof(HostMem));
        }
        fHost = n; fHostCap = nc;
        publishTables();
        return true;
    }
    MapRec *reserveMapSlot(NvU32 *usedOut) {
        for (;;) {
            NvU32 used = 0; MapRec *slot = nullptr;
            for (NvU32 i = 0; i < fMapCap; i++) {
                MapRec &m = fMaps[i];
                if (m.cookie) used++; else if (!slot) slot = &m;
            }
            fMapUsed = used;   // resync the published occupancy with the table
            if (usedOut) *usedOut = used;
            if (slot) return slot;
            if (fMapCap < (NvU32)kMaxMaps && growMaps(fMapCap + 1)) continue;
            return nullptr;
        }
    }
    HostMem *reserveHostSlot(NvU32 *usedOut) {
        for (;;) {
            NvU32 used = 0; HostMem *slot = nullptr;
            for (NvU32 i = 0; i < fHostCap; i++) {
                HostMem &h = fHost[i];
                if (h.md) used++; else if (!slot) slot = &h;
            }
            fHostUsed = used;   // resync the published occupancy with the table
            if (usedOut) *usedOut = used;
            if (slot) return slot;
            if (fHostCap < (NvU32)kMaxHostMem && growHosts(fHostCap + 1)) continue;
            return nullptr;
        }
    }
    void noteHighWater(bool map, NvU32 high) {
        const unsigned total = map ? (unsigned)kMaxMaps : (unsigned)kMaxHostMem;
        unsigned &stage = map ? fMapAlertStage : fHostAlertStage;
        static const unsigned pct[2] = { 75, 90 };
        while (stage < 2 && (uint64_t)high * 100u >= (uint64_t)total * pct[stage]) {
            LOG("%s table high-water alert: %u of %u in use (%u%%; ordinary-user quota %u, system accounts %u) - service limit ahead",
                map ? "map" : "host-memory", high, total, pct[stage], (unsigned)(total - total / 4), total);
            stage++;
        }
    }
    void noteLimitHit(bool map, NvU32 used) {
        const unsigned total = map ? (unsigned)kMaxMaps : (unsigned)kMaxHostMem;
        NvU32 &hits = map ? fMapLimitHits : fHostLimitHits;
        hits++;
        publishTables();
        static unsigned saidMap, saidHost;
        unsigned &said = map ? saidMap : saidHost;
        if (said < 4 || (hits & 1023u) == 0) {
            said++;
            LOG("%s table limit hit: %u of %u in use (refusals %u) - ordinary users hold 3/4, system accounts all",
                map ? "map" : "host-memory", used, total, hits);
        }
    }
    bool growVirts(NvU32 need) {
        if (need <= fVirtCap) return true;
        if (need > (NvU32)kMaxVirt) return false;
        NvU32 nc = fVirtCap ? fVirtCap : (NvU32)kVirtInit;
        while (nc < need && nc < (NvU32)kMaxVirt) nc *= 2;
        if (nc > (NvU32)kMaxVirt) nc = (NvU32)kMaxVirt;
        if (nc < need) return false;
        VirtEnt *n = (VirtEnt *)IOMallocZero((vm_size_t)nc * sizeof(VirtEnt));
        if (!n) { fVirtGrowFails++; publishTables(); return false; }
        if (fVirtCount) bcopy(fVirts, n, (size_t)fVirtCount * sizeof(VirtEnt));
        if (fVirts) IOFree(fVirts, (vm_size_t)fVirtCap * sizeof(VirtEnt));
        fVirts = n; fVirtCap = nc;
        publishTables();
        return true;
    }
    bool recordVirt(NvU32 c, NvU32 h, NvU32 dev, NvU64 off, NvU64 lim, NvU64 size) {
        for (NvU32 i = 0; i < fVirtCount; i++) {
            VirtEnt &v = fVirts[i];
            if (v.h && v.c == c && v.h == h) { v = VirtEnt{ c, h, dev, off, lim, size }; publishTables(); return true; }
        }
        if (!growVirts(fVirtCount + 1)) {
            static int nlog; if (nlog++ < 8) LOG("recordVirt: no room for VA 0x%08x (%u entries, %u grow fails)", h, fVirtCount, fVirtGrowFails);
            return false;
        }
        fVirts[fVirtCount++] = VirtEnt{ c, h, dev, off, lim, size };
        if (fVirtCount > fVirtHighWater) fVirtHighWater = fVirtCount;
        publishTables();
        return true;
    }
    bool findVirt(NvU32 c, NvU64 va, VirtEnt *out) const {
        VirtEnt best = {};
        // Newest entry first: NVK re-creates its VA layout after a failed context, and a leftover entry from the
        // previous attempt has the same offsets. Free drops them (dropVirt/clearVirtDma), this is belt and braces.
        for (NvU32 i = fVirtCount; i-- > 0; ) {
            const VirtEnt &v = fVirts[i];
            if (!v.h || v.c != c) continue;
            if (v.off == va) { *out = v; return true; }   // exact base match (NVK's channel gpFifoOffset)
            const NvU64 end = v.off + (v.size ? v.size : (v.lim ? v.lim : 0));
            if (va >= v.off && va < end && !best.h) best = v;
        }
        if (best.h) { *out = best; return true; }
        for (NvU32 i = fVirtCount; i-- > 0; ) {
            const VirtEnt &v = fVirts[i];
            if (v.h && v.c == c) { *out = v; return true; }   // fallback: most recent VA object
        }
        return false;
    }
    void dropVirt(NvU32 c, NvU32 h) {
        NvU32 w = 0; bool any = false;
        for (NvU32 i = 0; i < fVirtCount; i++) {
            const VirtEnt &v = fVirts[i];
            if (v.h && v.c == c && v.h == h) { any = true; continue; }
            if (w != i) fVirts[w] = v;
            w++;
        }
        if (any) { fVirtCount = w; publishTables(); }
    }
    bool growDmas(NvU32 need) {
        if (need <= fDmaCap) return true;
        if (need > (NvU32)kMaxDmas) return false;
        NvU32 nc = fDmaCap ? fDmaCap : (NvU32)kDmaInit;
        while (nc < need && nc < (NvU32)kMaxDmas) nc *= 2;
        if (nc > (NvU32)kMaxDmas) nc = (NvU32)kMaxDmas;
        if (nc < need) return false;
        DmaEnt *n = (DmaEnt *)IOMallocZero((vm_size_t)nc * sizeof(DmaEnt));
        if (!n) { fDmaGrowFails++; publishTables(); return false; }
        if (fDmaCount) bcopy(fDmas, n, (size_t)fDmaCount * sizeof(DmaEnt));
        if (fDmas) IOFree(fDmas, (vm_size_t)fDmaCap * sizeof(DmaEnt));
        fDmas = n; fDmaCap = nc;
        publishTables();
        return true;
    }
    bool recordDma(NvU32 c, NvU32 hDma, NvU32 hMemory, NvU64 off, NvU64 len) {
        for (NvU32 i = 0; i < fDmaCount; i++) {
            DmaEnt &d = fDmas[i];
            if (d.c == c && d.hDma == hDma && d.hMemory == hMemory) { d = DmaEnt{ c, hDma, hMemory, off, len }; publishTables(); return true; }
        }
        if (!growDmas(fDmaCount + 1)) {
            static int nlog; if (nlog++ < 8) LOG("recordDma: no room for DMA 0x%08x -> memory 0x%08x (%u entries, %u grow fails)", hDma, hMemory, fDmaCount, fDmaGrowFails);
            return false;
        }
        fDmas[fDmaCount++] = DmaEnt{ c, hDma, hMemory, off, len };
        if (fDmaCount > fDmaHighWater) fDmaHighWater = fDmaCount;
        publishTables();
        return true;
    }
    NvU32 findDmaMem(NvU32 c, NvU32 hDma, NvU64 *off, NvU64 *len) const {
        NvU32 mem = 0;
        for (NvU32 i = 0; i < fDmaCount; i++) {
            const DmaEnt &d = fDmas[i];
            if (d.c == c && d.hDma == hDma && d.hMemory) { mem = d.hMemory; if (off) *off = d.off; if (len) *len = d.len; }
        }
        return mem;
    }
    void dropDma(NvU32 c, NvU32 h) {
        NvU32 w = 0; bool any = false;
        for (NvU32 i = 0; i < fDmaCount; i++) {
            const DmaEnt &d = fDmas[i];
            if (d.c == c && (d.hDma == h || d.hMemory == h)) { any = true; continue; }
            if (w != i) fDmas[w] = d;
            w++;
        }
        if (any) { fDmaCount = w; publishTables(); }
    }
    void clearVirtDma(NvU32 c) {
        NvU32 w = 0; bool anyV = false;
        for (NvU32 i = 0; i < fVirtCount; i++) {
            const VirtEnt &v = fVirts[i];
            if (v.c == c) { anyV = true; continue; }
            if (w != i) fVirts[w] = v;
            w++;
        }
        if (anyV) fVirtCount = w;
        w = 0; bool anyD = false;
        for (NvU32 i = 0; i < fDmaCount; i++) {
            const DmaEnt &d = fDmas[i];
            if (d.c == c) { anyD = true; continue; }
            if (w != i) fDmas[w] = d;
            w++;
        }
        if (anyD) fDmaCount = w;
        if (anyV || anyD) publishTables();
    }
    void noteMapDelta(SInt32 d) {
        if (d > 0) { fMapUsed += (NvU32)d; if (fMapUsed > fMapHighWater) { fMapHighWater = fMapUsed; noteHighWater(true, fMapHighWater); } }
        else { const NvU32 n = (NvU32)(-d); fMapUsed = fMapUsed >= n ? fMapUsed - n : 0; }
        publishTables();
    }
    void noteHostDelta(SInt32 d) {
        if (d > 0) { fHostUsed += (NvU32)d; if (fHostUsed > fHostHighWater) { fHostHighWater = fHostUsed; noteHighWater(false, fHostHighWater); } }
        else { const NvU32 n = (NvU32)(-d); fHostUsed = fHostUsed >= n ? fHostUsed - n : 0; }
        publishTables();
    }
    // Aggregate object-table diagnostics for `ioreg -c NVRMLegacy -l`: live records across connections, largest
    // table capacity grown so far, and per-connection high-water mark. setNum throttled so allocations stay cheap.
    SInt64 fObjLive = 0;
    NvU32 fObjHigh = 0, fObjCapMax = 0, fObjPubLive = 0, fObjPubHigh = 0, fObjPubCap = 0, fObjGrowFails = 0;
    // Connections whose per-connection object table is currently non-empty. objCount is the system-wide sum over
    // every live connection (so it does not drop to 0 when one app closes while another still holds objects);
    // objConns makes that visible next to objCount.
    NvU32 fObjConns = 0;
    void noteObjConn(int d) {
        if (d > 0) fObjConns++;
        else if (fObjConns) fObjConns--;
        setNum("objConns", fObjConns);
    }
    void noteObjStats(NvU32 cap, NvU32 connHigh, SInt64 liveDelta, bool force = false) {
        fObjLive += liveDelta; if (fObjLive < 0) fObjLive = 0;
        if (cap > fObjCapMax) fObjCapMax = cap;
        if (connHigh > fObjHigh) fObjHigh = connHigh;
        bool pub = force;
        if (fObjCapMax != fObjPubCap) pub = true;
        if (fObjLive == 0 && fObjPubLive != 0) pub = true;
        if (connHigh >= fObjPubHigh + 256) pub = true;
        const SInt64 d = fObjLive - (SInt64)fObjPubLive;
        if (d >= 256 || d <= -256) pub = true;
        if (pub) {
            setNum("objCount", (unsigned long long)fObjLive);
            setNum("objCap", fObjCapMax);
            setNum("objHighWater", fObjHigh);
            setNum("objConns", fObjConns);
            fObjPubLive = (NvU32)fObjLive; fObjPubHigh = fObjHigh; fObjPubCap = fObjCapMax;
        }
    }
    void noteObjGrowFail() { fObjGrowFails++; publishTables(); }
    // test43 NVDEC probe: process id whose RM connection sees the opt-in BSP/NVDEC hooks (<0 = off).
    volatile int fNvdecProbePid = -1;
    // test46: RM client handle of the probe connection that allocated the synthetic 0xc461 usermode object
    // (nvd264); only that connection updates the nvdec* diagnostics, so NVK's own client of the same process
    // cannot overwrite them.
    volatile NvU32 fNvdecRoot = 0;
    // Host-pointer import (NVOS02 OS descriptor through a registered device-node connection): completed imports,
    // bytes pinned, and successful control/device pairings. Diagnostics for ioreg.
    // fHostRoImports/fHostRoBytes: imports whose caller range is read-only (VM_PROT_READ: QuartzCore's
    // newTiledTextureWithBytesNoCopy image sources). IOKit directions are from the device's side: kIODirectionOut
    // is memory output to the device (the GPU reads, VM_PROT_READ); kIODirectionIn is device input into memory
    // (VM_PROT_WRITE), so an InOut or In descriptor cannot be prepared over read-only pages. A direct Out wire
    // counts in fHostRoImports; if even that fails, a kernel snapshot of the (immutable) pages is imported and
    // counted in fHostRoCopies instead. fHostRoInOutErr/fHostRoOutErr keep the prepare() return codes.
    unsigned long long fHostImports = 0, fHostBytes = 0, fHostRoImports = 0, fHostRoBytes = 0, fHostRoCopies = 0;
    unsigned long long fHostRoInOutErr = 0, fHostRoOutErr = 0, fHostRoRmErr = 0, fFdPeers = 0;
    // test46: publish an "NV_<name>" registry override on IODeviceTree:/options. The 387 RM's
    // osReadRegistryDword/osReadRegistryBinary check that node before their own registry (the same path that carries
    // NV_RMNvLog). NVRMLegacy starts as soon as NVDAStartupWeb sets NvRmIsInitialized, about 5 s before
    // NVDAResmanWeb runs the RM GPU init, so the override is visible to the HAL's bspConstruct/bspStatePreInit.
    void setRmOverride(const char *name, const char *value)
    {
        OSPtr<IORegistryEntry> opts = IORegistryEntry::fromPath("IODeviceTree:/options");
        if (!opts) { setNum("rmOverrideErr", 1); LOG("RM override %s: options node not found", name); return; }
        char key[48];
        unsigned i = 0;
        for (const char *p = "NV_"; *p && i + 1 < sizeof key; p++) key[i++] = *p;
        for (const char *p = name; *p && i + 1 < sizeof key; p++) key[i++] = *p;
        key[i] = 0;
        unsigned len = 0;
        while (value[len]) len++;
        len++;   // override parser reads the property bytes as a C string
        OSData *d = OSData::withBytes(value, len);
        const bool ok = d && opts->setProperty(key, d);
        if (d) d->release();
        if (ok) setNum("bspLoadOverride", 1); else setNum("rmOverrideErr", 2);
        LOG("RM override %s = %s -> %s", key, value, ok ? "set" : "FAILED");
    }
    IOPCIDevice *fPci = nullptr;
    IOLock *fLock = nullptr;
    NVRMLegacyClient *fConns[kConnSlots] = {};
    // test163: heap tables grown on demand (see kMaxMaps/kMapInit); allocated in start(), freed in stop().
    MapRec *fMaps = nullptr;
    HostMem *fHost = nullptr;
    // The companion connection named by an NVOS33-with-fd map (the NVRM clientMemoryForType contract).
    NVRMLegacyClient *clientForFd(int fd) const {
        if (fd < 0) return nullptr;
        for (NVRMLegacyClient *s : fConns) if (s && s->fBound == fd) return s;
        return nullptr;
    }
};

OSDefineMetaClassAndStructors(NVRMLegacy, IOService)
OSDefineMetaClassAndStructors(NVRMLegacyClient, IOUserClient)

bool NVRMLegacyClient::probeOn() const { return fOwner && fOwner->fNvdecProbePid == fPid; }

// Which connection's client table (and object table) owns hRoot: this one, or the control connection registered on
// this device-node connection by NV_ESC_REGISTER_FD (same task only; the caller holds fOwner->fLock).
NVRMLegacyClient *NVRMLegacyClient::ownerConn(NvU32 hRoot)
{
    if (ownsClient(hRoot)) return this;
    NVRMLegacyClient *p = fCtlPeer;
    if (!p || !fOwner || p->fTask != fTask || !p->ownsClient(hRoot)) return nullptr;
    for (NVRMLegacyClient *s : fOwner->fConns) if (s == p) return p;   // a peer that closed or was rebound is ignored
    return nullptr;
}

// The probe connection itself (the one that allocated the synthetic 0xc461 usermode object): nvd264's RM client
// handle. Keeps the nvdec* diagnostics from being overwritten by NVK's client in the same process.
bool NVRMLegacyClient::probeConn(NvU32 hClient) const
{
    return fOwner && hClient && fOwner->fNvdecRoot == hClient && fOwner->fNvdecProbePid == fPid;
}

void NVRMLegacyClient::notifyObjStats(NvU32 cap, NvU32 connHigh, SInt64 delta, bool force)
{
    if (fOwner) fOwner->noteObjStats(cap, connHigh, delta, force);
}

void NVRMLegacyClient::notifyObjGrowFail()
{
    if (fOwner) fOwner->noteObjGrowFail();
}

void NVRMLegacyClient::notifyObjConn(int delta)
{
    if (fOwner) fOwner->noteObjConn(delta);
}

// ---------------------------------------------------------------------------------------------------------------
// Service

bool NVRMLegacy::start(IOService *provider)
{
    if (!IOService::start(provider)) return false;
    fPci = OSDynamicCast(IOPCIDevice, provider);
    if (!fPci) return false;
    // The RM brings the GPU up from NVDAStartupWeb's probe; wait for it (bounded) rather than racing it.
    for (int i = 0; i < 600 && !NvRmIsInitialized(); i++) IOSleep(100);
    if (!NvRmIsInitialized()) { LOG("NVIDIA's RM did not come up in 60 s; not starting"); return false; }
    fLock = IOLockAlloc();
    if (!fLock) return false;
    if (!PE_parse_boot_argn("nvrmlchan", &gChanValve, sizeof gChanValve)) gChanValve = 0;
    if (gChanValve) LOG("nvrmlchan=%u: GPU channels for every account (%s)", gChanValve,
                        gChanValve == 1 ? "physical-mode copies denied" : "the RM's own channel privilege");
    // test46: with RmDisableBspLoad=1 the GP100HAL BSP (NVDEC) engine preinit returns NV_OK instead of failing the
    // engine presence check, so class 0xc2b0 and engine NVDEC0 stay in the 387 RM's class/engine DB and the
    // nvd264 channel bind to engineType 0x13 can succeed. Published before NVDAResmanWeb's GPU init runs.
    setRmOverride("RmDisableBspLoad", "1");
    setName("NVRMLegacy");
    registerService();
    growMaps(1);           // allocate the initial map / host-import tables (kMapInit / kHostInit)
    growHosts(1);
    publishTables(true);   // publish zeroed table diagnostics from boot (ioreg -c NVRMLegacy -l)
    setNum("hostRoImports", 0);
    setNum("hostRoBytes", 0);
    setNum("hostRoCopies", 0);
    setNum("hostRoInOutErr", 0);
    setNum("hostRoOutErr", 0);
    setNum("hostRoRmErr", 0);
    noteObjStats(0, 0, 0, true);
    // NVAccel waits for this before it starts on the card (the same handshake NVRM.kext gives it).
    fPci->setProperty("nvrm-claimed", kOSBooleanTrue);
    LOG("ready on %04x:%04x", fPci->configRead16(kIOPCIConfigVendorID), fPci->configRead16(kIOPCIConfigDeviceID));
    return true;
}

void NVRMLegacy::stop(IOService *provider)
{
    if (fVirts) { IOFree(fVirts, (vm_size_t)fVirtCap * sizeof(VirtEnt)); fVirts = nullptr; fVirtCap = fVirtCount = 0; }
    if (fDmas) { IOFree(fDmas, (vm_size_t)fDmaCap * sizeof(DmaEnt)); fDmas = nullptr; fDmaCap = fDmaCount = 0; }
    if (fMaps) { IOFree(fMaps, (vm_size_t)fMapCap * sizeof(MapRec)); fMaps = nullptr; fMapCap = 0; }
    if (fHost) { IOFree(fHost, (vm_size_t)fHostCap * sizeof(HostMem)); fHost = nullptr; fHostCap = 0; }
    if (fLock) { IOLockFree(fLock); fLock = nullptr; }
    IOService::stop(provider);
}

IOReturn NVRMLegacy::newUserClient(task_t owningTask, void *securityID, UInt32 type, OSDictionary *properties,
                                   IOUserClient **handler)
{
    if (type != kTypeCtl && type != kTypeDev) return kIOReturnBadArgument;
    // nvrml_policy.h: no connection for ordinary accounts (mapping, allocation and control requests are passed to the
    // RM with kernel privilege and are not filtered per request yet)
    const uint32_t uid = kauth_getuid();
    if (!nvrml_client_admit(uid, gChanValve)) {
        static int logged; if (logged < 4) { logged++; LOG("connection refused for uid %u (boot-arg nvrmlchan not set)", uid); }
        return kIOReturnNotPermitted;
    }
    NVRMLegacyClient *c = OSTypeAlloc(NVRMLegacyClient);
    if (!c) return kIOReturnNoMemory;
    if (!c->initWithTask(owningTask, securityID, type, properties) || !c->attach(this) || !c->start(this)) {
        c->detach(this); c->release(); return kIOReturnError;
    }
    *handler = c;
    return kIOReturnSuccess;
}

// NVAccel's requests. nvNewAccelClient vends the same connection newUserClient does; NVAccel attaches it to a carrier.
// The GPU-VA and surface-sharing calls NVRM.kext also serves are not offered.
IOReturn NVRMLegacy::callPlatformFunction(const OSSymbol *fn, bool wait, void *p1, void *p2, void *p3, void *p4)
{
    if (fn && fn->isEqualTo("NVRMLegacyStats")) {
        NvrmlLegacyStats *s = (NvrmlLegacyStats *)p1;
        if (!s) return kIOReturnBadArgument;
        s->version = 1;
        s->util = 0;
        const UInt64 t = gNvrmlGpuUtilTime;
        if (t) {
            const UInt64 now = mach_absolute_time();
            uint64_t ageNs = 0;
            if (now >= t) absolutetime_to_nanoseconds(now - t, &ageNs);
            if (ageNs <= 2000000000ULL) s->util = (unsigned int)gNvrmlGpuUtilPct;
        }
        s->memUsed = (unsigned long long)OSAddAtomic64(0, &gNvrmlMemUsedBytes);
        s->memTotal = 2ULL << 30;
        return kIOReturnSuccess;
    }
    if (fn && fn->isEqualTo("nvNewAccelClient")) {
        IOUserClient **out = (IOUserClient **)p3;
        const UInt32 type = (UInt32)(uintptr_t)p2;
        if (!out || !p1 || (type != kTypeCtl && type != kTypeDev)) return kIOReturnBadArgument;
        *out = nullptr;
        NVRMLegacyClient *c = OSTypeAlloc(NVRMLegacyClient);
        if (!c) return kIOReturnNoMemory;
        c->setOwner(this);
        if (!c->initWithTask((task_t)p1, nullptr, type, nullptr)) { c->release(); return kIOReturnNoResources; }
        *out = c;
        return kIOReturnSuccess;
    }
    // Anything else (nvGpuVaAlloc/Map/Free, nvSurfShareRm, nvSurfPageoff, ...) gets IOService's answer: unsupported.
    return IOService::callPlatformFunction(fn, wait, p1, p2, p3, p4);
}

// ---------------------------------------------------------------------------------------------------------------
// Connection

bool NVRMLegacyClient::initWithTask(task_t owningTask, void *securityID, UInt32 type, OSDictionary *properties)
{
    if (!IOUserClient::initWithTask(owningTask, securityID, type, properties)) return false;
    fTask = owningTask; fType = type;
    fPid = proc_selfpid();
    fUid = kauth_getuid();
    fSystem = fUid < 500;
    fLock = IOLockAlloc();
    return fLock != nullptr;
}

bool NVRMLegacyClient::start(IOService *provider)
{
    if (!IOUserClient::start(provider)) return false;
    if (!fOwner) fOwner = OSDynamicCast(NVRMLegacy, provider);
    if (!fOwner) return false;
    IOLockLock(fOwner->fLock);
    bool placed = false;
    unsigned used = 0, mine = 0;
    for (NVRMLegacyClient *s : fOwner->fConns) if (s) { used++; if (s->fPid == fPid) mine++; }
    const bool overUser = !fSystem && (userShareFull(used, kConnSlots) || mine >= kConnsPerPid);
    if (!overUser)
        for (NVRMLegacyClient *&s : fOwner->fConns) if (!s) { s = this; placed = true; break; }
    IOLockUnlock(fOwner->fLock);
    if (overUser) LOG("connection refused for pid %d: %u of %u in use, %u held by it (rest kept for system accounts)",
                      fPid, used, (unsigned)kConnSlots, mine);
    else if (!placed) LOG("connection table full");
    return placed;
}

void NVRMLegacyClient::releaseHostMem(NvU32 hClient, NvU32 hMemory)
{
    for (NvU32 i = 0; i < fOwner->fHostCap; i++) {
        HostMem &h = fOwner->fHost[i];
        if (!h.md || h.hClient != hClient || (hMemory && h.hMemory != hMemory)) continue;
        if (h.map) h.map->release();
        h.md->complete(); h.md->release();
        h = HostMem{};
        fOwner->noteHostDelta(-1);
    }
}

// Tears down CPU mappings of one memory object (or of every object of a client when hMemory is 0): every user
// mapping of the pages is redirected away and unmapped first, then the RM's kernel mapping is released.
void NVRMLegacyClient::releaseMaps(NvU32 hClient, NvU32 hMemory)
{
    bool any = false;
    for (NvU32 i = 0; i < fOwner->fMapCap; i++) {
        MapRec &m = fOwner->fMaps[i];
        if (!m.cookie || m.hClient != hClient || (hMemory && m.hMemory != hMemory)) continue;
        if (!any) { any = true; LOG("releaseMaps pid %d client 0x%08x begin", fPid, hClient); }
        static int n; if (n++ < 128)
            LOG("releaseMaps hMem 0x%08x dma? md=%d umap=%d", m.hMemory, m.md ? 1 : 0, m.umap ? 1 : 0);
        if (m.synth) {
            if (m.umap) { m.umap->unmap(); m.umap->release(); }
            if (m.md) m.md->release();
            m = MapRec{};
            fOwner->noteMapDelta(-1);
            continue;
        }
        if (m.md) m.md->redirect(nullptr, true);
        if (m.umap) { m.umap->unmap(); m.umap->release(); }
        if (m.md) m.md->release();
        static int u; if (u++ < 128) LOG("releaseMaps hMem 0x%08x NvRmUnmapMemory", m.hMemory);
        NvRmUnmapMemory(m.hClient, m.hDevice, m.hMemory, m.kva, 0);
        m = MapRec{};
        fOwner->noteMapDelta(-1);
    }
    if (any) LOG("releaseMaps pid %d client 0x%08x end", fPid, hClient);
}

IOReturn NVRMLegacyClient::clientClose(void)
{
    LOG("close pid %d enter", fPid);
    if (OSCompareAndSwap(0, 1, &fClosed) && fOwner) {
        LOG("close pid %d locking owner", fPid);
        IOLockLock(fOwner->fLock);
        LOG("close pid %d owner lock held", fPid);
        // Drop every control/device pairing that names this connection, and this connection's own peer.
        for (NVRMLegacyClient *s : fOwner->fConns) if (s && s != this && s->fCtlPeer == this) s->fCtlPeer = nullptr;
        fCtlPeer = nullptr;
        if (fMapDesc) { IOMemoryDescriptor *pm = fMapDesc; fMapDesc = nullptr; pm->release(); }
        // Freeing an RM client frees every object under it; drop its CPU mappings and host imports first.
        for (NvU32 &h : fClients) {
            if (!h) continue;
            LOG("close pid %d client 0x%08x maps", fPid, h);
            releaseMaps(h, 0);
            LOG("close pid %d client 0x%08x hostmem", fPid, h);
            releaseHostMem(h, 0);
            // Tear down leaf resources explicitly, children before parents, so each free is logged and one
            // bad object cannot wedge the RM's own client destroy. The 387 client destroy hung when it met
            // the hollow class-0x0002 ContextDma that generic NvRmAlloc used to produce. Device and
            // subdevice stay for the RM's client teardown (which handled them cleanly before).
            struct FreeRec { NvU32 h, parent, cls; };
            unsigned nf = 0;
            for (NvU32 i = 0; i < fObjCount; i++) {
                const Obj &o = fObjs[i];
                if (o.hClient == h && o.h != h && o.cls != 0x0080 && o.cls != 0x2080) nf++;
            }
            FreeRec *list = nf ? (FreeRec *)IOMalloc(nf * sizeof(FreeRec)) : nullptr;
            if (nf && !list) nf = 0;
            unsigned li = 0;
            for (NvU32 i = 0; i < fObjCount; i++) {
                const Obj &o = fObjs[i];
                if (o.hClient == h && o.h != h && o.cls != 0x0080 && o.cls != 0x2080)
                    list[li++] = FreeRec{ o.h, o.parent, o.cls };
            }
            LOG("close pid %d client 0x%08x leaf objects %u", fPid, h, nf);
            for (bool progress = true; progress; ) {
                progress = false;
                for (unsigned i = nf; i-- > 0; ) {
                    if (!list[i].h) continue;
                    bool hasChild = false;
                    for (unsigned j = 0; j < nf; j++)
                        if (list[j].h && list[j].parent == list[i].h) { hasChild = true; break; }
                    if (hasChild) continue;
                    static int nlog; if (nlog < 256)
                        LOG("close free h=0x%08x parent=0x%08x cls=0x%04x", list[i].h, list[i].parent, list[i].cls);
                    nlog++;
                    const NV_STATUS fs = list[i].cls == 0xc461 ? NV_OK : (NV_STATUS)NvRmFree(h, list[i].parent, list[i].h);
                    if (fs != NV_OK)
                        LOG("close free h=0x%08x cls=0x%04x -> status 0x%x", list[i].h, list[i].cls, fs);
                    list[i].h = 0;
                    progress = true;
                }
            }
            if (list) IOFree(list, nf * sizeof(FreeRec));
            LOG("close pid %d client 0x%08x rmfree", fPid, h);
            NV_STATUS st = (NV_STATUS)NvRmFree(h, h, h);
            LOG("close pid %d client 0x%08x rmfree -> 0x%x", fPid, h, (unsigned)st);
            clearVA(h, 0);
            if (fOwner) fOwner->clearVirtDma(h);
            dropObjs(h, 0);
            h = 0;
        }
        if (fOwner) { fOwner->publishTables(true); fOwner->noteObjStats(fObjCap, fObjHighWater, 0, true); }
        for (NVRMLegacyClient *&s : fOwner->fConns) if (s == this) s = nullptr;
        LOG("close pid %d unlocking owner", fPid);
        IOLockUnlock(fOwner->fLock);
    }
    LOG("close pid %d terminate", fPid);
    terminate();
    LOG("close pid %d done", fPid);
    return kIOReturnSuccess;
}

void NVRMLegacyClient::free(void)
{
    LOG("free pid %d", fPid);
    if (fMapDesc) { IOMemoryDescriptor *pm = fMapDesc; fMapDesc = nullptr; pm->release(); }
    if (fObjs) { IOFree(fObjs, (vm_size_t)fObjCap * sizeof(Obj)); fObjs = nullptr; fObjCap = fObjCount = 0; }
    if (fLock) { IOLockFree(fLock); fLock = nullptr; }
    IOUserClient::free();
}

IOReturn NVRMLegacyClient::externalMethod(uint32_t selector, IOExternalMethodArguments *args,
                                          IOExternalMethodDispatch *dispatch, OSObject *target, void *reference)
{
    static const IOExternalMethodDispatch tbl[] = {
        { sGo, 1, 0, 0, 0 },
        { sEsc, 1, kIOUCVariableStructureSize, 0, kIOUCVariableStructureSize },
        { sGetFd, 0, 0, 1, 0 },
        { sBindFd, 1, 0, 0, 0 },
        { sUnsupported, 0, 0, 0, 0 },
        { sUnsupported, 0, 0, 0, 0 },
        // 6 = wait for an RM event. Not offered yet: the userland driver then polls its fences.
        { sUnsupported, 2, 0, 1, 0 },
        // 7/8 = hub-mapping capabilities/forget (not offered); 9 = NVK's measured GPU utilisation (0..100).
        { sUnsupported, 0, 0, 0, 0 },
        { sUnsupported, 0, 0, 0, 0 },
        { sReportStats, 1, 0, 0, 0 },
        // 10 = test43 NVDEC probe: scalarInput[0] = pid to probe (0 = off).
        { sSetNvdecProbe, 1, 0, 0, 0 },
    };
    if (selector >= sizeof tbl / sizeof tbl[0]) return kIOReturnBadArgument;
    IOExternalMethodDispatch d = tbl[selector];
    return IOUserClient::externalMethod(selector, args, &d, this, reference);
}

IOReturn NVRMLegacyClient::sUnsupported(OSObject *, void *, IOExternalMethodArguments *) { return kIOReturnUnsupported; }

IOReturn NVRMLegacyClient::sSetNvdecProbe(OSObject *target, void *, IOExternalMethodArguments *args)
{
    NVRMLegacyClient *me = OSDynamicCast(NVRMLegacyClient, target);
    if (!me || !me->fOwner || !args || args->scalarInputCount < 1) return kIOReturnBadArgument;
    // Local development probe: only root or the nvrmlchan development boot-arg may arm it.
    if (!(kauth_cred_issuser(kauth_cred_get()) || gChanValve)) return kIOReturnNotPrivileged;
    const int64_t pid = (int64_t)args->scalarInput[0];
    if (pid < 0 || pid > 0x7fffffff) return kIOReturnBadArgument;
    IOLockLock(me->fOwner->fLock);
    me->fOwner->fNvdecProbePid = pid ? (int)pid : -1;
    me->fOwner->fNvdecRoot = 0;
    // Clear the previous run's probe diagnostics so presence of a key always means this run set it.
    static const char *const kDiag[] = {
        "nvdecClassAdded", "nvdecClassPresent", "nvdecClassN", "nvdecUserd", "nvdecUserdMap", "nvdecMapErr",
        "nvdecPendMap", "nvdecVaStatus", "nvdecVaHandle", "nvdecCtxStatus", "nvdecCtxHMem", "nvdecCtxFlags",
        "nvdecMemStatus", "nvdecMemVA", "nvdecChanStatus", "nvdecChanWin", "nvdecChanHandle", "nvdecChanParent",
        "nvdecChanClass", "nvdecChanCtxShare", "nvdecChanVASpace", "nvdecChanEngine", "nvdecChanCandN",
        "nvdecChanVA", "nvdecChanMem", "nvdecChanGpOff", "nvdecCdV0", "nvdecCdV1", "nvdecBindEngine",
        "nvdecBindStatus", "nvdecBindObj", "nvdecSchedStatus", "nvdecSchedEnable", "nvdecSchedObj",
        "nvdecTokIdx", "nvdecTok", "nvdecObjStatus", "nvdecObjHandle", "nvdecObjParent", "nvdecFailCls",
        "nvdecFailSt", "nvdecRefusedCmd", "nvdecBindBypass", "nvdecSchedStatus", "nvdecSchedBypass",
    };
    for (const char *k : kDiag) me->fOwner->removeProperty(k);
    me->fOwner->setNum("nvdecProbePid", (unsigned long long)(pid ? pid : 0));
    IOLockUnlock(me->fOwner->fLock);
    LOG("nvdec probe: pid %d armed by pid %d uid %u", (int)pid, me->fPid, me->fUid);
    return kIOReturnSuccess;
}

IOReturn NVRMLegacyClient::sReportStats(OSObject *, void *, IOExternalMethodArguments *args)
{
    if (!args || args->scalarInputCount < 1) return kIOReturnBadArgument;
    int64_t pct = (int64_t)args->scalarInput[0];
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    gNvrmlGpuUtilPct = (SInt32)pct;
    gNvrmlGpuUtilTime = mach_absolute_time();
    return kIOReturnSuccess;
}
// The GPU is brought up by NVIDIA's own kexts; there is nothing to start by hand.
IOReturn NVRMLegacyClient::sGo(OSObject *, void *, IOExternalMethodArguments *) { return kIOReturnSuccess; }

IOReturn NVRMLegacyClient::sGetFd(OSObject *target, void *, IOExternalMethodArguments *args)
{
    NVRMLegacyClient *me = OSDynamicCast(NVRMLegacyClient, target);
    if (!me) return kIOReturnNotAttached;
    args->scalarOutput[0] = (uint64_t)(int64_t)me->fBound;
    return kIOReturnSuccess;
}

IOReturn NVRMLegacyClient::sBindFd(OSObject *target, void *, IOExternalMethodArguments *args)
{
    NVRMLegacyClient *me = OSDynamicCast(NVRMLegacyClient, target);
    if (!me) return kIOReturnNotAttached;
    const int64_t v = (int64_t)args->scalarInput[0];
    if (v > 0x7FFFFFFFLL || v < -0x80000000LL) return kIOReturnBadArgument;
    IOLockLock(me->fOwner->fLock);
    // A pooled connection keeps its old fBound until it is rebound (the userland pool only unbinds when a mapping
    // is live), and the fd number is reused; only the newest binding may own a positive fd.
    if (v >= 0)
        for (NVRMLegacyClient *s : me->fOwner->fConns)
            if (s && s != me && s->fBound == (int)v) s->fBound = -1;
    me->fBound = (int)v;
    // Rebinding a pooled connection starts a new file: earlier control/device pairings on it no longer apply.
    me->fCtlPeer = nullptr;
    for (NVRMLegacyClient *s : me->fOwner->fConns) if (s && s != me && s->fCtlPeer == me) s->fCtlPeer = nullptr;
    IOLockUnlock(me->fOwner->fLock);
    return kIOReturnSuccess;
}

IOReturn NVRMLegacyClient::sEsc(OSObject *target, void *, IOExternalMethodArguments *args)
{
    NVRMLegacyClient *me = OSDynamicCast(NVRMLegacyClient, target);
    if (!me || !me->fOwner) return kIOReturnNotAttached;
    uint32_t cmd = (uint32_t)args->scalarInput[0];
    uint32_t size = args->structureInputDescriptor ? (uint32_t)args->structureInputDescriptor->getLength()
                                                   : args->structureInputSize;
    if (size == 0 || size > 4096) return kIOReturnBadArgument;
    void *buf = IOMallocZero(size);
    if (!buf) return kIOReturnNoMemory;
    if (args->structureInputDescriptor) {
        if (args->structureInputDescriptor->prepare() != kIOReturnSuccess) { IOFree(buf, size); return kIOReturnVMError; }
        args->structureInputDescriptor->readBytes(0, buf, size);
        args->structureInputDescriptor->complete();
    } else bcopy(args->structureInput, buf, size);
    IOReturn r = me->esc(cmd, buf, size);
    if (args->structureOutputDescriptor) {
        if (args->structureOutputDescriptor->prepare() == kIOReturnSuccess) {
            args->structureOutputDescriptor->writeBytes(0, buf, size);
            args->structureOutputDescriptor->complete();
        }
    } else if (args->structureOutput && args->structureOutputSize >= size) {
        bcopy(buf, args->structureOutput, size);
        args->structureOutputSize = size;
    }
    IOFree(buf, size);
    return r;
}

// ---------------------------------------------------------------------------------------------------------------
// Controls

// Pointer-free controls passed through as they are. Every other control is answered NV_ERR_NOT_SUPPORTED, which the
// userland driver treats as "feature absent".
static bool passThroughControl(NvU32 cmd)
{
    switch (cmd) {
    case NV0080_CTRL_CMD_FIFO_GET_ENGINE_CONTEXT_PROPERTIES:
    case NV2080_CTRL_CMD_GPU_GET_ENGINE_PARTNERLIST:
    case NV2080_CTRL_CMD_GPU_GET_NAME_STRING:
    case NV2080_CTRL_CMD_GPU_GET_SHORT_NAME_STRING:
    case NV2080_CTRL_CMD_GR_CTXSW_PREEMPTION_BIND:
    case NV2080_CTRL_CMD_GR_CTXSW_ZCULL_BIND:
    case NV2080_CTRL_CMD_GR_SET_CTXSW_PREEMPTION_MODE:
    case NV2080_CTRL_CMD_MC_GET_ARCH_INFO:
    case NV2080_CTRL_CMD_PERF_BOOST:
    case NV2080_CTRL_CMD_TIMER_GET_TIME:
    case NV906F_CTRL_CMD_GET_MMU_FAULT_INFO:
    case NVA06F_CTRL_CMD_BIND:
    case NVA06F_CTRL_CMD_GPFIFO_SCHEDULE:
        return true;
    }
    return false;
}

// Largest parameter block a pass-through control may carry (the V2 list controls are the biggest, ~1 KB).
enum { kMaxCtrlParams = 4096 };

NV_STATUS NVRMLegacyClient::control(NVOS54_PARAMETERS *p, void *kparams)
{
    if (probeOn()) {
        // 387 Pascal has no Volta work-submit token (the host fetches GP_PUT from USERD itself), so the
        // token-index/token controls a Turing+ NVDEC client sends are answered locally.
        if (p->cmd == NVC36F_CTRL_CMD_GPFIFO_SET_WORK_SUBMIT_TOKEN_NOTIF_INDEX) {
            if (p->paramsSize != sizeof(NVC36F_CTRL_GPFIFO_SET_WORK_SUBMIT_TOKEN_NOTIF_INDEX_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
            if (fOwner) fOwner->setNum("nvdecTokIdx", 1);
            return NV_OK;
        }
        if (p->cmd == NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN) {
            if (p->paramsSize != sizeof(NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
            ((NVC36F_CTRL_CMD_GPFIFO_GET_WORK_SUBMIT_TOKEN_PARAMS *)kparams)->workSubmitToken = 1;
            if (fOwner) fOwner->setNum("nvdecTok", 1);
            return NV_OK;
        }
    }
    switch (p->cmd) {
    // The V2 list controls carry their lists inline; this RM only has the V1 forms, whose lists are pointers.
    // Rebuilt here with kernel buffers.
    case NV0080_CTRL_CMD_GPU_GET_CLASSLIST_V2: {
        if (p->paramsSize != sizeof(NV0080_CTRL_GPU_GET_CLASSLIST_V2_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
        auto *v2 = (NV0080_CTRL_GPU_GET_CLASSLIST_V2_PARAMS *)kparams;
        NV0080_CTRL_GPU_GET_CLASSLIST_PARAMS v1 = {};
        v1.numClasses = NV0080_CTRL_GPU_CLASSLIST_MAX_SIZE;
        v1.classList = NV_PTR_TO_NvP64(v2->classList);
        NV_STATUS st = NvRmControl(p->hClient, p->hObject, NV0080_CTRL_CMD_GPU_GET_CLASSLIST, &v1, sizeof v1);
        v2->numClasses = st == NV_OK ? NV_MIN(v1.numClasses, (NvU32)NV0080_CTRL_GPU_CLASSLIST_MAX_SIZE) : 0;
        if (st == NV_OK && probeOn()) {
            // The GP108 HAL table lists NVC2B0_VIDEO_DECODER (0xc2b0), but the 387 RM's class DB has dropped it
            // because the BSP engine preinit fails its presence check on this GPU. Offer it to the probe process
            // only, so the NVDEC allocation can be measured against the RM without changing any other client.
            bool have = false;
            for (NvU32 i = 0; i < v2->numClasses; i++) if (v2->classList[i] == 0xc2b0) { have = true; break; }
            if (!have && v2->numClasses < NV0080_CTRL_GPU_CLASSLIST_MAX_SIZE) {
                const NvU32 was = v2->numClasses;
                v2->classList[v2->numClasses++] = 0xc2b0;
                if (fOwner) { fOwner->setNum("nvdecClassAdded", 1); fOwner->setNum("nvdecClassN", v2->numClasses); }
                LOG("nvdec probe pid %d: classlist %u -> %u (+0xc2b0)", fPid, was, v2->numClasses);
            } else if (fOwner) {
                fOwner->setNum("nvdecClassPresent", have ? 1 : 0);
                fOwner->setNum("nvdecClassN", v2->numClasses);
            }
        }
        return st;
    }
    case NV0080_CTRL_CMD_GR_GET_INFO_V2: {
        if (p->paramsSize != sizeof(NV0080_CTRL_GR_GET_INFO_V2_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
        auto *v2 = (NV0080_CTRL_GR_GET_INFO_V2_PARAMS *)kparams;
        // The 387 RM's NV0080 GR_GET_INFO is the ancient 3-index Fermi control (only indexes 0-2); the full
        // index table lives in NV2080_CTRL_CMD_GR_GET_INFO (same 16-byte V1 params block) on the subdevice.
        // Its enum predates the modern header by three entries: old index 0..0x1d == modern index 3..0x20
        // (verified on GP108: old 9 -> SM_VERSION 0x601, old 0xa -> MAX_WARPS 64, old 0x1d -> SM/TPC 1).
        const NvU32 sub = findSubdevice(p->hClient, p->hObject);
        if (!sub) return NV_ERR_INVALID_OBJECT_HANDLE;
        const NvU32 n = NV_MIN(v2->grInfoListSize, (NvU32)NV0080_CTRL_GR_INFO_MAX_SIZE);
        NvU32 saved[NV0080_CTRL_GR_INFO_MAX_SIZE];
        for (NvU32 i = 0; i < n; i++) {
            saved[i] = v2->grInfoList[i].index;
            if (saved[i] >= 3 && saved[i] <= 0x20) v2->grInfoList[i].index = saved[i] - 3;
            else v2->grInfoList[i].index = 0xffffffffu;
        }
        NV0080_CTRL_GR_GET_INFO_PARAMS v1 = {};
        v1.grInfoListSize = n;
        v1.grInfoList = NV_PTR_TO_NvP64(v2->grInfoList);
        NV_STATUS st = NvRmControl(p->hClient, sub, NV2080_CTRL_CMD_GR_GET_INFO, &v1, sizeof v1);
        for (NvU32 i = 0; i < n; i++) v2->grInfoList[i].index = saved[i];
        return st;
    }
    case NV2080_CTRL_CMD_GPU_GET_NAME_STRING: {
        if (p->paramsSize != sizeof(NV2080_CTRL_GPU_GET_NAME_STRING_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
        auto *v2 = (NV2080_CTRL_GPU_GET_NAME_STRING_PARAMS *)kparams;
        // 387 RM predates the 68-byte (flags + ascii[64]) block: it expects flags + 128-byte name buffer (132 B).
        struct OldNameString { NvU32 flags; NvU8 name[128]; } old = {};
        old.flags = v2->gpuNameStringFlags;
        NV_STATUS st = NvRmControl(p->hClient, p->hObject, NV2080_CTRL_CMD_GPU_GET_NAME_STRING, &old, sizeof old);
        if (st == NV_OK) {
            bzero(&v2->gpuNameString, sizeof v2->gpuNameString);
            for (NvU32 i = 0; i < sizeof v2->gpuNameString.ascii && i < sizeof old.name; i++)
                v2->gpuNameString.ascii[i] = old.name[i];
        }
        return st;
    }
    case NV2080_CTRL_CMD_FB_GET_INFO_V2: {
        if (p->paramsSize != sizeof(NV2080_CTRL_FB_GET_INFO_V2_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
        auto *v2 = (NV2080_CTRL_FB_GET_INFO_V2_PARAMS *)kparams;
        NV2080_CTRL_FB_GET_INFO_PARAMS v1 = {};
        v1.fbInfoListSize = NV_MIN(v2->fbInfoListSize, (NvU32)NV2080_CTRL_FB_INFO_MAX_LIST_SIZE);
        v1.fbInfoList = NV_PTR_TO_NvP64(v2->fbInfoList);
        return NvRmControl(p->hClient, p->hObject, NV2080_CTRL_CMD_FB_GET_INFO, &v1, sizeof v1);
    }
    case NVA06F_CTRL_CMD_BIND: {
        // test104 safety guard: the 387 RM's NVA06F BIND handler must only see engine types the driver has
        // validated. test103's ad-hoc bindprobe sent arbitrary candidate values (old/unknown engine enum
        // numbers) directly to the RM and corrupted its heap (kernel panic in NvRmFree on clientClose:
        // kfree ... found in heap data.* @kalloc.c:2725). Keep the accepted set small and explicit:
        // GRAPHICS (0x1), COPY0/COPY1 (0x9/0xa), BSP/NVDEC0 (0x13, probe only) and MSENC/NVENC0 (0x1b, probe only).
        if (p->paramsSize != sizeof(NVA06F_CTRL_BIND_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
        const NvU32 et = ((const NVA06F_CTRL_BIND_PARAMS *)kparams)->engineType;
        switch (et) {
        case NV2080_ENGINE_TYPE_GRAPHICS:   // 0x1
        case NV2080_ENGINE_TYPE_COPY0:      // 0x9
        case NV2080_ENGINE_TYPE_COPY1:      // 0xa
        case NV2080_ENGINE_TYPE_BSP:        // 0x13 = NVDEC0 (NVDEC probe experiment)
        case NV2080_ENGINE_TYPE_MSENC:      // 0x1b = NVENC0 (NVENC probe experiment)
            break;
        default:
            if (fOwner && probeConn(p->hClient)) fOwner->setNum("nvdecBindRejected", (unsigned)et);
            { static int n; if (n++ < 16) LOG("control BIND rejected engineType 0x%x (pid %d): not in validated set {0x1,0x9,0xa,0x13,0x1b}; not passed to RM", (unsigned)et, fPid); }
            return NV_ERR_INVALID_ARGUMENT;
        }
        break;
    }
    case NVA06F_CTRL_CMD_GPFIFO_SCHEDULE: {
        // 610 sends {bEnable, bSkipSubmit, bSkipEnable} (3 bytes). The 387 RM's control table entry for
        // 0xa06f0103 (and 0xc06f0103) expects the original 1-byte struct {bEnable} and rejects any other
        // paramsSize with NV_ERR_INVALID_PARAM_STRUCT (0x3a).
        if (p->paramsSize < 1) return NV_ERR_INVALID_PARAM_STRUCT;
        NvU8 enable = ((const NvU8 *)kparams)[0] ? 1 : 0;
        NV_STATUS sts = NvRmControl(p->hClient, p->hObject, p->cmd, &enable, 1);
        if (fOwner && probeConn(p->hClient)) {
            fOwner->setNum("nvdecSchedStatus", (unsigned)(NvU32)sts);
            fOwner->setNum("nvdecSchedEnable", (unsigned)enable);
            fOwner->setNum("nvdecSchedObj", p->hObject);
        }
        if (sts != NV_OK) {
            static int n; if (n++ < 24) LOG("control cmd 0x%08x obj 0x%08x size %u -> status 0x%x",
                                            p->cmd, p->hObject, p->paramsSize, sts);
        }
        return sts;
    }
    case NV2080_CTRL_CMD_GR_SET_CTXSW_PREEMPTION_MODE: {
        // 610 sends the 32-byte block (flags, hChannel, gfxpPreemptMode, cilpPreemptMode, grRouteInfo);
        // the 387 RM's control table entry for 0x20801210 takes only the original 16-byte form without
        // grRouteInfo and answers NV_ERR_INVALID_PARAM_STRUCT (0x3a) to anything longer.
        if (p->paramsSize < 16) return NV_ERR_INVALID_PARAM_STRUCT;
        struct Nv38CtxswPreemptParams { NvU32 flags, hChannel, gfxpPreemptMode, cilpPreemptMode; } pm;
        bcopy(kparams, &pm, sizeof pm);
        NV_STATUS stp = NvRmControl(p->hClient, p->hObject, p->cmd, &pm, sizeof pm);
        if (stp == NV_OK) bcopy(&pm, kparams, sizeof pm);
        else {
            static int n; if (n++ < 24) LOG("control cmd 0x%08x obj 0x%08x size %u -> status 0x%x",
                                            p->cmd, p->hObject, p->paramsSize, stp);
        }
        return stp;
    }
    case NV0000_CTRL_CMD_GPU_GET_ID_INFO_V2: {
        if (p->paramsSize != sizeof(NV0000_CTRL_GPU_GET_ID_INFO_V2_PARAMS)) return NV_ERR_INVALID_PARAM_STRUCT;
        auto *v2 = (NV0000_CTRL_GPU_GET_ID_INFO_V2_PARAMS *)kparams;
        NV0000_CTRL_GPU_GET_ID_INFO_PARAMS v1 = {};
        v1.gpuId = v2->gpuId;
        v1.szName = NvP64_NULL;
        NV_STATUS st = NvRmControl(p->hClient, p->hObject, NV0000_CTRL_CMD_GPU_GET_ID_INFO, &v1, sizeof v1);
        if (st == NV_OK) {
            v2->gpuFlags = v1.gpuFlags; v2->deviceInstance = v1.deviceInstance;
            v2->subDeviceInstance = v1.subDeviceInstance; v2->sliStatus = v1.sliStatus;
            v2->boardId = v1.boardId; v2->gpuInstance = v1.gpuInstance; v2->numaId = v1.numaId;
        }
        return st;
    }
    }
    if (!passThroughControl(p->cmd)) {
        if (fOwner && probeConn(p->hClient)) fOwner->setNum("nvdecRefusedCmd", p->cmd);
        static int n; if (n++ < 24) LOG("control cmd 0x%08x obj 0x%08x pid %d uid %u refused: not allow-listed", p->cmd, p->hObject, fPid, fUid);
        return NV_ERR_NOT_SUPPORTED;
    }
    NV_STATUS stc = NvRmControl(p->hClient, p->hObject, p->cmd, kparams, p->paramsSize);
    if (fOwner && p->cmd == NVA06F_CTRL_CMD_BIND && probeConn(p->hClient)) {
        fOwner->setNum("nvdecBindEngine", p->paramsSize >= 4 ? *(const NvU32 *)kparams : 0xffffffffu);
        fOwner->setNum("nvdecBindStatus", (unsigned)(NvU32)stc);
        fOwner->setNum("nvdecBindObj", p->hObject);
        // test47 probe experiment: the 387 RM refuses binding a bare NVDEC channel (0x1f). Answer BIND locally so
        // nvd264 reaches the class 0xc2b0 allocation and we can see whether the RM still knows that class and
        // what the next blockers are. Only the opt-in probe connection and only when the real bind failed.
        if (stc != NV_OK && p->paramsSize >= 4 && *(const NvU32 *)kparams == 0x13) {
            fOwner->setNum("nvdecBindBypass", 1);
            LOG("nvdec probe pid %d: bind engineType 0x13 failed 0x%x; answered NV_OK locally", fPid, (unsigned)stc);
            stc = NV_OK;
        }
    }
    if (fOwner && p->cmd == NVA06F_CTRL_CMD_GPFIFO_SCHEDULE && probeConn(p->hClient)) {
        fOwner->setNum("nvdecSchedStatus", (unsigned)(NvU32)stc);
        if (stc != NV_OK) {
            fOwner->setNum("nvdecSchedBypass", 1);
            LOG("nvdec probe pid %d: schedule failed 0x%x; answered NV_OK locally", fPid, (unsigned)stc);
            stc = NV_OK;
        }
    }
    if (stc != NV_OK) {
        static int n; if (n++ < 24) LOG("control cmd 0x%08x obj 0x%08x size %u -> status 0x%x", p->cmd, p->hObject, p->paramsSize, stc);
    }
    return stc;
}

// ---------------------------------------------------------------------------------------------------------------
// Object allocation

// The 387 RM's NV_MEMORY_ALLOCATION_PARAMS is 112 bytes and does NOT share the 610 header's layout: the 387 RM
// carries one extra 4-byte field before `attr`, so attr/attr2/format/comprCovg/zcullCovg sit at 28/32/36/40/44
// instead of 24/28/32/36/40; rangeLo and every 8-byte field from there keep their offsets (48..108), and
// internalflags/tag/numaNode (112..127) do not exist. Measured on GP108 through the RM export: a 610-layout block
// is refused with NV_ERR_INVALID_ARGUMENT (0x1f); the same fields at the 387 offsets allocate.
struct Nv38MemParams {
    NvU32 owner, type, flags, width, height;
    NvS32 pitch;
    NvU32 reserved24;
    NvU32 attr, attr2, format, comprCovg, zcullCovg;
    NvU64 rangeLo, rangeHi;
    NvU64 size, alignment, offset, limit, address;
    NvU32 ctagOffset, hVASpace;
};
static_assert(sizeof(Nv38MemParams) == 112, "387 NV_MEMORY_ALLOCATION_PARAMS size");
static_assert(__builtin_offsetof(Nv38MemParams, attr) == 28, "387 attr offset");
static_assert(__builtin_offsetof(Nv38MemParams, format) == 36, "387 format offset");
static_assert(__builtin_offsetof(Nv38MemParams, size) == 64, "387 size offset");
static_assert(__builtin_offsetof(Nv38MemParams, hVASpace) == 108, "387 hVASpace offset");

// 387 NV_VASPACE_ALLOCATION_PARAMETERS is 48 bytes: index@0, flags@4, vaSize@8, vaStartInternal@0x10,
// vaLimitInternal@0x18, bigPageSize@0x20, vaBase@0x28 (the 610 layout without the trailing pasid at 48).
struct Nv38VaParams {
    NvU32 index, flags;
    NvU64 vaSize, vaStartInternal, vaLimitInternal;
    NvU32 bigPageSize, pad;
    NvU64 vaBase;
};
static_assert(sizeof(Nv38VaParams) == 48, "387 VASPACE allocation params size");

// 610 NV_CHANNEL_GROUP_ALLOCATION_PARAMETERS (20 B) vs the 387 KEPLER_CHANNEL_GROUP_A block (8 B):
// 387 reads {engineType@0, hVASpace@4}; 610 puts hObjectError@0, hObjectEccError@4, hVASpace@8, engineType@12.
// Without the translation the 387 RM sees engineType=hObjectError=0 and hVASpace=hObjectEccError=0.
struct Nv38TsgParams {
    NvU32 engineType;
    NvU32 hVASpace;
};
static_assert(sizeof(Nv38TsgParams) == 8, "387 KEPLER_CHANNEL_GROUP_A params size");

static void memParamsTo387(const NV_MEMORY_ALLOCATION_PARAMS *m, Nv38MemParams *o)
{
    bzero(o, sizeof *o);
    o->owner = m->owner; o->type = m->type; o->flags = m->flags;
    o->width = m->width; o->height = m->height; o->pitch = m->pitch;
    o->attr = m->attr; o->attr2 = m->attr2; o->format = m->format;
    o->comprCovg = m->comprCovg; o->zcullCovg = m->zcullCovg;
    o->rangeLo = m->rangeLo; o->rangeHi = m->rangeHi;
    o->size = m->size; o->alignment = m->alignment; o->offset = m->offset; o->limit = m->limit;
    o->address = 0;
    o->ctagOffset = m->ctagOffset; o->hVASpace = m->hVASpace;
}
static void memParamsFrom387(const Nv38MemParams *o, NV_MEMORY_ALLOCATION_PARAMS *m)
{
    m->width = o->width; m->height = o->height; m->pitch = o->pitch;
    m->attr = o->attr; m->attr2 = o->attr2; m->format = o->format;
    m->comprCovg = o->comprCovg; m->zcullCovg = o->zcullCovg;
    m->rangeLo = o->rangeLo; m->rangeHi = o->rangeHi;
    m->size = o->size; m->alignment = o->alignment; m->offset = o->offset; m->limit = o->limit;
    m->address = (NvP64)o->address;
    m->ctagOffset = o->ctagOffset; m->hVASpace = o->hVASpace;
}

// Classes a connection may allocate, with the largest parameter block it may pass (sizes from the 610 headers; this
// RM reads the leading fields, which keep their order across versions - checked for the channel block against
// NVIDIA's own GeForceWeb.kext). 0 = no parameters.
static int allocParamsSize(NvU32 cls)
{
    switch (cls) {
    case 0x0080: return 56;    // NV01_DEVICE_0
    case 0x2080: return 4;     // NV20_SUBDEVICE_0
    case 0x90f1: return 56;    // FERMI_VASPACE_A
    case 0x0002: return 32;    // NV01_CONTEXT_DMA
    case 0xa06c: return 20;    // KEPLER_CHANNEL_GROUP_A
    case 0x9067: return 12;    // FERMI_CONTEXT_SHARE_A (hVASpace@0, flags@4, subctxId@8)
    case 0xa06f: case 0xa16f: case 0xb06f: case 0xc06f: return 376;   // Kepler / Maxwell / Pascal GPFIFO channels
    case 0x0040: case 0x003e: case 0x50a0: return 128;  // local / system / virtual memory (NV_MEMORY_ALLOCATION_PARAMS)
    case 0xa0b5: case 0xb0b5: case 0xc0b5: case 0xc1b5: return 8;     // copy engines
    // engine objects with no parameters: 2D, M2MF, 3D and compute for Kepler..Pascal
    case 0x902d: case 0xa040: case 0xa140:
    case 0xa097: case 0xa197: case 0xb097: case 0xb197: case 0xc097: case 0xc197:
    case 0xa0c0: case 0xa1c0: case 0xb0c0: case 0xb1c0: case 0xc0c0: case 0xc1c0:
        return 0;
    }
    return -1;
}

NV_STATUS NVRMLegacyClient::alloc(NVOS21_PARAMETERS *p)
{
    if (p->hClass == NV01_ROOT_CLIENT || p->hClass == NV01_ROOT || p->hClass == NV01_ROOT_NON_PRIV) {
        NvU32 h = 0;
        NV_STATUS st = NvRmAllocRoot(&h);
        if (st != NV_OK) return st;
        if (!addClient(h)) { NvRmFree(h, h, h); return NV_ERR_INSUFFICIENT_RESOURCES; }
        p->hObjectNew = h;
        return NV_OK;
    }
    if (!ownsClient(p->hRoot)) return NV_ERR_INVALID_CLIENT;
    if (probeOn() && p->hClass == 0xc461) {
        // TURING_USERMODE_A: a 4 KB doorbell page on Volta+; Pascal drives GP_PUT through USERD and has no
        // doorbell. Give the probe client a synthetic handle and map a private zero page for it (mapMemory).
        if (NvP64_VALUE(p->pAllocParms) != NULL) return NV_ERR_INVALID_ARGUMENT;
        if (!hasRoom()) return NV_ERR_INSUFFICIENT_RESOURCES;
        if (p->hObjectNew == 0) {
            if (!genHandle(p->hRoot, &p->hObjectNew)) return NV_ERR_INSUFFICIENT_RESOURCES;
        }
        if (!recordObj(p->hRoot, p->hObjectNew, p->hObjectParent, 0xc461)) return NV_ERR_INSUFFICIENT_RESOURCES;
        if (fOwner) {
            // This is nvd264's RM client: from now on only this connection owns the nvdec* diagnostics.
            fOwner->fNvdecRoot = p->hRoot;
            fOwner->setNum("nvdecUserd", p->hObjectNew);
        }
        LOG("nvdec probe pid %d: synthetic usermode 0xc461 handle 0x%08x", fPid, p->hObjectNew);
        return NV_OK;
    }
    int sz = allocParamsSize(p->hClass);
    if (sz < 0 && probeOn() && p->hClass == 0xc2b0) sz = 12;   // NV_NVDEC_ALLOCATION_PARAMETERS (610: 12 B)
    if (sz < 0) {
        static int n; if (n++ < 24) LOG("alloc class 0x%04x pid %d uid %u refused: not allow-listed", p->hClass, fPid, fUid);
        return NV_ERR_NOT_SUPPORTED;
    }
    // A channel of this kernel-API client may be privileged in the RM (nvrml_policy.h): accounts other than root and
    // the window server are refused unless nvrmlchan is set. A channel always needs its parameter block.
    const bool channel = nvrml_is_channel_class(p->hClass);
    if (channel) {
        uint32_t probe = 0;
        if (!nvrml_channel_admit(fUid, gChanValve, &probe)) {
            LOG("channel refused for pid %d uid %u (boot-arg nvrmlchan not set)", fPid, fUid);
            return NV_ERR_INSUFFICIENT_PERMISSIONS;
        }
        if (NvP64_VALUE(p->pAllocParms) == NULL) return NV_ERR_INVALID_ARGUMENT;
    }
    // Room is checked before the RM call and the record is written only after it succeeds, so a failed or
    // duplicate allocation never touches the table.
    if (!hasRoom()) return NV_ERR_INSUFFICIENT_RESOURCES;
    // The 387 RM needs a caller-chosen nonzero handle (see genHandle above); only return it on success.
    const NvU32 requested = p->hObjectNew;
    if (requested == 0) {
        if (!genHandle(p->hRoot, &p->hObjectNew)) return NV_ERR_INSUFFICIENT_RESOURCES;
    }
    // A class-0x0002 ContextDma has no valid generic NvRmAlloc path in the 387 RM: the generic object is a
    // hollow shell whose ContextDma info pointer ([obj+0x368]) stays NULL, its NvRmFree returns
    // NV_ERR_INVALID_ARGUMENT (0x1f), and leaving one in a client wedges the RM's client destroy. Only the
    // legacy NVOS39 path (NvRmAllocContextDma2) allocates and attaches that info block.
    if (p->hClass == 0x0002 && (sz != 32 || NvP64_VALUE(p->pAllocParms) == NULL)) {
        p->hObjectNew = requested;
        return NV_ERR_INVALID_ARGUMENT;
    }
    if (sz == 0 || NvP64_VALUE(p->pAllocParms) == NULL) {
        NV_STATUS st0 = NvRmAlloc(p->hRoot, p->hObjectParent, p->hObjectNew, p->hClass, NULL);
        if (st0 == NV_OK) recordObj(p->hRoot, p->hObjectNew, p->hObjectParent, p->hClass);
        else {
            static int n; if (n++ < 24) LOG("alloc class 0x%04x parent 0x%08x handle 0x%08x -> status 0x%x", p->hClass, p->hObjectParent, p->hObjectNew, st0);
            p->hObjectNew = requested;
        }
        return st0;
    }
    void *k = IOMallocZero(sz);
    if (!k) { p->hObjectNew = requested; return NV_ERR_NO_MEMORY; }
    if (copyin((user_addr_t)NvP64_VALUE(p->pAllocParms), k, sz)) { IOFree(k, sz); p->hObjectNew = requested; return NV_ERR_INVALID_ARGUMENT; }
    // Fields that are addresses or kernel-only in these blocks are cleared, so nothing user-chosen is used as one.
    Nv38MemParams oldMem;
    Nv38TsgParams oldTsg = {};
    Nv38VaParams oldVa = {};
    void *rmParams = k;
    if (p->hClass == 0x0002) {
        // NVK asks with parent = device; the 387 legacy NVOS39 wrapper (NvRmAllocContextDma2) takes the client
        // as its first argument, resolves the real parent from hMemory's parent (the device the memory lives
        // under) and runs the only 387 allocator that constructs a usable ContextDma.
        const NV_CONTEXT_DMA_ALLOCATION_PARAMS *dp = (const NV_CONTEXT_DMA_ALLOCATION_PARAMS *)k;
        NvU32 ctxParent = p->hRoot;
        for (NvU32 i = 0; i < fObjCount; i++) {
            const Obj &o = fObjs[i];
            if (o.hClient == p->hRoot && o.h == dp->hMemory) { ctxParent = o.parent; break; }
        }
        const NV_STATUS st = (NV_STATUS)NvRmAllocContextDma2(p->hRoot, p->hObjectNew, 0x0002, dp->flags,
                                                             dp->hMemory, dp->offset, dp->limit);
        if (fOwner) {
            if (probeConn(p->hRoot)) {
                fOwner->setNum("nvdecCtxStatus", (unsigned)(NvU32)st);
                fOwner->setNum("nvdecCtxHMem", dp->hMemory);
                fOwner->setNum("nvdecCtxFlags", dp->flags);
            } else fOwner->setNum("ctxAllocStatus", (unsigned)(NvU32)st);
        }
        if (st == NV_OK) {
            recordObj(p->hRoot, p->hObjectNew, ctxParent, 0x0002);
            static int n; if (n++ < 8) LOG("ctxdma legacy alloc hMem 0x%08x flags 0x%08x -> handle 0x%08x parent 0x%08x",
                                            dp->hMemory, dp->flags, p->hObjectNew, ctxParent);
            copyout(k, (user_addr_t)NvP64_VALUE(p->pAllocParms), sz);
        } else {
            static int n; if (n++ < 24) LOG("alloc class 0x0002 parent 0x%08x handle 0x%08x hMem 0x%08x -> status 0x%x",
                                            p->hObjectParent, p->hObjectNew, dp->hMemory, st);
            if (fOwner) fOwner->dumpRmNvlog();
            p->hObjectNew = requested;
        }
        IOFree(k, sz);
        return st;
    }
    if (sz == 376) {   // channel: the memory descriptors after the handles are physical placements for kernel use
        NV_CHANNEL_ALLOC_PARAMS *c = (NV_CHANNEL_ALLOC_PARAMS *)k;
        bzero(&c->instanceMem, sizeof c->instanceMem); bzero(&c->userdMem, sizeof c->userdMem);
        bzero(&c->ramfcMem, sizeof c->ramfcMem); bzero(&c->mthdbufMem, sizeof c->mthdbufMem);
        bzero(&c->errorNotifierMem, sizeof c->errorNotifierMem);
        bzero(&c->eccErrorNotifierMem, sizeof c->eccErrorNotifierMem);
        c->internalFlags = 0;
        NvU32 fl = c->flags;
        if (!nvrml_channel_admit(fUid, gChanValve, &fl)) { IOFree(k, sz); p->hObjectNew = requested; return NV_ERR_INSUFFICIENT_PERMISSIONS; }
        c->flags = fl;
        // The 387 NV_CHANNEL_ALLOC_PARAMS keeps hContextShare/hVASpace at the same offsets as the 610 block (0x18/0x1c).
        static_assert(__builtin_offsetof(NV_CHANNEL_ALLOC_PARAMS, hContextShare) == 0x18, "channel hContextShare offset");
        static_assert(__builtin_offsetof(NV_CHANNEL_ALLOC_PARAMS, hVASpace) == 0x1c, "channel hVASpace offset");
        if (c->hContextShare == 0 && c->hVASpace == 0) {
            if (objIsClass(p->hRoot, p->hObjectParent, 0xa06c)) {
                // 387 kchannelConstruct rejects a TSG channel with an explicit hVASpace (0x1f) and wants either a
                // 0x9067 context share or the TSG's legacy context share. NVK allocates the context share but its
                // legacy block clears hContextShare; hand the TSG's 0x9067 handle through. If none is recorded,
                // leave both zero so the RM takes its legacy TSG context share.
                const NvU32 cs = findChildClass(p->hRoot, p->hObjectParent, 0x9067);
                if (cs) {
                    c->hContextShare = cs;
                    static int n; if (n++ < 8) LOG("channel 0x%04x parent tsg 0x%08x: hContextShare 0 -> 0x%08x",
                                                   p->hClass, p->hObjectParent, cs);
                }
            } else {
                const NvU32 dev = deviceOf(p->hRoot, p->hObjectParent);
                const NvU32 va = dev ? findVA(p->hRoot, dev) : 0;
                if (va) {
                    c->hVASpace = va;
                    static int n; if (n++ < 8) LOG("channel 0x%04x parent 0x%08x: hVASpace 0 -> 0x%08x (device 0x%08x)",
                                                   p->hClass, p->hObjectParent, va, dev);
                }
            }
        }
        if (fOwner) {
            if (probeConn(p->hRoot)) {
                fOwner->setNum("nvdecChanClass", p->hClass);
                fOwner->setNum("nvdecChanParent", p->hObjectParent);
                fOwner->setNum("nvdecChanCtxShare", c->hContextShare);
                fOwner->setNum("nvdecChanVASpace", c->hVASpace);
                fOwner->setNum("nvdecChanEngine", c->engineType);
                fOwner->setNum("nvdecChanGpOff", c->gpFifoOffset);
            } else {
                fOwner->setNum("chanClass", p->hClass);
                fOwner->setNum("chanParent", p->hObjectParent);
                fOwner->setNum("chanCtxShare", c->hContextShare);
                fOwner->setNum("chanVASpace", c->hVASpace);
            }
        }
        // NVK's legacy block clears hObjectBuffer; 387 kchannelConstruct resolves it through the client's resource
        // map and needs the pushbuffer DMA object (ContextDma over the VA reservation or its backing memory).
        // Remembered 0x50a0 VA reservations + NVOS46 bindings let us substitute a suitable handle and try a few
        // object shapes until the 387 RM accepts one. chanWin/chanStN in IORegistry record what happened.
        if (c->hObjectBuffer == 0 && fOwner) {
            const NvU64 gpOff = c->gpFifoOffset;
            NVRMLegacy::VirtEnt ve = {};
            bool haveVa = fOwner->findVirt(p->hRoot, gpOff, &ve);
            // A handle NVK already freed must never be injected into the RM: drop the stale record and search again.
            if (haveVa && !objIsClass(p->hRoot, ve.h, 0x50a0)) {
                fOwner->dropVirt(p->hRoot, ve.h);
                ve = NVRMLegacy::VirtEnt{};
                haveVa = fOwner->findVirt(p->hRoot, gpOff, &ve) && objIsClass(p->hRoot, ve.h, 0x50a0);
            }
            NvU64 bindOff = 0, bindLen = 0;
            NvU32 hBack = haveVa ? fOwner->findDmaMem(p->hRoot, ve.h, &bindOff, &bindLen) : 0;
            if (hBack && !objIsClass(p->hRoot, hBack, 0x003e) && !objIsClass(p->hRoot, hBack, 0x0040)) {
                fOwner->dropDma(p->hRoot, ve.h);
                hBack = 0;
            }
            NvU64 lim = ve.size ? ve.size : (bindLen ? bindLen : (ve.lim ? ve.lim : 0x40000));
            if (!lim) lim = 0x40000;
            NvU32 cand[8] = {};
            int nc = 0;
            if (haveVa && nc < 8) cand[nc++] = ve.h;
            if (hBack && nc < 8) cand[nc++] = hBack;
            NvU32 made[4] = {};
            int nmade = 0;
            const NvU32 targets[2] = { haveVa ? ve.h : 0, hBack };
            for (int ti = 0; ti < 2; ti++) {
                const NvU32 tgt = targets[ti];
                if (!tgt) continue;
                NvU32 ch = 0;
                if (!genHandle(p->hRoot, &ch)) continue;
                const NvU64 l = lim ? lim - 1 : 0x3ffff;
                NvU32 cdParent = p->hRoot;
                for (NvU32 i = 0; i < fObjCount; i++) {
                    const Obj &o = fObjs[i];
                    if (o.hClient == p->hRoot && o.h == tgt) { cdParent = o.parent; break; }
                }
                // Only the legacy NVOS39 allocator builds a ContextDma with its info block; a generic
                // NvRmAlloc(class 0x0002) leaves a hollow object that NvRmFree rejects with 0x1f.
                const NV_STATUS cs = (NV_STATUS)NvRmAllocContextDma2(p->hRoot, ch, 0x0002, 0x20100000u, tgt, 0, l);
                static const char *const cdKey[2] = { "cdV0", "cdV1" };
                fOwner->setNum(cdKey[ti], (unsigned)(NvU32)cs);
                if (probeConn(p->hRoot)) fOwner->setNum(ti ? "nvdecCdV1" : "nvdecCdV0", (unsigned)(NvU32)cs);
                if (cs == NV_OK) {
                    recordObj(p->hRoot, ch, cdParent, 0x0002);
                    if (nmade < 4) made[nmade++] = ch;
                    if (nc < 8) cand[nc++] = ch;
                }
            }
            fOwner->setNum("chanGpOff", gpOff);
            fOwner->setNum("chanVA", haveVa ? ve.h : 0);
            fOwner->setNum("chanVAOff", haveVa ? ve.off : 0);
            fOwner->setNum("chanMem", hBack);
            fOwner->setNum("chanCandN", (unsigned)nc);
            if (probeConn(p->hRoot)) {
                fOwner->setNum("nvdecChanCandN", (unsigned)nc);
                fOwner->setNum("nvdecChanVA", haveVa ? ve.h : 0);
                fOwner->setNum("nvdecChanMem", hBack);
            }
            if (nc > 0) {
                NvU32 tryH = p->hObjectNew;
                NV_STATUS last = NV_ERR_GENERIC;
                int win = -1;
                for (int i = 0; i < nc; i++) {
                    if (i > 0 && !genHandle(p->hRoot, &tryH)) break;
                    c->hObjectBuffer = cand[i];
                    const NV_STATUS s2 = NvRmAlloc(p->hRoot, p->hObjectParent, tryH, p->hClass, k);
                    char key[8] = { 'c', 'h', 'S', 't', (char)('0' + i), 0, 0, 0 };
                    fOwner->setNum(key, (unsigned)(NvU32)s2);
                    if (s2 == NV_OK) { last = NV_OK; win = i; p->hObjectNew = tryH; break; }
                    last = s2;
                }
                // The candidate ctxdmas we created ourselves are only needed by the winning channel; free the
                // rest so repeated context creation cannot pile them up (and never leave them pointing at memory
                // NVK is about to free).
                const NvU32 winBuf = (win >= 0) ? cand[win] : 0;
                for (int j = 0; j < nmade; j++) {
                    if (made[j] == winBuf) continue;
                    const NV_STATUS fs = (NV_STATUS)NvRmFree(p->hRoot, p->hRoot, made[j]);
                    if (fs == NV_OK) dropObjs(p->hRoot, made[j]);
                    else LOG("channel ctxdma cleanup 0x%08x -> status 0x%x", made[j], fs);
                }
                fOwner->setNum("chanWin", (unsigned)(win + 1));
                fOwner->setNum("chanStatus", (unsigned)(NvU32)last);
                if (probeConn(p->hRoot)) {
                    fOwner->setNum("nvdecChanWin", (unsigned)(win + 1));
                    fOwner->setNum("nvdecChanStatus", (unsigned)(NvU32)last);
                    if (last == NV_OK) fOwner->setNum("nvdecChanHandle", p->hObjectNew);
                }
                if (last == NV_OK) {
                    static int n; if (n++ < 8) LOG("channel 0x%04x candidate %d (hObjectBuffer 0x%08x) accepted, handle 0x%08x",
                                                   p->hClass, win + 1, c->hObjectBuffer, p->hObjectNew);
                    recordObj(p->hRoot, p->hObjectNew, p->hObjectParent, p->hClass);
                    copyout(k, (user_addr_t)NvP64_VALUE(p->pAllocParms), sz);
                    IOFree(k, sz);
                    return NV_OK;
                }
                static int n; if (n++ < 24) LOG("alloc class 0x%04x parent 0x%08x candidates x%d all failed -> status 0x%x",
                                                p->hClass, p->hObjectParent, nc, last);
                fOwner->dumpRmNvlog();
                p->hObjectNew = requested;
                IOFree(k, sz);
                return last;
            }
            for (int j = 0; j < nmade; j++) {
                const NV_STATUS fs = (NV_STATUS)NvRmFree(p->hRoot, p->hRoot, made[j]);
                if (fs == NV_OK) dropObjs(p->hRoot, made[j]);
                else LOG("channel ctxdma cleanup 0x%08x -> status 0x%x", made[j], fs);
            }
        }
    } else if (p->hClass == 0xa06c) {
        // KEPLER_CHANNEL_GROUP_A: translate the 610 block to the 387 layout and give the TSG our device VA space
        // so its legacy context share (and therefore the channel) lives in the same VA space as NVK's 0x50a0
        // reservations.
        NV_CHANNEL_GROUP_ALLOCATION_PARAMETERS *g = (NV_CHANNEL_GROUP_ALLOCATION_PARAMETERS *)k;
        if (g->hVASpace == 0) {
            const NvU32 dev = deviceOf(p->hRoot, p->hObjectParent);
            const NvU32 va = dev ? findVA(p->hRoot, dev) : 0;
            if (va) {
                g->hVASpace = va;
                static int n; if (n++ < 8) LOG("tsg parent 0x%08x: hVASpace 0 -> 0x%08x (device 0x%08x)",
                                               p->hObjectParent, va, dev);
            }
        }
        oldTsg.engineType = g->engineType;
        oldTsg.hVASpace = g->hVASpace;
        rmParams = &oldTsg;
        if (fOwner) {
            fOwner->setNum("tsgEngine", g->engineType);
            fOwner->setNum("tsgVA", g->hVASpace);
        }
    } else if (p->hClass == 0x9067) {
        // FERMI_CONTEXT_SHARE_A (387 12-byte params: hVASpace@0, flags@4, subctxId@8 - same leading layout as 610).
        NvU32 *w = (NvU32 *)k;
        if (w[0] == 0) {
            const NvU32 dev = deviceOf(p->hRoot, p->hObjectParent);
            const NvU32 va = dev ? findVA(p->hRoot, dev) : 0;
            if (va) {
                w[0] = va;
                static int n; if (n++ < 8) LOG("ctxshare parent 0x%08x: hVASpace 0 -> 0x%08x (device 0x%08x)",
                                               p->hObjectParent, va, dev);
            }
        }
        if (fOwner) {
            fOwner->setNum("ctxVA", w[0]);
            fOwner->setNum("ctxParent", p->hObjectParent);
        }
    } else if (p->hClass == 0x90f1) {
        // FERMI_VASPACE_A: the 387 RM takes 48 bytes (no trailing pasid of the 610 struct); the leading layout
        // is identical. The probe client (nvd264) allocates its own VA space instead of using ensureVASpace's.
        if (sz < (int)sizeof(Nv38VaParams)) { IOFree(k, sz); p->hObjectNew = requested; return NV_ERR_INVALID_PARAM_STRUCT; }
        bcopy(k, &oldVa, sizeof oldVa);
        rmParams = &oldVa;
    } else if (sz == 128) {
        NV_MEMORY_ALLOCATION_PARAMS *m = (NV_MEMORY_ALLOCATION_PARAMS *)k;
        m->address = NvP64_NULL;
        // local / system / virtual memory: hand the 387 RM its own 112-byte layout, then translate the output back.
        memParamsTo387(m, &oldMem);
        // NVK asks for class 0x50a0 virtual address reservations in the device's default VA space (hVASpace = 0);
        // the 387 RM's channel needs them to live in the explicit per-device VA space allocated below.
        if (p->hClass == 0x50a0 && oldMem.hVASpace == 0) {
            const NvU32 dev = deviceOf(p->hRoot, p->hObjectParent);
            const NvU32 va = dev ? findVA(p->hRoot, dev) : 0;
            if (va) {
                oldMem.hVASpace = va;
                static int n; if (n++ < 8) LOG("va 0x50a0 parent 0x%08x: hVASpace 0 -> 0x%08x (device 0x%08x)",
                                               p->hObjectParent, va, dev);
            }
        }
        rmParams = &oldMem;
    }
    NvU32 usedParent = p->hObjectParent;
    NV_STATUS st = NvRmAlloc(p->hRoot, usedParent, p->hObjectNew, p->hClass, rmParams);
    // The 387 RM only accepts NV01_CONTEXT_DMA under the client root (its parent check answers
    // NV_ERR_INVALID_OBJECT_PARENT for the device and subdevice NVK names).
    if (st == NV_ERR_INVALID_OBJECT_PARENT && p->hClass == 0x0002 && usedParent != p->hRoot) {
        usedParent = p->hRoot;
        st = NvRmAlloc(p->hRoot, usedParent, p->hObjectNew, p->hClass, rmParams);
    }
    if (fOwner) {
        if (probeConn(p->hRoot)) {
            if (sz == 376) {
                fOwner->setNum("nvdecChanStatus", (unsigned)(NvU32)st);
                fOwner->setNum("nvdecChanHandle", p->hObjectNew);
            } else if (p->hClass == 0x90f1) {
                fOwner->setNum("nvdecVaStatus", (unsigned)(NvU32)st);
                fOwner->setNum("nvdecVaHandle", p->hObjectNew);
            } else if (p->hClass == 0xc2b0) {
                fOwner->setNum("nvdecObjStatus", (unsigned)(NvU32)st);
                fOwner->setNum("nvdecObjHandle", p->hObjectNew);
                fOwner->setNum("nvdecObjParent", p->hObjectParent);
            } else if (p->hClass == 0x50a0) {
                fOwner->setNum("nvdecMemStatus", (unsigned)(NvU32)st);
                fOwner->setNum("nvdecMemVA", oldMem.hVASpace);
            }
            if (st != NV_OK) {
                fOwner->setNum("nvdecFailCls", p->hClass);
                fOwner->setNum("nvdecFailSt", (unsigned)(NvU32)st);
            }
        } else {
            if (sz == 376) fOwner->setNum("chanStatus", (unsigned)(NvU32)st);
            else if (p->hClass == 0xa06c) fOwner->setNum("tsgStatus", (unsigned)(NvU32)st);
            else if (p->hClass == 0x9067) fOwner->setNum("ctxStatus", (unsigned)(NvU32)st);
            else if (p->hClass == 0x50a0) {
                fOwner->setNum("memVA", oldMem.hVASpace);
                fOwner->setNum("memStatus", (unsigned)(NvU32)st);
            }
        }
    }
    if (st == NV_OK) {
        const NvU64 allocBytes = (rmParams == &oldMem && nvrmlStatsMemClass(p->hClass)) ? oldMem.size : 0;
        if (rmParams == &oldMem) memParamsFrom387(&oldMem, (NV_MEMORY_ALLOCATION_PARAMS *)k);
        if (rmParams == &oldVa) bcopy(&oldVa, k, sizeof oldVa);
        if (p->hClass == 0xc2b0) LOG("nvdec probe pid %d: NVDEC object class 0xc2b0 accepted handle 0x%08x parent 0x%08x",
                                     fPid, p->hObjectNew, usedParent);
        recordObj(p->hRoot, p->hObjectNew, usedParent, p->hClass, allocBytes);
        if (p->hClass == 0x50a0 && rmParams == &oldMem && fOwner)
            fOwner->recordVirt(p->hRoot, p->hObjectNew, deviceOf(p->hRoot, usedParent),
                               oldMem.offset, oldMem.limit, oldMem.size);
        copyout(k, (user_addr_t)NvP64_VALUE(p->pAllocParms), sz);
        if (p->hClass == 0x0080) ensureVASpace(p->hRoot, p->hObjectNew);
    }
    else {
        static int n; if (n++ < 24) LOG("alloc class 0x%04x parent 0x%08x handle 0x%08x -> status 0x%x", p->hClass, usedParent, p->hObjectNew, st);
        if (fOwner) fOwner->dumpRmNvlog();
        p->hObjectNew = requested;
    }
    IOFree(k, sz);
    return st;
}

// Allocates the 387 FERMI_VASPACE_A object that stands in for the 610 device default VA space.
void NVRMLegacyClient::ensureVASpace(NvU32 hRoot, NvU32 hDev)
{
    if (findVA(hRoot, hDev)) {
        if (fOwner) { fOwner->setNum("vaOk", 1); fOwner->setNum("vaHandle", findVA(hRoot, hDev)); }
        return;
    }
    if (fOwner) { fOwner->setNum("vaTried", 1); fOwner->setNum("vaOk", 0); fOwner->setNum("vaDev", hDev); }
    NvU32 hVA = 0;
    if (!genHandle(hRoot, &hVA)) return;
    static const struct { NvU32 flags; NvU64 vaBase; } tries[] = {
        { 2u, 0x200000000ull },   // NV_VASPACE_ALLOCATION_FLAGS_RETRY_PTE_ALLOC_IN_SYS, NVK's vaBase
        { 2u, 0ull },
        { 0u, 0ull },
    };
    for (const auto &t : tries) {
        Nv38VaParams vp = {};
        vp.flags = t.flags;
        vp.vaBase = t.vaBase;
        NV_STATUS st = NvRmAlloc(hRoot, hDev, hVA, 0x90f1, &vp);
        if (st == NV_OK) {
            setVA(hRoot, hDev, hVA);
            recordObj(hRoot, hVA, hDev, 0x90f1);
            if (fOwner) {
                fOwner->setNum("vaOk", 1);
                fOwner->setNum("vaStatus", 0);
                fOwner->setNum("vaHandle", hVA);
                fOwner->setNum("vaFlagsUsed", vp.flags);
                fOwner->setNum("vaBaseUsed", vp.vaBase);
            }
            LOG("vaspace 0x%08x on device 0x%08x (flags 0x%x vaBase 0x%llx)", hVA, hDev,
                (unsigned)vp.flags, (unsigned long long)vp.vaBase);
            return;
        }
        if (fOwner) {
            fOwner->setNum("vaStatus", (unsigned)(NvU32)st);
            fOwner->setNum("vaFlagsTried", t.flags);
            fOwner->setNum("vaBaseTried", t.vaBase);
        }
        LOG("vaspace on device 0x%08x flags 0x%x vaBase 0x%llx -> status 0x%x", hDev,
            (unsigned)t.flags, (unsigned long long)t.vaBase, st);
    }
}

// Kernel snapshot of a read-only host range (VM_PROT_READ pages cannot be wired for device write): the bytes are
// immutable (the caller has no write access either), so a prepared IOBufferMemoryDescriptor holding a copy of them
// gives the RM the same pages' contents while NVK still treats the import as host memory. Used only when neither the
// InOut nor the kIODirectionOut descriptor can be handed to the RM.
static IOBufferMemoryDescriptor *hostRoSnapshot(user_addr_t ua, NvU64 len)
{
    IOBufferMemoryDescriptor *bd = IOBufferMemoryDescriptor::withCapacity(len, kIODirectionInOut, false);
    if (!bd) return nullptr;
    if (bd->prepare() != kIOReturnSuccess) { bd->release(); return nullptr; }
    if (!bd->getBytesNoCopy() || copyin(ua, bd->getBytesNoCopy(), (size_t)len) != 0) {
        bd->complete(); bd->release(); return nullptr;
    }
    return bd;
}

// NVOS02: only host-memory import (OS descriptor) is offered. The 387 NVDAResmanWeb OS layer
// (osCreateMemFromOsDescriptor) expects pMemory to be an IOKit IOMemoryDescriptor object, not a virtual address:
// it reads the length via vtable+0x1c8 (getLength) and imports the pages via vtable getPhysicalSegment(), and for
// KERNEL_MAPPING also safeMetaCasts it to IOBufferMemoryDescriptor. Passing the kernel mapping address (kva) made
// it treat the caller's buffer contents as a C++ vtable -> general protection fault (hostmem_probe panic,
// 2026-12-23). Hand the prepared IOMemoryDescriptor itself to NvRmAllocMemory64 instead.
NV_STATUS NVRMLegacyClient::allocMemory(nv_ioctl_nvos02_parameters_with_fd *w)
{
    NVOS02_PARAMETERS *p = &w->params;
    // NVK sends host-pointer imports on the device node after NV_ESC_REGISTER_FD named its control connection (the
    // 610 RM resolves a device file's client through its control file). Act for that peer's client, and record the
    // object in the peer's table: NVK frees it on the control node and looks up its parent there.
    NVRMLegacyClient *own = ownerConn(p->hRoot);
    if (!own) return NV_ERR_INVALID_CLIENT;
    if (p->hClass != NV01_MEMORY_SYSTEM_OS_DESCRIPTOR) return NV_ERR_NOT_SUPPORTED;
    user_addr_t ua = (user_addr_t)NvP64_VALUE(p->pMemory);
    NvU64 len = p->limit + 1;
    if (!ua || !len || len > (1ULL << 32) || (ua & PAGE_MASK)) return NV_ERR_INVALID_ARGUMENT;
    if (!own->objIsClass(p->hRoot, p->hObjectParent, 0x0080) && !own->objIsClass(p->hRoot, p->hObjectParent, 0x2080))
        return NV_ERR_INVALID_OBJECT_PARENT;
    unsigned usedHost = 0;
    HostMem *slot = fOwner->reserveHostSlot(&usedHost);
    if (!fSystem && userShareFull(usedHost, kMaxHostMem)) { fOwner->noteLimitHit(false, usedHost); return NV_ERR_INSUFFICIENT_RESOURCES; }
    if (!slot || !own->hasRoom()) {
        if (!slot) fOwner->noteLimitHit(false, usedHost);
        return NV_ERR_INSUFFICIENT_RESOURCES;
    }
    const NvU32 requested = p->hObjectNew;
    if (requested == 0 && !own->genHandle(p->hRoot, &p->hObjectNew)) return NV_ERR_INSUFFICIENT_RESOURCES;
    IOMemoryDescriptor *md = IOMemoryDescriptor::withAddressRange(ua, len, kIODirectionInOut, fTask);
    IOReturn ioErr = md ? md->prepare() : kIOReturnNoMemory;
    bool ro = false, roCopy = false;
    if (ioErr != kIOReturnSuccess) {
        // QuartzCore's CA::OGL::MetalContext::copy_image_to_texture wraps read-only (VM_PROT_READ, maxprot=1) image
        // pages in newTiledTextureWithBytesNoCopy. An InOut descriptor cannot be prepared over them (prepare fails
        // -> we used to return NV_ERR_INVALID_ADDRESS, so NVK fell back to a copied buffer synced every submission).
        // IOKit's direction is from the device's side (see IOMemoryDescriptor.h readBytes/writeBytes): kIODirectionOut
        // is memory output TO the device, i.e. the GPU only reads these pages (VM_PROT_READ). kIODirectionIn (device
        // input INTO memory, VM_PROT_WRITE) still asked for write access and prepare() failed again (test88).
        if (fOwner) fOwner->setNum("hostRoInOutErr", (unsigned)ioErr);
        if (md) { md->release(); md = nullptr; }
        md = IOMemoryDescriptor::withAddressRange(ua, len, kIODirectionOut, fTask);
        IOReturn outErr = md ? md->prepare() : kIOReturnNoMemory;
        if (outErr == kIOReturnSuccess) {
            ro = true;
        } else {
            if (fOwner) fOwner->setNum("hostRoOutErr", (unsigned)outErr);
            if (md) { md->release(); md = nullptr; }
            // Last resort: a kernel snapshot of the read-only pages (see hostRoSnapshot). The plugin then does not
            // fall back to its per-submission resyncing COPIED buffer (whose sync_out would memcpy into the
            // read-only page and SIGBUS when such a buffer completes).
            md = hostRoSnapshot((user_addr_t)ua, len);
            if (!md) {
                static int nlog; if (nlog++ < 8) LOG("host mem import pid %d: read-only range %p len 0x%llx failed (InOut 0x%x, Out 0x%x, snapshot failed)",
                                                     fPid, (void *)ua, (unsigned long long)len, (unsigned)ioErr, (unsigned)outErr);
                p->hObjectNew = requested;
                return NV_ERR_INVALID_ADDRESS;
            }
            ro = true; roCopy = true;
        }
    }
    // The RM receives the IOMemoryDescriptor object as pMemory (see comment above), not a mapped address.
    void *desc = (void *)md;
    NvU64 limit = p->limit;
    NV_STATUS st = NvRmAllocMemory64(p->hRoot, p->hObjectParent, p->hObjectNew, p->hClass, p->flags, &desc, &limit);
    if (st != NV_OK && ro && !roCopy) {
        // The RM refused the Out-wired descriptor too (e.g. a direction check of its own): import the snapshot.
        if (fOwner) { fOwner->fHostRoRmErr = (unsigned)st; fOwner->setNum("hostRoRmErr", fOwner->fHostRoRmErr); }
        md->complete(); md->release(); md = nullptr;
        IOBufferMemoryDescriptor *bd = hostRoSnapshot((user_addr_t)ua, len);
        if (bd) {
            md = bd; roCopy = true;
            desc = (void *)md;
            limit = p->limit;
            st = NvRmAllocMemory64(p->hRoot, p->hObjectParent, p->hObjectNew, p->hClass, p->flags, &desc, &limit);
        }
    }
    if (st != NV_OK) { static int n; if (n++ < 24) LOG("allocMemory class 0x%04x parent 0x%08x handle 0x%08x -> status 0x%x", (unsigned)p->hClass, (unsigned)p->hObjectParent, (unsigned)p->hObjectNew, (unsigned)st); md->complete(); md->release(); p->hObjectNew = requested; return st; }
    *slot = HostMem{ p->hRoot, p->hObjectNew, md, nullptr };
    fOwner->noteHostDelta(+1);
    own->recordObj(p->hRoot, p->hObjectNew, p->hObjectParent, p->hClass);
    if (fOwner) {
        fOwner->fHostImports++; fOwner->fHostBytes += len;
        fOwner->setNum("hostMemAllocs", fOwner->fHostImports);
        fOwner->setNum("hostMemBytes", fOwner->fHostBytes);
        if (ro) {
            fOwner->fHostRoImports++; fOwner->fHostRoBytes += len;
            if (roCopy) fOwner->fHostRoCopies++;
            fOwner->setNum("hostRoImports", fOwner->fHostRoImports);
            fOwner->setNum("hostRoBytes", fOwner->fHostRoBytes);
            fOwner->setNum("hostRoCopies", fOwner->fHostRoCopies);
        }
    }
    { static int n; if (n++ < 8) LOG("host mem import pid %d root 0x%08x handle 0x%08x len 0x%llx via %s%s", fPid, p->hRoot, p->hObjectNew,
                                    (unsigned long long)len, own == this ? "control" : "registered device peer",
                                    ro ? (roCopy ? " (read-only: kernel snapshot)" : " (read-only: wired kIODirectionOut)") : ""); }
    return NV_OK;
}

// ---------------------------------------------------------------------------------------------------------------
// CPU mappings

static NvU32 cachingOf(NvU32 flags)
{
    switch (DRF_VAL(OS33, _FLAGS, _CACHING_TYPE, flags)) {
    case NVOS33_FLAGS_CACHING_TYPE_UNCACHED: return kIOMapInhibitCache;
    case NVOS33_FLAGS_CACHING_TYPE_WRITECOMBINED: return kIOMapWriteCombineCache;
    default: return kIOMapDefaultCache;
    }
}

// NvRmMapMemory maps the object into the kernel; its physical pages are mapped again into the caller's task here.
// The user receives that task address; the mapping is owned by its MapRec and torn down in releaseMaps.
NV_STATUS NVRMLegacyClient::mapMemory(nv_ioctl_nvos33_parameters_with_fd *w)
{
    NVOS33_PARAMETERS *p = &w->params;
    if (!ownsClient(p->hClient)) return NV_ERR_INVALID_CLIENT;
    if (!p->length || p->length > (1ULL << 32)) return NV_ERR_INVALID_ARGUMENT;
    unsigned usedMaps = 0;
    MapRec *slot = fOwner->reserveMapSlot(&usedMaps);
    if (!fSystem && userShareFull(usedMaps, kMaxMaps)) { fOwner->noteLimitHit(true, usedMaps); return NV_ERR_INSUFFICIENT_RESOURCES; }
    if (!slot) { fOwner->noteLimitHit(true, usedMaps); return NV_ERR_INSUFFICIENT_RESOURCES; }
    if (probeOn() && objIsClass(p->hClient, p->hMemory, 0xc461) && p->offset == 0 && p->length <= 0x1000) {
        // Synthetic Turing usermode page for the NVDEC probe: one physically contiguous kernel page mapped into the
        // caller's task. Build the mapping from its physical range exactly like the RM sysmem path below: mapping an
        // IOBufferMemoryDescriptor's kernel range straight into another task fails (createMappingInTask returns NULL),
        // which is what stalled test43 with NV_ERR_NO_MEMORY before nvd264 reached its vaspace/channel setup.
        IOBufferMemoryDescriptor *bd = IOBufferMemoryDescriptor::withCapacity(PAGE_SIZE, kIODirectionInOut, true);
        if (!bd) { if (fOwner) fOwner->setNum("nvdecMapErr", 1); return NV_ERR_NO_MEMORY; }
        void *bytes = bd->getBytesNoCopy();
        ppnum_t pn = (bytes && !((uintptr_t)bytes & PAGE_MASK))
            ? pmap_find_phys(kernel_pmap, (addr64_t)(uintptr_t)bytes) : 0;
        if (!pn) {
            if (fOwner) fOwner->setNum("nvdecMapErr", 2);
            LOG("nvdec probe pid %d: synthetic usermode page not physical (bytes %p)", fPid, bytes);
            bd->release();
            return NV_ERR_NO_MEMORY;
        }
        bzero(bytes, PAGE_SIZE);
        IOAddressRange pr{ (IOPhysicalAddress)ptoa_64(pn), PAGE_SIZE };
        IOMemoryDescriptor *rmd = IOMemoryDescriptor::withAddressRanges(&pr, 1, kIODirectionInOut | kIOMemoryMapperNone, nullptr);
        IOMemoryMap *umap = rmd ? rmd->createMappingInTask(fTask, 0, kIOMapAnywhere | cachingOf(p->flags)) : nullptr;
        if (!umap) {
            if (fOwner) fOwner->setNum("nvdecMapErr", rmd ? 4 : 3);
            LOG("nvdec probe pid %d: synthetic usermode map failed (rmd %p fTask %p)", fPid, rmd, fTask);
            if (rmd) rmd->release();
            bd->release();
            return NV_ERR_NO_MEMORY;
        }
        const NvU64 uva = (NvU64)umap->getVirtualAddress();
        rmd->release();   // IOMemoryMap retains the descriptor it maps
        *slot = MapRec{ uva, p->hClient, p->hDevice, p->hMemory, nullptr, p->length, bd, umap, true };
        fOwner->noteMapDelta(+1);
        p->pLinearAddress = (NvP64)uva;
        if (fOwner) {
            // nvd264 maps the page a second time through IOConnectMapMemory64 on the companion connection named
            // by w->fd (nvd264's nvrm shim predates NVK's legacy direct-address branch).
            NVRMLegacyClient *mc = fOwner->clientForFd(w->fd);
            if (mc) mc->setPendingMap(bd);
            fOwner->setNum("nvdecUserdMap", uva); fOwner->setNum("nvdecMapErr", 0);
            fOwner->setNum("nvdecPendMap", mc ? 1 : 0);
            if (!mc) LOG("nvdec probe pid %d: map fd %d has no companion connection", fPid, w->fd);
        }
        LOG("nvdec probe pid %d: synthetic usermode map hMem 0x%08x -> 0x%llx", fPid, p->hMemory, (unsigned long long)uva);
        return NV_OK;
    }
    void *kva = nullptr;
    NV_STATUS st = NvRmMapMemory(p->hClient, p->hDevice, p->hMemory, p->offset, p->length, &kva, p->flags);
    if (st != NV_OK) {
        static int n; if (n++ < 24) LOG("mapMemory hMem 0x%08x len 0x%llx: RM map -> status 0x%x",
                                        p->hMemory, (unsigned long long)p->length, st);
        return st;
    }
    const uintptr_t base = (uintptr_t)kva & ~(uintptr_t)PAGE_MASK;
    const NvU64 off = (uintptr_t)kva & PAGE_MASK, len = round_page(p->length + off);
    // The 387 RM's kernel mapping of system memory can be backed by many separate physical pages (its IOMalloc
    // allocation is virtually contiguous, not physically): count the physical runs first, then describe exactly
    // those, up to one per page. A fixed small range table turned every sysmem mapping larger than its cap
    // (512 KB userD: 128 pages) into NV_ERR_INVALID_ADDRESS.
    NvU64 nruns = 0, prevEnd = 0;
    bool hole = false, have = false;
    for (NvU64 o = 0; o < len; o += PAGE_SIZE) {
        ppnum_t pn = pmap_find_phys(kernel_pmap, (addr64_t)(base + o));
        if (!pn) { hole = true; break; }
        const NvU64 pa = (NvU64)ptoa_64(pn);
        if (have && prevEnd == pa) prevEnd = pa + PAGE_SIZE;
        else { nruns++; prevEnd = pa + PAGE_SIZE; have = true; }
    }
    if (hole || nruns == 0 || nruns > 0xFFFFFFFFULL) {
        static int n; if (n++ < 24) LOG("mapMemory hMem 0x%08x len 0x%llx: kernel mapping not physical (hole=%d runs=%llu)",
                                        p->hMemory, (unsigned long long)p->length, hole ? 1 : 0, (unsigned long long)nruns);
        NvRmUnmapMemory(p->hClient, p->hDevice, p->hMemory, kva, 0);
        return NV_ERR_INVALID_ADDRESS;
    }
    IOAddressRange stackRanges[kMaxRanges];
    const size_t rangeBytes = (size_t)nruns * sizeof(IOAddressRange);
    IOAddressRange *r = nruns <= kMaxRanges ? stackRanges : (IOAddressRange *)IOMalloc(rangeBytes);
    if (!r) {
        NvRmUnmapMemory(p->hClient, p->hDevice, p->hMemory, kva, 0);
        return NV_ERR_NO_MEMORY;
    }
    UInt32 n = 0;
    for (NvU64 o = 0; o < len; o += PAGE_SIZE) {
        ppnum_t pn = pmap_find_phys(kernel_pmap, (addr64_t)(base + o));
        if (!pn) break;   // cannot happen: the counting pass just checked every page
        const NvU64 pa = (NvU64)ptoa_64(pn);
        if (n && (NvU64)r[n - 1].address + r[n - 1].length == pa) r[n - 1].length += PAGE_SIZE;
        else r[n++] = IOAddressRange{ (IOPhysicalAddress)pa, PAGE_SIZE };
    }
    IOMemoryDescriptor *md = (n && n == nruns)
        ? IOMemoryDescriptor::withAddressRanges(r, n, kIODirectionInOut | kIOMemoryMapperNone, nullptr) : nullptr;
    if (r != stackRanges) IOFree(r, rangeBytes);
    IOMemoryMap *umap = md ? md->createMappingInTask(fTask, 0, kIOMapAnywhere | cachingOf(p->flags)) : nullptr;
    if (!umap) {
        const bool hadMd = md != nullptr;
        if (md) md->release();
        NvRmUnmapMemory(p->hClient, p->hDevice, p->hMemory, kva, 0);
        static int nlog; if (nlog++ < 24) LOG("mapMemory hMem 0x%08x len 0x%llx: user map failed (runs=%llu md=%d)",
                                              p->hMemory, (unsigned long long)p->length,
                                              (unsigned long long)nruns, hadMd ? 1 : 0);
        return hadMd ? NV_ERR_NO_MEMORY : NV_ERR_INVALID_ADDRESS;
    }
    const NvU64 uva = umap->getVirtualAddress() + off;
    *slot = MapRec{ uva, p->hClient, p->hDevice, p->hMemory, kva, p->length, md, umap, false };
    if (fOwner) fOwner->noteMapDelta(+1);
    p->pLinearAddress = (NvP64)uva;
    // NVRM contract: the map is also handed out through the companion connection named by w->fd, whose
    // clientMemoryForType(0) feeds IOConnectMapMemory64 (nvd264 and libnvencvt map this way; NVK's legacy path
    // passes fd -1 and uses the task address returned in pLinearAddress directly).
    if (fOwner) {
        NVRMLegacyClient *mc = fOwner->clientForFd(w->fd);
        if (mc) mc->setPendingMap(md);
    }
    return NV_OK;
}

NV_STATUS NVRMLegacyClient::unmapMemory(NVOS34_PARAMETERS *p)
{
    if (!ownsClient(p->hClient)) return NV_ERR_INVALID_CLIENT;
    for (NvU32 i = 0; i < fOwner->fMapCap; i++) {
        MapRec &m = fOwner->fMaps[i];
        if (!m.cookie || m.cookie != (NvU64)p->pLinearAddress || m.hClient != p->hClient) continue;
        if (m.synth) {
            if (m.umap) { m.umap->unmap(); m.umap->release(); }
            if (m.md) m.md->release();
            m = MapRec{};
            if (fOwner) fOwner->noteMapDelta(-1);
            return NV_OK;
        }
        if (m.md) m.md->redirect(nullptr, true);
        if (m.umap) { m.umap->unmap(); m.umap->release(); }
        if (m.md) m.md->release();
        NV_STATUS st = NvRmUnmapMemory(m.hClient, m.hDevice, m.hMemory, m.kva, p->flags);
        m = MapRec{};
        if (fOwner) fOwner->noteMapDelta(-1);
        return st;
    }
    return NV_ERR_INVALID_ARGUMENT;
}

// Pending-map handoff (fOwner->fLock held by the caller, mapMemory).
void NVRMLegacyClient::setPendingMap(IOMemoryDescriptor *md)
{
    if (fMapDesc == md) return;
    IOMemoryDescriptor *old = fMapDesc;
    fMapDesc = md;
    if (fMapDesc) fMapDesc->retain();
    if (old) old->release();
}

// The companion-connection mapping contract of the NVRM user client: RM_MAP_MEMORY names a second connection by
// fd (w->fd) and that connection's clientMemoryForType(0) carries the pages for IOConnectMapMemory64. NVK's legacy
// path uses the task address mapMemory returned directly; nvd264/libnvencvt map through IOConnectMapMemory64.
IOReturn NVRMLegacyClient::clientMemoryForType(UInt32 type, IOOptionBits *options, IOMemoryDescriptor **memory)
{
    if (!fOwner || !memory) return kIOReturnBadArgument;
    IOLockLock(fOwner->fLock);
    IOMemoryDescriptor *md = (type == 0 && fMapDesc) ? fMapDesc : nullptr;
    if (md) fMapDesc = nullptr;   // hand this reference to IOKit; it releases it after the last unmap
    IOLockUnlock(fOwner->fLock);
    if (!md) return kIOReturnUnsupported;
    if (options) *options = 0;
    *memory = md;
    return kIOReturnSuccess;
}

// ---------------------------------------------------------------------------------------------------------------
// Escape dispatch

IOReturn NVRMLegacyClient::esc(uint32_t cmd, void *data, uint32_t size)
{
    IOLockLock(fOwner->fLock);
    IOReturn r = kIOReturnSuccess;
    switch (cmd) {
    case NV_ESC_CHECK_VERSION_STR: {
        // The userland driver was built against a newer RM; this bridge is the compatibility layer, so it agrees.
        if (size < sizeof(nv_ioctl_rm_api_version_t)) { r = kIOReturnBadArgument; break; }
        ((nv_ioctl_rm_api_version_t *)data)->reply = NV_RM_API_VERSION_REPLY_RECOGNIZED;
        break;
    }
    case NV_ESC_CARD_INFO: {
        if (size < sizeof(nv_ioctl_card_info_t)) { r = kIOReturnBadArgument; break; }
        bzero(data, size);
        nv_ioctl_card_info_t *ci = (nv_ioctl_card_info_t *)data;
        IOPCIDevice *d = fOwner->fPci;
        ci->valid = NV_TRUE;
        ci->pci_info.domain = 0; ci->pci_info.bus = d->getBusNumber();
        ci->pci_info.slot = d->getDeviceNumber(); ci->pci_info.function = d->getFunctionNumber();
        ci->pci_info.vendor_id = d->configRead16(kIOPCIConfigVendorID);
        ci->pci_info.device_id = d->configRead16(kIOPCIConfigDeviceID);
        ci->gpu_id = (NvU32)((ci->pci_info.bus << 8) | (ci->pci_info.slot << 3) | ci->pci_info.function);
        break;
    }
    case NV_ESC_REGISTER_FD: {
        // NVK registers its control node on the device node before it allocates host-pointer memory (OS descriptor)
        // through the device node. The 610 RM ties a device file's client to its control file; do the same so the
        // device connection may act for the control connection's RM clients (same task only).
        if (size != sizeof(nv_ioctl_register_fd_t)) { r = kIOReturnBadArgument; break; }
        nv_ioctl_register_fd_t *p = (nv_ioctl_register_fd_t *)data;
        NVRMLegacyClient *peer = fOwner->clientForFd(p->ctl_fd);
        if (!peer || peer == this || peer->fTask != fTask || peer->fType != kTypeCtl) {
            static int n; if (n++ < 8) LOG("register fd %d on pid %d connection type %u: no control peer for fd %d",
                                           p->ctl_fd, fPid, (unsigned)fType, p->ctl_fd);
            r = kIOReturnBadArgument; break;
        }
        fCtlPeer = peer;
        if (fOwner) { fOwner->fFdPeers++; fOwner->setNum("hostFdPeers", fOwner->fFdPeers); }
        LOG("register: pid %d device type %u bound to control fd %d (peer 0x%x)", fPid, (unsigned)fType, p->ctl_fd, peer->fBound);
        break;
    }
    case NV_ESC_ALLOC_OS_EVENT:
    case NV_ESC_FREE_OS_EVENT:
        r = kIOReturnUnsupported;
        break;
    case NV_ESC_RM_ALLOC: {
        if (size != sizeof(NVOS21_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS21_PARAMETERS *p = (NVOS21_PARAMETERS *)data;
        p->status = alloc(p);
        break;
    }
    case NV_ESC_RM_ALLOC_MEMORY: {
        if (size != sizeof(nv_ioctl_nvos02_parameters_with_fd)) { r = kIOReturnBadArgument; break; }
        auto *p = (nv_ioctl_nvos02_parameters_with_fd *)data;
        p->params.status = allocMemory(p);
        break;
    }
    case NV_ESC_RM_FREE: {
        if (size != sizeof(NVOS00_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS00_PARAMETERS *p = (NVOS00_PARAMETERS *)data;
        if (!ownsClient(p->hRoot)) { p->status = NV_ERR_INVALID_CLIENT; break; }
        // Every user mapping and host import that the free can destroy goes first. Memory objects live under a
        // device or subdevice, so freeing the client or one of those tears down all of the client's mappings;
        // freeing anything else tears down the mappings of that object only. Done before the free, and kept done
        // if the free then fails: losing a mapping is safe, a mapping that outlives its pages is not.
        const bool wide = p->hObjectOld == p->hRoot || !isLeaf(p->hRoot, p->hObjectOld);
        releaseMaps(p->hRoot, wide ? 0 : p->hObjectOld);
        releaseHostMem(p->hRoot, wide ? 0 : p->hObjectOld);
        // The 387 RM wants the parent the object was really created under: NVK's free leaves hObjectParent 0, and a
        // rewritten parent (class 0x0002) would otherwise name the wrong one.
        NvU32 freeParent = p->hObjectParent;
        NvU32 freeCls = 0;
        for (NvU32 i = 0; i < fObjCount; i++) {
            const Obj &o = fObjs[i];
            if (o.hClient == p->hRoot && o.h == p->hObjectOld) { freeParent = o.parent; freeCls = o.cls; break; }
        }
        // Synthetic usermode doorbell (test43 probe): never reached the RM, so nothing to free there.
        p->status = freeCls == 0xc461 ? NV_OK : NvRmFree(p->hRoot, freeParent, p->hObjectOld);
        if (p->status == NV_OK) {
            clearVA(p->hRoot, p->hObjectOld == p->hRoot ? 0 : p->hObjectOld);
            // VA reservations live under the device, context DMAs under the client root: forget the freed handles
            // so a later channel lookup can never point the RM at a handle that no longer exists.
            if (p->hObjectOld == p->hRoot || freeCls == 0x0080 || freeCls == 0x2080) fOwner->clearVirtDma(p->hRoot);
            else {
                fOwner->dropVirt(p->hRoot, p->hObjectOld);
                fOwner->dropDma(p->hRoot, p->hObjectOld);
            }
            if (p->hObjectOld == p->hRoot) { dropObjs(p->hRoot, 0); dropClient(p->hRoot); }
            else dropObjs(p->hRoot, p->hObjectOld);
        }
        break;
    }
    case NV_ESC_RM_CONTROL: {
        if (size != sizeof(NVOS54_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS54_PARAMETERS *p = (NVOS54_PARAMETERS *)data;
        if (!ownsClient(p->hClient)) { p->status = NV_ERR_INVALID_CLIENT; break; }
        if (!p->paramsSize || p->paramsSize > kMaxCtrlParams || !NvP64_VALUE(p->params)) {
            p->status = NV_ERR_INVALID_ARGUMENT; break; }
        // Always a full, zeroed kMaxCtrlParams buffer: the RM writes its own struct size, which is never larger, so a
        // short paramsSize from the caller cannot make it write past the allocation.
        void *k = IOMallocZero(kMaxCtrlParams);
        if (!k) { p->status = NV_ERR_NO_MEMORY; break; }
        user_addr_t up = (user_addr_t)NvP64_VALUE(p->params);
        if (copyin(up, k, p->paramsSize)) { IOFree(k, kMaxCtrlParams); p->status = NV_ERR_INVALID_ARGUMENT; break; }
        p->status = control(p, k);
        copyout(k, up, p->paramsSize);
        IOFree(k, kMaxCtrlParams);
        break;
    }
    case NV_ESC_RM_MAP_MEMORY: {
        if (size != sizeof(nv_ioctl_nvos33_parameters_with_fd)) { r = kIOReturnBadArgument; break; }
        auto *p = (nv_ioctl_nvos33_parameters_with_fd *)data;
        p->params.status = mapMemory(p);
        break;
    }
    case NV_ESC_RM_UNMAP_MEMORY: {
        if (size != sizeof(NVOS34_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS34_PARAMETERS *p = (NVOS34_PARAMETERS *)data;
        p->status = unmapMemory(p);
        break;
    }
    case NV_ESC_RM_MAP_MEMORY_DMA: {
        if (size != sizeof(NVOS46_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS46_PARAMETERS *p = (NVOS46_PARAMETERS *)data;
        if (!ownsClient(p->hClient)) { p->status = NV_ERR_INVALID_CLIENT; break; }
        NvU64 dmaOffset = p->dmaOffset;
        p->status = NvRmMapMemoryDma(p->hClient, p->hDevice, p->hDma, p->hMemory, p->offset, p->length, p->flags,
                                     &dmaOffset);
        p->dmaOffset = dmaOffset;
        if (p->status == NV_OK && fOwner) fOwner->recordDma(p->hClient, p->hDma, p->hMemory, p->offset, p->length);
        break;
    }
    case NV_ESC_RM_UNMAP_MEMORY_DMA: {
        if (size != sizeof(NVOS47_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS47_PARAMETERS *p = (NVOS47_PARAMETERS *)data;
        if (!ownsClient(p->hClient)) { p->status = NV_ERR_INVALID_CLIENT; break; }
        p->status = NvRmUnmapMemoryDma(p->hClient, p->hDevice, p->hDma, p->hMemory, p->flags, p->dmaOffset);
        break;
    }
    case NV_ESC_RM_DUP_OBJECT: {
        if (size != sizeof(NVOS55_PARAMETERS)) { r = kIOReturnBadArgument; break; }
        NVOS55_PARAMETERS *p = (NVOS55_PARAMETERS *)data;
        if (!ownsClient(p->hClient) || !ownsClient(p->hClientSrc)) { p->status = NV_ERR_INVALID_CLIENT; break; }
        if (!hasRoom()) { p->status = NV_ERR_INSUFFICIENT_RESOURCES; break; }
        p->status = NvRmDupObject(p->hClient, p->hParent, p->hObject, p->hClientSrc, p->hObjectSrc, p->flags);
        // A duplicate carries its source's class; an unknown source is recorded as a device so its free stays wide.
        if (p->status == NV_OK) {
            NvU32 cls = 0x0080;
            for (NvU32 i = 0; i < fObjCount; i++) {
                const Obj &o = fObjs[i];
                if (o.hClient == p->hClientSrc && o.h == p->hObjectSrc) cls = o.cls;
            }
            recordObj(p->hClient, p->hObject, p->hParent, cls);
        }
        break;
    }
    default:
        r = kIOReturnUnsupported;
    }
    IOLockUnlock(fOwner->fLock);
    return r;
}
