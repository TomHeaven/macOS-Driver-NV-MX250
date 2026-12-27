// Descriptor-pool sizing probe: exercises the driver's first descriptor-pool size and on-demand growth through normal
// Metal API. The first compute pipeline creates the first pool (adaptive default: 256 sets; NVMTL_DESC_POOL_GROW=0
// control: 4096 sets). One compute command buffer then records 1000 dispatches whose buffer binding changes every
// time (a different output slice offset and constant seed), so each dispatch takes a fresh descriptor set (the
// plugin's per-dispatch snapshot); all 1000 sets are live until the command buffer retires.
// NVK sizes a descriptor pool by bytes, not by maxSets (maxSets only adds per-set alignment padding), so the 256-set
// pool 0 holds ~600 sets and a 300-dispatch probe never left pool 0; 1000 dispatches exceed it reliably. With the
// adaptive default pool 1 opens with 512 sets (768 total); with the control everything fits in pool 0 (4096) and no
// pool 1 is opened. Every dispatch writes its own 64-word slice from its own seed, and the host verifies all 64000
// words.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static int bad = 0;
static void ok(const char *w) { printf("PASS %s\n", w); }
static void fail(const char *w) { printf("FAIL %s\n", w); bad++; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
int main(int argc, char **argv) {
    (void)argc; (void)argv;
    @autoreleasepool {
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVIDIA/NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("newCommandQueue failed\nRESULT FAIL\n"); return 2; }
        const char *src = "#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void fill(device uint *out [[buffer(0)]], constant uint &seed [[buffer(1)]], uint i [[thread_position_in_grid]]) { out[i] = i * 3u + seed; }\n";
        NSError *err = nil;
        double l0 = now_ms();
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        double l1 = now_ms();
        if (!lib) { printf("newLibraryWithSource failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"fill"];
        double p0 = now_ms();
        id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        double p1 = now_ms();
        printf("first pipeline creation %.1f ms (library %.1f ms)\n", p1 - p0, l1 - l0);
        if (!pso) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        const int ndisp = 1000;
        const NSUInteger words_per_disp = 64, disp_bytes = words_per_disp * sizeof(uint32_t);
        id<MTLBuffer> out = [dev newBufferWithLength:(NSUInteger)ndisp * disp_bytes options:MTLResourceStorageModeShared];
        if (!out) { fail("dispatches-1000"); printf("RESULT FAIL\n"); return 1; }
        uint32_t *p = (uint32_t *)[out contents];
        if (p) memset(p, 0, (NSUInteger)ndisp * disp_bytes);
        id<MTLCommandBuffer> cb = [q commandBuffer];
        if (!cb) { fail("dispatches-1000-command-buffer"); printf("RESULT FAIL\n"); return 1; }
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        double e0 = now_ms();
        for (int k = 0; k < ndisp; k++) {
            [ce setComputePipelineState:pso];
            [ce setBuffer:out offset:(NSUInteger)k * disp_bytes atIndex:0];
            uint32_t seed = 0x5000u + (uint32_t)k;
            [ce setBytes:&seed length:sizeof seed atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(words_per_disp, 1, 1)];
        }
        [ce endEncoding];
        double e1 = now_ms();
        printf("encoded %d dispatches (%d descriptor sets live) in %.1f ms\n", ndisp, ndisp, e1 - e0);
        [cb commit];
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            printf("command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
            fail("dispatches-1000-command-buffer"); printf("RESULT FAIL\n"); return 1;
        }
        NSUInteger mism = 0;
        const uint32_t *r = (const uint32_t *)[out contents];
        if (!r) { fail("dispatches-1000"); printf("RESULT FAIL\n"); return 1; }
        for (int k = 0; k < ndisp; k++) {
            const uint32_t seed = 0x5000u + (uint32_t)k;
            for (NSUInteger i = 0; i < words_per_disp; i++)
                if (r[(NSUInteger)k * words_per_disp + i] != (uint32_t)i * 3u + seed) mism++;
        }
        printf("dispatches-1000: %d dispatches, %lu words, mismatches %lu\n",
               ndisp, (unsigned long)((NSUInteger)ndisp * words_per_disp), (unsigned long)mism);
        if (mism == 0) ok("dispatches-1000"); else fail("dispatches-1000");
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
