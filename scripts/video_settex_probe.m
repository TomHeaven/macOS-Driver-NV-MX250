// video_settex_probe.m: per-call timing probe for PowerPoint's slideshow under NVMTL (injected with nvmtl_force).
// Arms on the first 3000x2000 render pass and logs to $FP_LOG:
//   <uptime ns> SETFTEX <encoder> <w>x<h> <us>     duration of -[NVMTLRenderCommandEncoder setFragmentTexture:atIndex:]
//   <uptime ns> WSE <cb> <us>                      duration of -[NVMTLCommandBuffer waitUntilScheduled]
// The 1280x720 video texture bind is the call the deferred surface-in path moves off the render thread.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <pthread.h>
#include <time.h>

static FILE *g_log;
static pthread_mutex_t g_lk = PTHREAD_MUTEX_INITIALIZER;
static _Atomic long g_lines;
static _Atomic int g_armed;
static uint64_t now_ns(void) { struct timespec ts; clock_gettime(CLOCK_UPTIME_RAW, &ts); return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec; }
static void lg(const char *fmt, ...) {
    if (!atomic_load(&g_armed)) return;
    if (atomic_fetch_add(&g_lines, 1) > 400000) return;
    char b[256]; va_list a; va_start(a, fmt); vsnprintf(b, sizeof b, fmt, a); va_end(a);
    pthread_mutex_lock(&g_lk);
    if (!g_log) { const char *p = getenv("FP_LOG"); if (!p || !*p) return; g_log = fopen(p, "a"); if (g_log) setvbuf(g_log, NULL, _IOFBF, 1 << 16); }
    if (g_log) { fprintf(g_log, "%llu %s\n", (unsigned long long)now_ns(), b); if (!(atomic_load(&g_lines) & 63)) fflush(g_log); }
    pthread_mutex_unlock(&g_lk);
}
static NSUInteger msg_ulen(id o, const char *sel) { SEL s = sel_registerName(sel); return (o && [o respondsToSelector:s]) ? ((NSUInteger(*)(id, SEL))objc_msgSend)(o, s) : 0; }
typedef void (*imp2)(id, SEL, id, NSUInteger);

__attribute__((constructor)) static void tp_init(void) {
    void *h = dlopen("/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver", RTLD_NOW | RTLD_LOCAL);
    (void)h;
    Class cbc = objc_getClass("NVMTLCommandBuffer");
    if (!cbc) return;
    { SEL sel = sel_registerName("renderCommandEncoderWithDescriptor:"); Method m = class_getInstanceMethod(cbc, sel);
      if (m) { IMP o = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id self, MTLRenderPassDescriptor *d) {
            id t = d ? d.colorAttachments[0].texture : nil;
            NSUInteger w = t ? msg_ulen(t, "width") : 0, hh = t ? msg_ulen(t, "height") : 0;
            if (w == 3000 && hh == 2000) { if (!atomic_exchange(&g_armed, 1)) lg("ARM"); }
            return ((id(*)(id, SEL, MTLRenderPassDescriptor *))o)(self, sel, d); })); } }
    { SEL sel = sel_registerName("waitUntilScheduled"); Method m = class_getInstanceMethod(cbc, sel);
      if (m) { IMP o = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id self) {
            uint64_t t = now_ns(); ((void(*)(id, SEL))o)(self, sel);
            lg("WSE %p %.1f", self, (now_ns() - t) / 1000.0); })); } }
    Class rc = objc_getClass("NVMTLRenderCommandEncoder");
    if (!rc) return;
    { SEL sel = sel_registerName("setFragmentTexture:atIndex:"); Method m = class_getInstanceMethod(rc, sel);
      if (m) { IMP o = method_getImplementation(m); method_setImplementation(m, imp_implementationWithBlock(^(id self, id tx, NSUInteger i) {
        uint64_t t = now_ns(); ((imp2)o)(self, sel, tx, i);
        NSUInteger w = tx ? msg_ulen(tx, "width") : 0, hh = tx ? msg_ulen(tx, "height") : 0;
        lg("SETFTEX %p %lux%lu %.1f", self, (unsigned long)w, (unsigned long)hh, (now_ns()-t)/1000.0); })); } }
}
