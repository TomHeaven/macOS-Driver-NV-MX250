// Compute encoder threadgroup-memory / variant-key probe (normal Metal API only, no root).
// Exercises setThreadgroupMemoryLength:atIndex: and the per-encoder specialization variant path:
//   - a kernel that uses threadgroup memory ([[threadgroup(0)]]) is dispatched with several sizes (distinct
//     translated variants), then with a cached size again (variant cache hit via the cheap threadgroup-only key);
//   - the threadgroup length is cleared to 0 and a plain kernel is dispatched on the same encoder state;
//   - a Geekbench-like encoder loop (fresh command buffer + encoder per dispatch, setThreadgroupMemoryLength
//     before every dispatch) times the setter and the dispatch call so the test can compare host cost.
// The plugin used to store threadgroup lengths in an NSMutableDictionary keyed by @(i).stringValue and to build
// the variant key with NSJSONSerialization on the first dispatch of every encoder.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static int bad = 0;
static void fail(const char *w) { printf("FAIL %s\n", w); fflush(stdout); bad++; }
static void ok(const char *w) { printf("PASS %s\n", w); fflush(stdout); }

static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
static uint32_t expect_out(uint32_t gid, uint32_t tid, uint32_t n) {
    uint32_t a = gid * 1000u + ((tid + 5u) % n) * 7u + 3u;
    uint32_t b = gid * 1000u + tid * 7u + 3u;
    return a + b;
}
static int verify_case(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLComputePipelineState> pso, id<MTLBuffer> out,
                       uint32_t n, uint32_t gid_count, uint32_t *mism_out) {
    uint32_t nv = n;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:pso];
    [ce setBuffer:out offset:0 atIndex:0];
    [ce setBytes:&nv length:4 atIndex:1];
    [ce setThreadgroupMemoryLength:(NSUInteger)n * 4 atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(gid_count, 1, 1) threadsPerThreadgroup:MTLSizeMake(n, 1, 1)];
    [ce endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) { fail("case command buffer did not complete"); return 1; }
    uint32_t mism = 0;
    const uint32_t *o = (const uint32_t *)out.contents;
    for (uint32_t g = 0; g < gid_count; g++) for (uint32_t t = 0; t < n; t++) {
        uint32_t want = expect_out(g, t, n);
        if (o[g * 1024u + t] != want) mism++;
    }
    *mism_out = mism;
    return 0;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("no command queue\nRESULT FAIL\n"); return 2; }
        const char *src =
            "#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void tgprobe(device uint *out [[buffer(0)]], constant uint &n [[buffer(1)]],\n"
            "                    threadgroup uint *tg [[threadgroup(0)]],\n"
            "                    uint tid [[thread_position_in_threadgroup]], uint gid [[threadgroup_position_in_grid]]) {\n"
            "    if (tid < n) tg[tid] = gid * 1000u + tid * 7u + 3u;\n"
            "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
            "    if (tid < n) { uint u = (tid + 5u) % n; out[gid * 1024u + tid] = tg[u] + tg[tid]; }\n"
            "}\n"
            "kernel void plain(device uint *out [[buffer(0)]], constant uint &v [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
            "    out[i] = v + i * 2u;\n"
            "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        if (!lib) { printf("newLibraryWithSource failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"tgprobe"];
        id<MTLFunction> fnp = [lib newFunctionWithName:@"plain"];
        id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        id<MTLComputePipelineState> psop = fnp ? [dev newComputePipelineStateWithFunction:fnp error:&err] : nil;
        if (!pso || !psop) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLBuffer> out = [dev newBufferWithLength:16 * 1024 * 4 options:MTLResourceStorageModeShared];
        if (!out) { printf("out buffer failed\nRESULT FAIL\n"); return 2; }

        double c0 = now_ms();
        uint32_t m64 = 0, m128 = 0, m64b = 0, m300 = 0;
        if (verify_case(dev, q, pso, out, 64, 8, &m64)) { printf("RESULT FAIL\n"); return 3; }
        double c1 = now_ms();
        if (verify_case(dev, q, pso, out, 128, 4, &m128)) { printf("RESULT FAIL\n"); return 3; }
        double c2 = now_ms();
        if (verify_case(dev, q, pso, out, 64, 8, &m64b)) { printf("RESULT FAIL\n"); return 3; }
        double c3 = now_ms();
        if (verify_case(dev, q, pso, out, 300, 2, &m300)) { printf("RESULT FAIL\n"); return 3; }
        double c4 = now_ms();
        if (m64 || m128 || m64b || m300) { printf("FAIL tgmem results: mism 64=%u 128=%u 64b=%u 300=%u\n", m64, m128, m64b, m300); bad++; }
        else ok("threadgroup-memory results");
        printf("variants: first_ms=%.1f second_ms=%.1f cached_ms=%.1f third_ms=%.1f\n", c1 - c0, c2 - c1, c3 - c2, c4 - c3);

        // Clear the threadgroup length (0) and dispatch a kernel that does not use threadgroup memory on the same encoder.
        {
            uint32_t v = 40;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:psop];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce setBytes:&v length:4 atIndex:1];
            [ce setThreadgroupMemoryLength:256 atIndex:0];
            [ce setThreadgroupMemoryLength:0 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            uint32_t pm = 0;
            const uint32_t *o = (const uint32_t *)out.contents;
            for (uint32_t i = 0; i < 256; i++) if (o[i] != v + i * 2u) pm++;
            if (pm || [cb status] != MTLCommandBufferStatusCompleted) { printf("FAIL tgmem clear + plain kernel mism=%u\n", pm); bad++; }
            else ok("tgmem-clear-plain");
        }

        // Out-of-range threadgroup index (outside the translator's 32 windows): ignored by the plugin, the kernel
        // must still run. The plugin logs the ignore once.
        {
            uint32_t v = 7;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:psop];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce setBytes:&v length:4 atIndex:1];
            [ce setThreadgroupMemoryLength:64 atIndex:40];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            uint32_t pm = 0;
            const uint32_t *o = (const uint32_t *)out.contents;
            for (uint32_t i = 0; i < 256; i++) if (o[i] != v + i * 2u) pm++;
            if (pm || [cb status] != MTLCommandBufferStatusCompleted) { printf("FAIL tgmem-oob-index mism=%u\n", pm); bad++; }
            else ok("tgmem-oob-index");
        }

        // Geekbench-like encoder loop: fresh command buffer + encoder per dispatch, threadgroup length set before
        // every dispatch (alternating 64 and 128 threads would need two outputs; one fixed size is the per-encoder
        // first-dispatch pattern that used to run NSJSONSerialization before the variant lookup).
        const int N = argc > 1 ? atoi(argv[1]) : 1200;
        const uint32_t n = 128;
        uint64_t tg_ns = 0, disp_ns = 0, enc_ns = 0, cb_ns = 0, commit_ns = 0, wait_ns = 0;
        double l0 = now_ms();
        for (int k = 0; k < N; k++) {
            uint32_t nv = n;
            uint64_t t = now_ns();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            cb_ns += now_ns() - t;
            t = now_ns();
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            enc_ns += now_ns() - t;
            [ce setComputePipelineState:pso];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce setBytes:&nv length:4 atIndex:1];
            t = now_ns();
            [ce setThreadgroupMemoryLength:(NSUInteger)n * 4 atIndex:0];
            tg_ns += now_ns() - t;
            t = now_ns();
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(n, 1, 1)];
            disp_ns += now_ns() - t;
            [ce endEncoding];
            t = now_ns();
            [cb commit];
            commit_ns += now_ns() - t;
            t = now_ns(); [cb waitUntilCompleted]; wait_ns += now_ns() - t;
        }
        double l1 = now_ms();
        double tg_us = tg_ns / 1e3 / N, disp_us = disp_ns / 1e3 / N, enc_us = enc_ns / 1e3 / N, cb_us = cb_ns / 1e3 / N;
        double commit_us = commit_ns / 1e3 / N, wait_us = wait_ns / 1e3 / N;
        printf("LOOP n=%d total_ms=%.2f cb_us=%.2f enc_us=%.2f tgmem_mean_us=%.2f dispatch_mean_us=%.2f commit_us=%.2f wait_us=%.2f\n",
               N, l1 - l0, cb_us, enc_us, tg_us, disp_us, commit_us, wait_us);
        // Final result: the last dispatch of the loop wrote out[0..n-1] with gid 0.
        {
            uint32_t lm = 0;
            const uint32_t *o = (const uint32_t *)out.contents;
            for (uint32_t th = 0; th < n; th++) if (o[th] != expect_out(0, th, n)) lm++;
            if (lm) { printf("FAIL loop result mism=%u\n", lm); bad++; }
            else ok("loop-result");
        }
        printf("%s\n", bad ? "RESULT FAIL" : "RESULT OK");
        return bad ? 1 : 0;
    }
}
