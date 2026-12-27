// Indirect compute probe (normal Metal API only, no root).
// Exercises the compute indirect paths of MTLComputeCommandEncoder and MTLIndirectCommandBuffer:
//   indirect grid:  dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup: with the
//                   MTLDispatchThreadgroupsIndirectArguments grid written on the CPU (offset 0 and 4), written by a
//                   GPU kernel in the same encoder, and a zero grid (nothing runs);
//   direct threads: dispatchThreads:threadsPerThreadgroup: with a grid that is not a multiple of the threadgroup;
//   ICB replay:     CPU-recorded MTLIndirectComputeCommand compute commands through executeCommandsInBuffer:withRange:
//                   with per-command kernel buffers (inheritBuffers=NO) and encoder-inherited buffers
//                   (inheritBuffers=YES), resetWithRange, concurrentDispatchThreadgroups, concurrentDispatchThreads
//                   (non-multiple grid: threads outside the grid must not run), and per-command threadgroup memory
//                   lengths (setThreadgroupMemoryLength:atIndex:) for a kernel using [[threadgroup(0)]];
//   ICB range:      executeCommandsInBuffer:indirectBuffer:indirectBufferOffset: with the execution range on the CPU
//                   (offset 8) and written by a GPU kernel (offset 8): only the commands inside the range run.
// The probe selects the NVMTL device by default; pass "intel" to run against the Intel iGPU as a reference.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static int g_pass = 0, g_fail = 0;
static void report(const char *name, int ok, const char *fmt, ...) {
    char b[512]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
    printf("CASE %s status=%s %s\n", name, ok ? "PASS" : "FAIL", b);
    fflush(stdout);
    if (ok) g_pass++; else g_fail++;
}
static id<MTLDevice> pick_dev(const char *which) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if (!strcmp(which, "intel")) {
            if ([n rangeOfString:@"Intel"].location != NSNotFound || [n rangeOfString:@"Iris"].location != NSNotFound) return d;
        } else {
            if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
                [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
        }
    }
    return nil;
}
static BOOL run_cb(id<MTLCommandQueue> q, void (^enc)(id<MTLCommandBuffer> cb)) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    enc(cb);
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted)
        printf("cb status=%ld err=%s\n", (long)[cb status], cb.error ? [[cb.error localizedDescription] UTF8String] : "(none)");
    return [cb status] == MTLCommandBufferStatusCompleted;
}
static void fill_u32(id<MTLBuffer> b, uint32_t v, size_t n) {
    uint32_t *p = (uint32_t *)b.contents; for (size_t i = 0; i < n; i++) p[i] = v;
}
static uint32_t tgmem_expect(uint32_t g, uint32_t t, uint32_t n) {
    return (g * 1000u + ((t + 5u) % n) * 7u + 3u) + (g * 1000u + t * 7u + 3u);
}
// out[lin] == base + lin and out[512 + lin*3 + 0..2] == gsz for x < NX && y < NY; sentinel everywhere else.
static void check_mark(const uint32_t *o, uint32_t base, uint32_t NX, uint32_t NY, uint32_t NZ, uint32_t gx, uint32_t gy, uint32_t gz,
                       uint32_t *mism, uint32_t *gsbad) {
    *mism = 0; *gsbad = 0;
    for (uint32_t y = 0; y < 16; y++) for (uint32_t x = 0; x < 16; x++) {
        uint32_t lin = x + y * 16u;
        if (x < NX && y < NY) {
            if (o[lin] != base + lin) (*mism)++;
            if (o[512 + lin * 3] != gx || o[512 + lin * 3 + 1] != gy || o[512 + lin * 3 + 2] != gz) (*gsbad)++;
        } else if (o[lin] != 0xFFFFFFFFu) (*mism)++;
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        const char *which = argc > 1 ? argv[1] : "nvmtl";
        id<MTLDevice> dev = pick_dev(which);
        if (!dev) { printf("no %s device\nRESULT FAIL\n", which); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("no command queue\nRESULT FAIL\n"); return 2; }
        const char *src =
            "#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void mark(device uint *out [[buffer(0)]], constant uint &base [[buffer(1)]],\n"
            "                 uint3 gid [[thread_position_in_grid]], uint3 gsz [[threads_per_grid]]) {\n"
            "  uint lin = gid.x + gid.y * 16u + gid.z * 64u;\n"
            "  out[lin] = base + lin;\n"
            "  out[512 + lin * 3u + 0u] = gsz.x; out[512 + lin * 3u + 1u] = gsz.y; out[512 + lin * 3u + 2u] = gsz.z;\n"
            "}\n"
            "struct GridVals { uint x, y, z; };\n"
            "kernel void write_grid(device uint *g [[buffer(0)]], constant GridVals &v [[buffer(1)]], uint tid [[thread_position_in_grid]]) {\n"
            "  if (tid == 0) { g[0] = v.x; g[1] = v.y; g[2] = v.z; }\n"
            "}\n"
            "kernel void write_range(device uint *g [[buffer(0)]], uint tid [[thread_position_in_grid]]) {\n"
            "  if (tid == 0) { g[0] = 2u; g[1] = 1u; }\n"
            "}\n"
            "kernel void tgprobe(device uint *out [[buffer(0)]], constant uint &n [[buffer(1)]],\n"
            "                    threadgroup uint *tg [[threadgroup(0)]],\n"
            "                    uint tid [[thread_position_in_threadgroup]], uint gid [[threadgroup_position_in_grid]]) {\n"
            "  if (tid < n) tg[tid] = gid * 1000u + tid * 7u + 3u;\n"
            "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
            "  if (tid < n) { uint u = (tid + 5u) % n; out[gid * 1024u + tid] = tg[u] + tg[tid]; }\n"
            "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        if (!lib) { printf("library failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fmark = [lib newFunctionWithName:@"mark"];
        id<MTLFunction> fwgrid = [lib newFunctionWithName:@"write_grid"];
        id<MTLFunction> fwrange = [lib newFunctionWithName:@"write_range"];
        id<MTLFunction> ftg = [lib newFunctionWithName:@"tgprobe"];
        id<MTLComputePipelineState> pmark = [dev newComputePipelineStateWithFunction:fmark error:&err];
        id<MTLComputePipelineState> pwgrid = [dev newComputePipelineStateWithFunction:fwgrid error:&err];
        id<MTLComputePipelineState> pwrange = [dev newComputePipelineStateWithFunction:fwrange error:&err];
        if (!pmark || !pwgrid || !pwrange) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLBuffer> out = [dev newBufferWithLength:16 * 1024 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> grid = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> rng = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ba = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        if (!out || !grid || !rng || !ba) { printf("buffer failed\nRESULT FAIL\n"); return 2; }

        // ---- 1. dispatchThreadgroupsWithIndirectBuffer: CPU-written grid at offset 0 and 4 ----
        for (int off_case = 0; off_case < 2; off_case++) {
            NSUInteger off = off_case ? 4 : 0;
            fill_u32(out, 0xFFFFFFFFu, 16 * 1024);
            fill_u32(grid, 0xA5A5A5A5u, 16);
            uint32_t *gp = (uint32_t *)((uint8_t *)grid.contents + off);
            gp[0] = 3; gp[1] = 2; gp[2] = 1;
            uint32_t b0 = 1000;
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce setComputePipelineState:pmark];
                [ce setBuffer:out offset:0 atIndex:0];
                [ce setBytes:&b0 length:4 atIndex:1];
                [ce dispatchThreadgroupsWithIndirectBuffer:grid indirectBufferOffset:off threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
                [ce endEncoding];
            });
            uint32_t mism = 0, gsbad = 0;
            check_mark((const uint32_t *)out.contents, b0, 12, 4, 1, 12, 4, 1, &mism, &gsbad);
            char nm[64]; snprintf(nm, sizeof nm, "indirect_grid_cpu_off%lu", (unsigned long)off);
            report(nm, ok && mism == 0 && gsbad == 0, "cb=%d mism=%u gridsize_bad=%u", ok, mism, gsbad);
        }

        // ---- 2. dispatchThreadgroupsWithIndirectBuffer: grid written by a GPU kernel in the same encoder ----
        {
            fill_u32(out, 0xFFFFFFFFu, 16 * 1024);
            fill_u32(grid, 0xA5A5A5A5u, 16);
            uint32_t b0 = 2000;
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce setComputePipelineState:pwgrid];
                [ce setBuffer:grid offset:0 atIndex:0];
                uint32_t vals[3] = { 2, 2, 1 };
                [ce setBytes:vals length:12 atIndex:1];
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
                [ce setComputePipelineState:pmark];
                [ce setBuffer:out offset:0 atIndex:0];
                [ce setBytes:&b0 length:4 atIndex:1];
                [ce dispatchThreadgroupsWithIndirectBuffer:grid indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
                [ce endEncoding];
            });
            uint32_t mism = 0, gsbad = 0;
            check_mark((const uint32_t *)out.contents, b0, 8, 4, 1, 8, 4, 1, &mism, &gsbad);
            report("indirect_grid_gpu", ok && mism == 0 && gsbad == 0, "cb=%d mism=%u gridsize_bad=%u", ok, mism, gsbad);
        }

        // ---- 3. zero grid indirect dispatch runs nothing ----
        {
            fill_u32(out, 0xFFFFFFFFu, 16 * 1024);
            fill_u32(grid, 0xA5A5A5A5u, 16);
            ((uint32_t *)grid.contents)[0] = 0; ((uint32_t *)grid.contents)[1] = 2; ((uint32_t *)grid.contents)[2] = 1;
            uint32_t b0 = 3000;
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce setComputePipelineState:pmark];
                [ce setBuffer:out offset:0 atIndex:0];
                [ce setBytes:&b0 length:4 atIndex:1];
                [ce dispatchThreadgroupsWithIndirectBuffer:grid indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
                [ce endEncoding];
            });
            uint32_t touched = 0;
            const uint32_t *o = (const uint32_t *)out.contents;
            for (uint32_t i = 0; i < 1024; i++) if (o[i] != 0xFFFFFFFFu) touched++;
            report("indirect_grid_zero", ok && touched == 0, "cb=%d touched=%u", ok, touched);
        }

        // ---- 4. direct dispatchThreads: non-multiple grid does not run extra threads ----
        {
            fill_u32(out, 0xFFFFFFFFu, 16 * 1024);
            uint32_t b0 = 3500;
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce setComputePipelineState:pmark];
                [ce setBuffer:out offset:0 atIndex:0];
                [ce setBytes:&b0 length:4 atIndex:1];
                [ce dispatchThreads:MTLSizeMake(5, 3, 1) threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
                [ce endEncoding];
            });
            uint32_t mism = 0, gsbad = 0;
            check_mark((const uint32_t *)out.contents, b0, 5, 3, 1, 5, 3, 1, &mism, &gsbad);
            report("direct_threads", ok && mism == 0 && gsbad == 0, "cb=%d mism=%u gridsize_bad=%u", ok, mism, gsbad);
        }

        // ---- ICB setup ----
        MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
        pd.computeFunction = fmark;
        pd.supportIndirectCommandBuffers = YES;
        id<MTLComputePipelineState> pmarkI = [dev newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&err];
        pd.computeFunction = ftg;
        id<MTLComputePipelineState> ptgI = [dev newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&err];
        if (!pmarkI || !ptgI) { printf("ICB pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        MTLIndirectCommandBufferDescriptor *idsc = [MTLIndirectCommandBufferDescriptor new];
        idsc.commandTypes = MTLIndirectCommandTypeConcurrentDispatch | MTLIndirectCommandTypeConcurrentDispatchThreads;
        idsc.inheritPipelineState = NO;
        idsc.inheritBuffers = NO;
        idsc.maxKernelBufferBindCount = 4;
        if (@available(macOS 14.0, *)) idsc.maxKernelThreadgroupMemoryBindCount = 4;
        id<MTLIndirectCommandBuffer> icb = [dev newIndirectCommandBufferWithDescriptor:idsc maxCommandCount:4 options:MTLResourceStorageModeShared];
        MTLIndirectCommandBufferDescriptor *idscI = [idsc copy];
        idscI.inheritBuffers = YES;
        id<MTLIndirectCommandBuffer> icbI = [dev newIndirectCommandBufferWithDescriptor:idscI maxCommandCount:1 options:MTLResourceStorageModeShared];
        if (!icb || !icbI) { printf("ICB create failed\nRESULT FAIL\n"); return 2; }
        id<MTLBuffer> o0 = [dev newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> o1 = [dev newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> o2 = [dev newBufferWithLength:1024 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> o3 = [dev newBufferWithLength:16384 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> bb0 = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> bb1 = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> bb2 = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
        if (!o0 || !o1 || !o2 || !o3 || !bb0 || !bb1 || !bb2) { printf("ICB buffers failed\nRESULT FAIL\n"); return 2; }

        // ---- 5. ICB concurrentDispatchThreadgroups with per-command buffers + resetWithRange ----
        {
            fill_u32(o0, 0xFFFFFFFFu, 1024); fill_u32(o1, 0xFFFFFFFFu, 1024);
            uint32_t b0 = 4000, b1 = 5000;
            *(uint32_t *)bb0.contents = b0; *(uint32_t *)bb1.contents = b1;
            id<MTLIndirectComputeCommand> c0 = [icb indirectComputeCommandAtIndex:0];
            id<MTLIndirectComputeCommand> c1 = [icb indirectComputeCommandAtIndex:1];
            [c0 reset]; [c1 reset];
            [c0 setComputePipelineState:pmarkI];
            [c0 setKernelBuffer:o0 offset:0 atIndex:0];
            [c0 setKernelBuffer:bb0 offset:0 atIndex:1];
            [c0 concurrentDispatchThreadgroups:MTLSizeMake(2, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
            [c1 setComputePipelineState:pmarkI];
            [c1 setKernelBuffer:o1 offset:0 atIndex:0];
            [c1 setKernelBuffer:bb1 offset:0 atIndex:1];
            [c1 concurrentDispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce executeCommandsInBuffer:icb withRange:NSMakeRange(0, 2)];
                [ce endEncoding];
            });
            const uint32_t *p0 = (const uint32_t *)o0.contents, *p1 = (const uint32_t *)o1.contents;
            uint32_t m0 = 0, m1 = 0;
            for (uint32_t y = 0; y < 4; y++) for (uint32_t x = 0; x < 16; x++) {
                uint32_t lin = x + y * 16u;
                if (x < 8 && y < 2) { if (p0[lin] != b0 + lin) m0++; } else if (p0[lin] != 0xFFFFFFFFu) m0++;
                if (x < 4 && y < 2) { if (p1[lin] != b1 + lin) m1++; } else if (p1[lin] != 0xFFFFFFFFu) m1++;
            }
            // reset slot 1 and replay both: only slot 0 may run again
            [c1 reset];
            fill_u32(o0, 0xFFFFFFFFu, 1024); fill_u32(o1, 0xFFFFFFFFu, 1024);
            BOOL ok2 = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce executeCommandsInBuffer:icb withRange:NSMakeRange(0, 2)];
                [ce endEncoding];
            });
            uint32_t r0 = 0, r1 = 0;
            p0 = (const uint32_t *)o0.contents; p1 = (const uint32_t *)o1.contents;
            for (uint32_t y = 0; y < 4; y++) for (uint32_t x = 0; x < 16; x++) {
                uint32_t lin = x + y * 16u;
                if (x < 8 && y < 2) { if (p0[lin] != b0 + lin) r0++; } else if (p0[lin] != 0xFFFFFFFFu) r0++;
                if (p1[lin] != 0xFFFFFFFFu) r1++;
            }
            report("icb_threadgroups", ok && ok2 && m0 == 0 && m1 == 0 && r0 == 0 && r1 == 0,
                   "cb=%d/%d m0=%u m1=%u after_reset=%u/%u", ok, ok2, m0, m1, r0, r1);
        }

        // ---- 6. ICB inheritBuffers=YES: buffers bound on the encoder, command sets only the pipeline ----
        {
            fill_u32(o0, 0xFFFFFFFFu, 1024);
            uint32_t b0 = 4500;
            *(uint32_t *)ba.contents = b0;
            id<MTLIndirectComputeCommand> c0 = [icbI indirectComputeCommandAtIndex:0];
            [c0 setComputePipelineState:pmarkI];
            [c0 concurrentDispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce setBuffer:o0 offset:0 atIndex:0];
                [ce setBuffer:ba offset:0 atIndex:1];
                [ce executeCommandsInBuffer:icbI withRange:NSMakeRange(0, 1)];
                [ce endEncoding];
            });
            const uint32_t *p = (const uint32_t *)o0.contents;
            uint32_t mism = 0;
            for (uint32_t y = 0; y < 4; y++) for (uint32_t x = 0; x < 16; x++) {
                uint32_t lin = x + y * 16u;
                if (x < 4 && y < 2) { if (p[lin] != b0 + lin) mism++; } else if (p[lin] != 0xFFFFFFFFu) mism++;
            }
            report("icb_inherit_buffers", ok && mism == 0, "cb=%d mism=%u", ok, mism);
        }

        // ---- 7. ICB concurrentDispatchThreads: non-multiple grid must not run extra threads ----
        {
            fill_u32(o0, 0xFFFFFFFFu, 1024);
            uint32_t b0 = 6000;
            *(uint32_t *)bb0.contents = b0;
            id<MTLIndirectComputeCommand> c0 = [icb indirectComputeCommandAtIndex:2];
            [c0 reset];
            [c0 setComputePipelineState:pmarkI];
            [c0 setKernelBuffer:o0 offset:0 atIndex:0];
            [c0 setKernelBuffer:bb0 offset:0 atIndex:1];
            [c0 concurrentDispatchThreads:MTLSizeMake(5, 3, 1) threadsPerThreadgroup:MTLSizeMake(4, 2, 1)];
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce executeCommandsInBuffer:icb withRange:NSMakeRange(2, 1)];
                [ce endEncoding];
            });
            uint32_t mism = 0, gsbad = 0;
            check_mark((const uint32_t *)o0.contents, b0, 5, 3, 1, 5, 3, 1, &mism, &gsbad);
            report("icb_threads", ok && mism == 0 && gsbad == 0, "cb=%d mism=%u gridsize_bad=%u (out[256]=%u)", ok, mism, gsbad,
                   ((const uint32_t *)o0.contents)[256]);
        }

        // ---- 8. ICB per-command threadgroup memory length (two commands, different lengths) ----
        {
            const uint32_t n0 = 64, g0 = 4, n1 = 128, g1 = 2;
            fill_u32(o3, 0xFFFFFFFFu, 16384);
            id<MTLBuffer> nb0 = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> nb1 = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
            *(uint32_t *)nb0.contents = n0; *(uint32_t *)nb1.contents = n1;
            id<MTLIndirectComputeCommand> c0 = [icb indirectComputeCommandAtIndex:0];
            id<MTLIndirectComputeCommand> c1 = [icb indirectComputeCommandAtIndex:1];
            [c0 reset]; [c1 reset];
            [c0 setComputePipelineState:ptgI];
            [c0 setKernelBuffer:o3 offset:0 atIndex:0];
            [c0 setKernelBuffer:nb0 offset:0 atIndex:1];
            [c0 setThreadgroupMemoryLength:(NSUInteger)n0 * 4 atIndex:0];
            [c0 concurrentDispatchThreadgroups:MTLSizeMake(g0, 1, 1) threadsPerThreadgroup:MTLSizeMake(n0, 1, 1)];
            [c1 setComputePipelineState:ptgI];
            [c1 setKernelBuffer:o3 offset:0 atIndex:0];
            [c1 setKernelBuffer:nb1 offset:0 atIndex:1];
            [c1 setThreadgroupMemoryLength:(NSUInteger)n1 * 4 atIndex:0];
            [c1 concurrentDispatchThreadgroups:MTLSizeMake(g1, 1, 1) threadsPerThreadgroup:MTLSizeMake(n1, 1, 1)];
            BOOL ok0 = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce executeCommandsInBuffer:icb withRange:NSMakeRange(0, 1)];
                [ce endEncoding];
            });
            const uint32_t *p = (const uint32_t *)o3.contents;
            uint32_t mism0 = 0;
            for (uint32_t g = 0; g < 16; g++) for (uint32_t t = 0; t < 1024; t++) {
                uint32_t idx = g * 1024u + t;
                if (g < g0 && t < n0) { if (p[idx] != tgmem_expect(g, t, n0)) mism0++; }
                else if (p[idx] != 0xFFFFFFFFu) mism0++;
            }
            fill_u32(o3, 0xFFFFFFFFu, 16384);
            BOOL ok1 = run_cb(q, ^(id<MTLCommandBuffer> c) {
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce executeCommandsInBuffer:icb withRange:NSMakeRange(1, 1)];
                [ce endEncoding];
            });
            p = (const uint32_t *)o3.contents;
            uint32_t mism1 = 0;
            for (uint32_t g = 0; g < 16; g++) for (uint32_t t = 0; t < 1024; t++) {
                uint32_t idx = g * 1024u + t;
                if (g < g1 && t < n1) { if (p[idx] != tgmem_expect(g, t, n1)) mism1++; }
                else if (p[idx] != 0xFFFFFFFFu) mism1++;
            }
            report("icb_tgmem", ok0 && ok1 && mism0 == 0 && mism1 == 0, "cb=%d/%d mism=%u/%u (o3[1024+127]=%u want=%u)", ok0, ok1, mism0, mism1,
                   p[1024 + 127], tgmem_expect(0, 127, n1));
        }

        // ---- 9/10. executeCommandsInBuffer:indirectBuffer: range on CPU and GPU (offset 8) ----
        for (int gpu = 0; gpu < 2; gpu++) {
            fill_u32(o0, 0xFFFFFFFFu, 1024); fill_u32(o1, 0xFFFFFFFFu, 1024); fill_u32(o2, 0xFFFFFFFFu, 1024);
            id<MTLBuffer> bb[3] = { bb0, bb1, bb2 };
            id<MTLBuffer> oo[3] = { o0, o1, o2 };
            uint32_t bv[3] = { 7000, 8000, 9000 };
            for (int k = 0; k < 3; k++) {
                *(uint32_t *)bb[k].contents = bv[k];
                id<MTLIndirectComputeCommand> c = [icb indirectComputeCommandAtIndex:(NSUInteger)k];
                [c reset];
                [c setComputePipelineState:pmarkI];
                [c setKernelBuffer:oo[k] offset:0 atIndex:0];
                [c setKernelBuffer:bb[k] offset:0 atIndex:1];
                [c concurrentDispatchThreadgroups:MTLSizeMake(k == 0 ? 2 : 1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
            }
            fill_u32(rng, 0xA5A5A5A5u, 16);
            if (!gpu) {
                uint32_t *rp = (uint32_t *)((uint8_t *)rng.contents + 8);
                rp[0] = 1; rp[1] = 1;
            }
            BOOL ok = run_cb(q, ^(id<MTLCommandBuffer> c) {
                if (gpu) {
                    id<MTLComputeCommandEncoder> ce0 = [c computeCommandEncoder];
                    [ce0 setComputePipelineState:pwrange];
                    [ce0 setBuffer:rng offset:8 atIndex:0];
                    [ce0 dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    [ce0 endEncoding];
                }
                id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
                [ce executeCommandsInBuffer:icb indirectBuffer:rng indirectBufferOffset:8];
                [ce endEncoding];
            });
            const uint32_t *p0 = (const uint32_t *)o0.contents, *p1 = (const uint32_t *)o1.contents, *p2 = (const uint32_t *)o2.contents;
            uint32_t bad = 0;
            if (!gpu) {   // range {1,1}: only slot 1 runs
                for (uint32_t i = 0; i < 8; i++) if (p0[i] != 0xFFFFFFFFu) bad++;
                for (uint32_t i = 0; i < 4; i++) if (p1[i] != bv[1] + i) bad++;
                for (uint32_t i = 4; i < 8; i++) if (p1[i] != 0xFFFFFFFFu) bad++;
                for (uint32_t i = 0; i < 8; i++) if (p2[i] != 0xFFFFFFFFu) bad++;
            } else {      // GPU writes {2,1}: only slot 2 runs
                for (uint32_t i = 0; i < 8; i++) if (p0[i] != 0xFFFFFFFFu) bad++;
                for (uint32_t i = 0; i < 8; i++) if (p1[i] != 0xFFFFFFFFu) bad++;
                for (uint32_t i = 0; i < 4; i++) if (p2[i] != bv[2] + i) bad++;
                for (uint32_t i = 4; i < 8; i++) if (p2[i] != 0xFFFFFFFFu) bad++;
            }
            report(gpu ? "icb_range_gpu" : "icb_range_cpu", ok && bad == 0, "cb=%d bad=%u (p0[0]=%u p1[0]=%u p2[0]=%u)", ok, bad, p0[0], p1[0], p2[0]);
        }

        printf("SUMMARY pass=%d fail=%d\n", g_pass, g_fail);
        printf("%s\n", g_fail ? "RESULT FAIL" : "RESULT OK");
        return g_fail ? 1 : 0;
    }
}
