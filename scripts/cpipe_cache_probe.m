// Compute pipeline state cache probe (normal Metal API only, no root).
// Recreates an MTLComputePipelineState from the same kernel many times the way Geekbench's
// upload helpers do (fresh MTLFunction object every call), then verifies:
//  - the kernel still runs and produces the expected values through a cached pipeline state,
//  - a pipeline built from an MTLComputePipelineDescriptor (which owns _icb/_label/_askT)
//    neither publishes nor inherits the plain function-path state,
//  - default (cache ON) returns the shared state and is measurably faster than
//    NVMTL_CPIPE_CACHE=0 (checked by the shell driver).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC_RAW, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static int dcmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y ? 1 : 0; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound) return d;
    }
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("CPIPE error=no-nv-device\n"); return 2; }
        // Test hook: a release plugin forgets inherited NVMTL_* knobs when it loads (before MTLCopyAllDevices),
        // so an ordinary unlogged process cannot turn the cache off with an environment variable. Setting the
        // knob here, after the plugin is loaded and before the first pipeline, gives the shell driver a clean
        // unlogged cache-off control to compare against the unlogged cached path.
        if (getenv("CPIPE_OFF_AFTER_LOAD")) setenv("NVMTL_CPIPE_CACHE", "0", 1);
        const int N = argc > 1 ? atoi(argv[1]) : 150;
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
                         "kernel void fill(device uint *b [[buffer(0)]], uint gid [[thread_position_in_grid]]) {\n"
                         "  b[gid] = gid * 3u + 1u;\n}\n";
        NSError *err = nil;
        double l0 = now_ms();
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        double l1 = now_ms();
        if (!lib) { printf("CPIPE error=library %s\n", err ? err.localizedDescription.UTF8String : "?"); return 2; }
        id<MTLFunction> f0 = [lib newFunctionWithName:@"fill"];
        double w0 = now_ms();
        id<MTLComputePipelineState> warm = f0 ? [dev newComputePipelineStateWithFunction:f0 error:&err] : nil;
        double w1 = now_ms();
        if (!warm) { printf("CPIPE error=warm-pipeline %s\n", err ? err.localizedDescription.UTF8String : "?"); return 2; }
        printf("lib=%.2f ms warm=%.2f ms\n", l1 - l0, w1 - w0);
        warm = nil;

        // Plain function-path recreations with a fresh MTLFunction each time (Geekbench's pattern).
        double *t = malloc(N * sizeof(double));
        NSMutableArray *kept = [NSMutableArray arrayWithCapacity:N];
        double *fnt = malloc(N * sizeof(double));
        int fail = 0;
        for (int i = 0; i < N; i++) {
            double a = now_ms();
            id<MTLFunction> fn = [lib newFunctionWithName:@"fill"];
            double b = now_ms();
            id<MTLComputePipelineState> ps = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
            double c = now_ms();
            fnt[i] = b - a; t[i] = c - b;
            if (ps) [kept addObject:ps]; else fail++;
        }
        double *ts = malloc(N * sizeof(double)), *fs = malloc(N * sizeof(double));
        for (int i = 0; i < N; i++) { ts[i] = t[i]; fs[i] = fnt[i]; }
        double sum = 0, fsum = 0;
        for (int i = 0; i < N; i++) { sum += ts[i]; fsum += fs[i]; }
        qsort(ts, N, sizeof(double), dcmp); qsort(fs, N, sizeof(double), dcmp);
        printf("CPIPE N=%d fail=%d med_us=%.1f mean_us=%.1f p90_us=%.1f total_ms=%.2f fn_med_us=%.1f fn_total_ms=%.2f shared=%s\n",
               N, fail, ts[N / 2] * 1000.0, sum / N * 1000.0, ts[(int)(N * 0.9)] * 1000.0, sum,
               fs[N / 2] * 1000.0, fsum, (kept.count > 1 && kept[0] == kept[kept.count - 1]) ? "yes" : "no");

        // Descriptor path isolation: the descriptor-built state carries supportIndirectCommandBuffers and a label;
        // the plain function-path state must not inherit them (nor be replaced by the descriptor state).
        id<MTLComputePipelineState> psd = nil;
        id<MTLFunction> ft = [lib newFunctionWithName:@"fill"];
        MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
        d.computeFunction = ft;
        d.label = @"cpipe-desc";
        if ([d respondsToSelector:@selector(setSupportIndirectCommandBuffers:)]) d.supportIndirectCommandBuffers = YES;
        if (d.computeFunction) psd = [dev newComputePipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:NULL error:&err];
        BOOL dIcb = psd ? [psd supportIndirectCommandBuffers] : NO;
        id<MTLFunction> fp = [lib newFunctionWithName:@"fill"];
        id<MTLComputePipelineState> psp = fp ? [dev newComputePipelineStateWithFunction:fp error:&err] : nil;
        BOOL pIcb = psp ? [psp supportIndirectCommandBuffers] : YES;
        printf("desc ps=%s icb=%d label=%s | plain ps=%s icb=%d -> %s\n",
               psd ? "ok" : "FAIL", (int)dIcb, psd && psd.label ? psd.label.UTF8String : "-",
               psp ? "ok" : "FAIL", (int)pIcb,
               (psd && dIcb && psp && !pIcb && !(psd == psp)) ? "PASS desc-isolated" : "FAIL desc-isolated");
        int desc_ok = (psd && dIcb && psp && !pIcb && !(psd == psp));

        // Run the kernel through the shared/plain pipeline state and check the output.
        int mism = -1;
        if (psp) {
            id<MTLCommandQueue> q = [dev newCommandQueue];
            id<MTLBuffer> b = [dev newBufferWithLength:256 * 4 options:MTLResourceStorageModeShared];
            uint32_t *p = b ? (uint32_t *)[b contents] : NULL;
            if (q && b && p) {
                for (int i = 0; i < 256; i++) p[i] = 0;
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
                if (e) {
                    [e setComputePipelineState:psp]; [e setBuffer:b offset:0 atIndex:0];
                    [e dispatchThreadgroups:MTLSizeMake((256 + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
                    mism = 0;
                    for (int i = 0; i < 256; i++) if (p[i] != (uint32_t)(i * 3 + 1)) mism++;
                }
            }
        }
        printf("kernel run via %s pipeline: mismatches=%d verify=%s\n",
               psp ? "plain" : "none", mism, (psp && mism == 0 && !fail && desc_ok) ? "ok" : "bad");
        int ok = (fail == 0 && psp && mism == 0 && desc_ok);
        printf("RESULT %s\n", ok ? "OK" : "FAIL");
        return ok ? 0 : 3;
    }
}
