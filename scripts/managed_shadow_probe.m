// Managed-buffer round trip on the NVMTL device: CPU writes through the shadow (didModifyRange), a compute kernel
// reads the VRAM copy and writes another Managed buffer, and the result is copied back (synchronizeResource).
// Exercises both large Managed buffers (> 4 MiB: the driver's imported host shadow) and small pooled ones.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdint.h>
#include <time.h>
static double now_ms(void){ struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec*1000.0+t.tv_nsec/1e6; }
static int bad = 0;
static void ok(const char *w){ printf("PASS %s\n", w); }
static void fail(const char *w){ printf("FAIL %s\n", w); bad++; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
static uint32_t pat(uint32_t i) { return (i * 2654435761u) ^ 0x12345678u; }
static int run_round(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLComputePipelineState> pso, NSUInteger nwords, const char *label, double *tmake) {
    const NSUInteger bytes = nwords * sizeof(uint32_t);
    double t0 = now_ms();
    id<MTLBuffer> a = [dev newBufferWithLength:bytes options:MTLResourceStorageModeManaged];
    double t1 = now_ms();
    id<MTLBuffer> b = [dev newBufferWithLength:bytes options:MTLResourceStorageModeManaged];
    double t2 = now_ms();
    if (tmake) { tmake[0] = t1 - t0; tmake[1] = t2 - t1; }
    if (!a || !b) { fail(label); return 1; }
    uint32_t *pa = (uint32_t *)[a contents], *pb = (uint32_t *)[b contents];
    if (!pa || !pb) { fail(label); return 1; }
    for (NSUInteger i = 0; i < nwords; i++) pa[i] = pat((uint32_t)i);
    for (NSUInteger i = 0; i < nwords; i++) pb[i] = 0;
    [a didModifyRange:NSMakeRange(0, bytes)];
    [b didModifyRange:NSMakeRange(0, bytes)];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:pso];
    [ce setBuffer:a offset:0 atIndex:0];
    [ce setBuffer:b offset:0 atIndex:1];
    uint32_t mask = 0xA5A5A5A5u;
    [ce setBytes:&mask length:sizeof mask atIndex:2];
    [ce dispatchThreadgroups:MTLSizeMake((nwords + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be synchronizeResource:b];
    [be endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) {
        printf("command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
        fail(label); return 1;
    }
    uint32_t *rb = (uint32_t *)[b contents];
    NSUInteger mism = 0;
    for (NSUInteger i = 0; i < nwords; i++) if (rb[i] != (pat((uint32_t)i) ^ 0xA5A5A5A5u)) mism++;
    printf("%s: %lu words, creation %.1f + %.1f ms, mismatches %lu\n", label, (unsigned long)nwords, t1 - t0, t2 - t1, (unsigned long)mism);
    if (mism == 0) ok(label); else fail(label);
    return mism != 0;
}
int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVIDIA/NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("newCommandQueue failed\nRESULT FAIL\n"); return 2; }
        const char *src = "#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void xorf(device const uint *a [[buffer(0)]], device uint *b [[buffer(1)]], constant uint &mask [[buffer(2)]], uint i [[thread_position_in_grid]]) { b[i] = a[i] ^ mask; }\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        if (!lib) { printf("newLibraryWithSource failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"xorf"];
        id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        if (!pso) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        run_round(dev, q, pso, 8u << 20, "managed-32MiB", NULL);
        run_round(dev, q, pso, 16u << 10, "managed-64KiB", NULL);
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
