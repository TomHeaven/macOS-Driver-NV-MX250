// Buffer-pool block probe: exercises the driver's host buffer-pool block sizing through ordinary Metal API.
// Building a first compute pipeline creates the 256-byte descriptor dummy, which creates the first host buffer-pool
// block; with the adaptive default that block is 1 MiB (previously 32 MiB). In "prebuf" mode a 1 MiB Managed buffer
// (pooled: its shadow is <= NVMTL_POOL_MAX) is created BEFORE the first pipeline, so its 1 MiB request sizes the first
// block (4x = 4 MiB). A 64 KiB Managed round trip (CPU -> didModifyRange -> compute kernel -> GPU -> synchronizeResource)
// proves pooled buffers still hold and transfer data in every mode.
// In "grow" mode five 256 KiB Managed buffers are created after the first pipeline: their pooled shadows outgrow the
// 1 MiB first block and open a second block, which the adaptive default sizes at 2x the largest block (2 MiB) instead
// of the fixed 32 MiB (NVMTL_POOL_GROW=0 control). The kernel reads the buffer in the newest block and writes the
// first buffer, and the host verifies all 65536 output words.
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
static uint32_t pat(uint32_t i) { return (i * 2654435761u) ^ 0x9e3779b9u; }
int main(int argc, char **argv) {
    int prebuf = argc > 1 && !strcmp(argv[1], "prebuf");
    int grow = argc > 1 && !strcmp(argv[1], "grow");
    @autoreleasepool {
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVIDIA/NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s mode: %s\n", [[dev name] UTF8String], prebuf ? "prebuf" : grow ? "grow" : "default");
        id<MTLBuffer> pre = nil;
        if (prebuf) {
            double a = now_ms();
            pre = [dev newBufferWithLength:(1u << 20) options:MTLResourceStorageModeManaged];
            double z = now_ms();
            printf("prebuf 1MiB Managed creation %.1f ms (%s)\n", z - a, pre ? "ok" : "nil");
            if (!pre) fail("prebuf-1MiB");
            if (pre) ok("prebuf-1MiB");
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("newCommandQueue failed\nRESULT FAIL\n"); return 2; }
        const char *src = "#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void xorf(device const uint *a [[buffer(0)]], device uint *b [[buffer(1)]], constant uint &mask [[buffer(2)]], uint i [[thread_position_in_grid]]) { b[i] = a[i] ^ mask; }\n";
        NSError *err = nil;
        double l0 = now_ms();
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        double l1 = now_ms();
        if (!lib) { printf("newLibraryWithSource failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"xorf"];
        double p0 = now_ms();
        id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        double p1 = now_ms();
        printf("first pipeline creation %.1f ms (library %.1f ms)\n", p1 - p0, l1 - l0);
        if (!pso) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        if (grow) {
            const NSUInteger gwords = 65536;   // 256 KiB Managed per buffer: pooled shadows outgrow the 1 MiB first block
            const NSUInteger gbytes = gwords * sizeof(uint32_t);
            id<MTLBuffer> g[5];
            for (int k = 0; k < 5; k++) {
                g[k] = [dev newBufferWithLength:gbytes options:MTLResourceStorageModeManaged];
                if (!g[k]) { fail("grow-5x256KiB"); printf("RESULT FAIL\n"); return 1; }
            }
            uint32_t *p4 = (uint32_t *)[g[4] contents], *p0 = (uint32_t *)[g[0] contents];
            if (!p4 || !p0) { fail("grow-5x256KiB-contents"); printf("RESULT FAIL\n"); return 1; }
            for (NSUInteger i = 0; i < gwords; i++) { p4[i] = pat((uint32_t)i); p0[i] = 0; }
            [g[4] didModifyRange:NSMakeRange(0, gbytes)];
            [g[0] didModifyRange:NSMakeRange(0, gbytes)];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce setBuffer:g[4] offset:0 atIndex:0];
            [ce setBuffer:g[0] offset:0 atIndex:1];
            uint32_t mask = 0x5A5A5A5Au;
            [ce setBytes:&mask length:sizeof mask atIndex:2];
            [ce dispatchThreadgroups:MTLSizeMake((gwords + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding];
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be synchronizeResource:g[0]];
            [be endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if ([cb status] != MTLCommandBufferStatusCompleted) {
                printf("command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
                fail("grow-5x256KiB-command-buffer"); printf("RESULT FAIL\n"); return 1;
            }
            uint32_t *r0 = (uint32_t *)[g[0] contents];
            NSUInteger mism = 0;
            if (r0) for (NSUInteger i = 0; i < gwords; i++) if (r0[i] != (pat((uint32_t)i) ^ mask)) mism++;
            printf("grow-5x256KiB: 5 buffers across blocks, %lu words, mismatches %lu\n", (unsigned long)gwords, (unsigned long)mism);
            if (r0 && mism == 0) ok("grow-5x256KiB"); else fail("grow-5x256KiB");
            printf("RESULT %s\n", bad ? "FAIL" : "OK");
            return bad ? 1 : 0;
        }
        const NSUInteger nwords = 16u << 10;   // 64 KiB > 0 and <= 4 MiB: pooled shadow
        const NSUInteger bytes = nwords * sizeof(uint32_t);
        double a0 = now_ms();
        id<MTLBuffer> a = [dev newBufferWithLength:bytes options:MTLResourceStorageModeManaged];
        double a1 = now_ms();
        id<MTLBuffer> b = [dev newBufferWithLength:bytes options:MTLResourceStorageModeManaged];
        double a2 = now_ms();
        printf("pooled 64KiB Managed creation %.2f + %.2f ms\n", a1 - a0, a2 - a1);
        if (!a || !b) { fail("pooled-64KiB"); printf("RESULT FAIL\n"); return 1; }
        uint32_t *pa = (uint32_t *)[a contents], *pb = (uint32_t *)[b contents];
        if (!pa || !pb) { fail("pooled-64KiB-contents"); printf("RESULT FAIL\n"); return 1; }
        for (NSUInteger i = 0; i < nwords; i++) { pa[i] = pat((uint32_t)i); pb[i] = 0; }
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
            fail("pooled-64KiB-command-buffer"); printf("RESULT FAIL\n"); return 1;
        }
        uint32_t *rb = (uint32_t *)[b contents];
        NSUInteger mism = 0;
        for (NSUInteger i = 0; i < nwords; i++) if (rb[i] != (pat((uint32_t)i) ^ 0xA5A5A5A5u)) mism++;
        printf("pooled-64KiB: %lu words, mismatches %lu\n", (unsigned long)nwords, (unsigned long)mism);
        if (mism == 0) ok("pooled-64KiB"); else fail("pooled-64KiB");
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
