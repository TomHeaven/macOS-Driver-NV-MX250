// Fence-wait latency probe (normal Metal API only, no root).
// Each iteration submits a ~15 ms compute kernel on its own command buffer and waits with waitUntilCompleted. The
// probe compares the command buffer's GPU end time (GPUEndTime, a GPU timestamp written before the postamble) with
// the wall-clock time waitUntilCompleted returns: the difference ("post") is the driver's GPU-tail + fence-poll +
// wake latency. NVK's wait back-off polls with usleep by default; on macOS the timer granularity is milliseconds
// (usleep(50) median ~0.8 ms / max ~3.6 ms, usleep(200) median ~10 ms), so fences wake late. NVRM_WAIT_SPIN_MS
// (default 100) makes the wait yield-poll for short waits; NVRM_WAIT_SPIN_MS=0 restores the old usleep tiers.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <time.h>
#include <mach/mach_time.h>
static mach_timebase_info_data_t tb;
static double mach_ms(void) { return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6; }
static int dcmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y ? 1 : 0; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GPU108"].location != NSNotFound || [n rangeOfString:@"GP108"].location != NSNotFound) return d;
    }
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        mach_timebase_info(&tb);
        const int N = argc > 1 ? atoi(argv[1]) : 40;
        const int iters = argc > 2 ? atoi(argv[2]) : 100;
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("FENCEWAIT error=no-nv-device\n"); return 2; }
        NSString *src = [NSString stringWithFormat:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "kernel void heavy(device uint *b [[buffer(0)]], device const float *a [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {\n"
             "  float s = 0; for (int k = 0; k < %d; k++) { s = fma(s, 1.000001f, a[k & 1023]); } b[(gid.y * 2576u + gid.x) & 4095u] = (s > 0.0f) ? 0x5a5a5a5au : 0u;\n}\n", iters];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"heavy"] : nil;
        id<MTLComputePipelineState> ps = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
        if (!ps) { printf("FENCEWAIT error=pipeline\n"); return 2; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLBuffer> out = [dev newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> in = [dev newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
        if (!out || !in || ![out contents] || ![in contents]) { printf("FENCEWAIT error=buffers\n"); return 2; }
        float *pa = (float *)[in contents];
        for (int k = 0; k < 1024; k++) pa[k] = 1.0f;
        uint32_t *pb = (uint32_t *)[out contents];
        for (int k = 0; k < 4096; k++) pb[k] = 0;
        const uint32_t expect = 0x5a5a5a5au;
        MTLSize grid = MTLSizeMake((2576 + 15) / 16, (3872 + 7) / 8, 1), tg = MTLSizeMake(16, 8, 1);
        double m0 = mach_ms(); struct timespec ts0; clock_gettime(CLOCK_MONOTONIC_RAW, &ts0);
        double c0 = ts0.tv_sec * 1000.0 + ts0.tv_nsec / 1e6, clkoff = m0 - c0;
        for (int i = 0; i < 3; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:ps]; [e setBuffer:out offset:0 atIndex:0]; [e setBuffer:in offset:0 atIndex:1];
            [e dispatchThreadgroups:grid threadsPerThreadgroup:tg]; [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        }
        double *pre = malloc(N * sizeof(double)), *gpu = malloc(N * sizeof(double)), *post = malloc(N * sizeof(double)), *wall = malloc(N * sizeof(double));
        double *ovh = malloc(N * sizeof(double));
        int bad_cb = 0;
        for (int i = 0; i < N; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:ps]; [e setBuffer:out offset:0 atIndex:0]; [e setBuffer:in offset:0 atIndex:1];
            [e dispatchThreadgroups:grid threadsPerThreadgroup:tg]; [e endEncoding];
            double tc = mach_ms(); [cb commit];
            [cb waitUntilCompleted]; double tw = mach_ms();
            if (cb.status != MTLCommandBufferStatusCompleted || cb.error) bad_cb++;
            double gs = ([cb GPUStartTime] * 1000.0) + clkoff, ge = ([cb GPUEndTime] * 1000.0) + clkoff;
            pre[i] = gs - tc; gpu[i] = ge - gs; post[i] = tw - ge; wall[i] = tw - tc;
            /* wall minus the GPU span of the SAME iteration: the CPU-side non-GPU time of a submission (commit prologue +
               driver/fence wake). Unlike wall_mean it cancels GPU clock/thermal drift between the two modes. */
            ovh[i] = wall[i] - gpu[i];
        }
        int mism = 0;
        for (int k = 0; k < 4096; k++) if (pb[k] != expect) mism++;
        double gpu_mean_val = 0, post_mean = 0, wall_m = 0, ovh_mean = 0;
        for (int i = 0; i < N; i++) { gpu_mean_val += gpu[i]; post_mean += post[i]; wall_m += wall[i]; ovh_mean += ovh[i]; }
        gpu_mean_val /= N; post_mean /= N; wall_m /= N; ovh_mean /= N;
        qsort(pre, N, sizeof(double), dcmp); qsort(gpu, N, sizeof(double), dcmp); qsort(post, N, sizeof(double), dcmp); qsort(wall, N, sizeof(double), dcmp); qsort(ovh, N, sizeof(double), dcmp);
        int verify_ok = (bad_cb == 0 && mism == 0);
        printf("FENCEWAIT gpu_med=%.2f gpu_mean=%.2f pre_med=%.2f post_med=%.2f post_p90=%.2f post_mean=%.2f post_max=%.2f wall_med=%.2f wall_mean=%.2f ovh_med=%.2f ovh_mean=%.2f expect=%u mism=%d bad_cb=%d verify=%s\n",
               gpu[N / 2], gpu_mean_val, pre[N / 2], post[N / 2], post[(int)(N * 0.9)], post_mean, post[N - 1], wall[N / 2], wall_m, ovh[N / 2], ovh_mean,
               expect, mism, bad_cb, verify_ok ? "ok" : "bad");
        printf("RESULT %s\n", verify_ok ? "OK" : "FAIL");
        return verify_ok ? 0 : 3;
    }
}
