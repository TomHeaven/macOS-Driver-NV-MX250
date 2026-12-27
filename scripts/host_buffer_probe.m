// Large host-visible buffer import probe (normal Metal API only, no root).
// The driver maps host-visible buffers above 4 MiB (Shared buffers and the texture-upload staging buffers) as
// driver-owned mmap pages imported through VK_EXT_external_memory_host. This probe creates real 40 MiB Shared
// buffers, a 4 MiB + 4096 + 4 boundary Shared buffer, pooled <=4 MiB Shared buffers (4 MiB exactly, 64 KiB), an 8 MiB
// newBufferWithBytes Shared buffer, and a 2576x3872 RGBA8 private texture uploaded with replaceRegion (whose staging
// buffer is 39,897,088 bytes). Every GPU round trip is checked word-for-word on the host (Shared coherence: the CPU
// reads the kernel's writes without synchronizeResource). Timings are printed so host_buffer_test.sh can compare the
// default path (imported pages) against NVMTL_NO_HOST_IMPORT=1 (the old RM system-memory allocation).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static int bad = 0;
static void ok(const char *w) { printf("PASS %s\n", w); }
static void fail(const char *w) { printf("FAIL %s\n", w); bad++; }
static uint32_t pat(uint32_t i) { return (i * 2654435761u) ^ 0xA5A5A5A5u; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
static int run_xor(id<MTLCommandQueue> q, id<MTLComputePipelineState> pso, id<MTLBuffer> a, id<MTLBuffer> b,
                   uint32_t nwords, uint32_t mask) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:pso];
    [ce setBuffer:a offset:0 atIndex:0];
    [ce setBuffer:b offset:0 atIndex:1];
    [ce setBytes:&mask length:sizeof mask atIndex:2];
    [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)nwords + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) {
        printf("command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
        return 1;
    }
    return 0;
}
static uint32_t check_xor(const uint32_t *outp, uint32_t nwords, uint32_t mask) {
    uint32_t mism = 0;
    for (uint32_t i = 0; i < nwords; i++) if (outp[i] != (pat(i) ^ mask)) mism++;
    return mism;
}
int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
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

        // 1) 40 MiB Shared buffers (the Geekbench texture-sized buffer, > 4 MiB -> imported pages).
        const NSUInteger big = 39897088u;   // 2576 * 3872 * 4
        const uint32_t bignw = (uint32_t)(big / 4);
        double t0 = now_ms();
        id<MTLBuffer> a = [dev newBufferWithLength:big options:MTLResourceStorageModeShared];
        double t1 = now_ms();
        id<MTLBuffer> b = [dev newBufferWithLength:big options:MTLResourceStorageModeShared];
        double t2 = now_ms();
        uint32_t mism40 = 0xffffffffu;
        int len_ok40 = a && b && [a length] == big && [b length] == big;
        if (a && b && [a contents] && [b contents] && len_ok40) {
            uint32_t *pa = (uint32_t *)[a contents], *pb = (uint32_t *)[b contents];
            for (uint32_t i = 0; i < bignw; i++) pa[i] = pat(i);
            if (run_xor(q, pso, a, b, bignw, 0x5A5A5A5Au)) mism40 = 0xfffffffeu;
            else mism40 = check_xor(pb, bignw, 0x5A5A5A5Au);
        }
        printf("SHARED40 create0_ms=%.2f create1_ms=%.2f len=%lu mismatch=%u\n", t1 - t0, t2 - t1,
               (unsigned long)(([a length] == big && [b length] == big) ? big : 0), mism40);
        if (len_ok40 && mism40 == 0) ok("shared-40MiB"); else fail("shared-40MiB");

        // 2) Boundary just above the 4 MiB pool threshold, with an unaligned length (4 MiB + 4096 + 4).
        const NSUInteger edge = 4198404u;
        double e0 = now_ms();
        id<MTLBuffer> eb = [dev newBufferWithLength:edge options:MTLResourceStorageModeShared];
        double e1 = now_ms();
        uint32_t mism_edge = 0xffffffffu;
        int len_ok_edge = eb && [eb length] == edge && [eb contents];
        if (len_ok_edge) {
            uint32_t *pe = (uint32_t *)[eb contents];
            for (uint32_t i = 0; i < 4096; i++) pe[i] = pat(i);
            uint32_t *last = &pe[(edge / 4) - 1];
            *last = 0xC001D00Du;
            id<MTLBuffer> eout = [dev newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
            if (!eout || [eout length] != 4096 * 4 || ![eout contents]) mism_edge = 0xfffffffeu;
            else if (run_xor(q, pso, eb, eout, 4096, 0x12345678u)) mism_edge = 0xfffffffeu;
            else {
                mism_edge = check_xor((uint32_t *)[eout contents], 4096, 0x12345678u);
                if (*last != 0xC001D00Du) mism_edge++;
            }
        }
        printf("SHAREDEDGE create_ms=%.2f len=%lu mismatch=%u\n", e1 - e0,
               (unsigned long)([eb length] == edge ? edge : 0), mism_edge);
        if (len_ok_edge && mism_edge == 0) ok("shared-edge-4198404"); else fail("shared-edge-4198404");

        // 3) Exactly 4 MiB stays in the host buffer pool (no import): pooled Shared round trip.
        const NSUInteger four = 4194304u;
        double p0 = now_ms();
        id<MTLBuffer> p4 = [dev newBufferWithLength:four options:MTLResourceStorageModeShared];
        double p1 = now_ms();
        uint32_t mism_p4 = 0xffffffffu;
        int len_ok_p4 = p4 && [p4 length] == four && [p4 contents];
        if (len_ok_p4) {
            id<MTLBuffer> p4o = [dev newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
            for (uint32_t i = 0; i < 4096; i++) ((uint32_t *)[p4 contents])[i] = pat(i);
            if (!p4o || ![p4o contents]) mism_p4 = 0xfffffffeu;
            else if (run_xor(q, pso, p4, p4o, 4096, 0x0F0F0F0Fu)) mism_p4 = 0xfffffffeu;
            else mism_p4 = check_xor((uint32_t *)[p4o contents], 4096, 0x0F0F0F0Fu);
        }
        printf("SHAREDPOOLED4M create_ms=%.2f len=%lu mismatch=%u\n", p1 - p0,
               (unsigned long)([p4 length] == four ? four : 0), mism_p4);
        if (len_ok_p4 && mism_p4 == 0) ok("shared-pooled-4mib"); else fail("shared-pooled-4mib");

        // 4) Small pooled 64 KiB Shared buffer.
        const NSUInteger small = 65536u;
        id<MTLBuffer> ps = [dev newBufferWithLength:small options:MTLResourceStorageModeShared];
        id<MTLBuffer> pso2 = [dev newBufferWithLength:small options:MTLResourceStorageModeShared];
        uint32_t mism_ps = 0xffffffffu;
        if (ps && pso2 && [ps length] == small && [pso2 length] == small && [ps contents] && [pso2 contents]) {
            uint32_t *pa = (uint32_t *)[ps contents];
            for (uint32_t i = 0; i < small / 4; i++) pa[i] = pat(i);
            if (run_xor(q, pso, ps, pso2, (uint32_t)(small / 4), 0xA5A5A5A5u)) mism_ps = 0xfffffffeu;
            else mism_ps = check_xor((uint32_t *)[pso2 contents], (uint32_t)(small / 4), 0xA5A5A5A5u);
        }
        printf("SHAREDPOOLED64K len=%lu mismatch=%u\n", (unsigned long)([ps length] == small ? small : 0), mism_ps);
        if (mism_ps == 0) ok("shared-pooled-64k"); else fail("shared-pooled-64k");

        // 5) 8 MiB newBufferWithBytes Shared buffer (CPU memcpy into the imported pages, then a GPU read).
        const NSUInteger bb = 8u << 20;
        uint32_t *srcb = (uint32_t *)malloc(bb);
        id<MTLBuffer> sb = nil;
        double sb0 = now_ms();
        if (srcb) {
            for (uint32_t i = 0; i < bb / 4; i++) srcb[i] = pat(i);
            sb = [dev newBufferWithBytes:srcb length:bb options:MTLResourceStorageModeShared];
        }
        double sb1 = now_ms();
        uint32_t mism_sb = 0xffffffffu;
        int len_ok_sb = sb && [sb length] == bb && [sb contents];
        if (len_ok_sb && srcb) {
            if (memcmp([sb contents], srcb, bb) != 0) mism_sb = 0xfffffffeu;
            else {
                id<MTLBuffer> so = [dev newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
                if (!so || ![so contents]) mism_sb = 0xfffffffeu;
                else if (run_xor(q, pso, sb, so, 4096, 0x33333333u)) mism_sb = 0xfffffffeu;
                else mism_sb = check_xor((uint32_t *)[so contents], 4096, 0x33333333u);
            }
        }
        printf("SHAREDBYTES create_ms=%.2f len=%lu mismatch=%u\n", sb1 - sb0,
               (unsigned long)([sb length] == bb ? bb : 0), mism_sb);
        if (len_ok_sb && mism_sb == 0) ok("shared-bytes-8mib"); else fail("shared-bytes-8mib");
        free(srcb);

        // 6) 2576x3872 RGBA8 private texture replaceRegion (staging buffer 39,897,088 bytes -> imported pages)
        //    then read back rows at both ends through getBytes and compare with the source pattern.
        const NSUInteger W = 2576, H = 3872, rowbytes = W * 4, texbytes = W * H * 4;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                   width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        double nt0 = now_ms();
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        double nt1 = now_ms();
        uint32_t *tsrc = (uint32_t *)malloc(texbytes);
        uint32_t *tdst = (uint32_t *)malloc(rowbytes * 4);
        uint32_t verify_bad = 0xffffffffu;
        double r0 = 0, r1 = 0;
        if (tex && tsrc && tdst) {
            for (uint32_t i = 0; i < texbytes / 4; i++) tsrc[i] = pat(i);
            double u0 = now_ms();
            [tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:tsrc bytesPerRow:rowbytes];
            double u1 = now_ms();
            r0 = u1 - u0;
            verify_bad = 0;
            [tex getBytes:tdst bytesPerRow:rowbytes fromRegion:MTLRegionMake2D(0, 0, W, 4) mipmapLevel:0];
            if (memcmp(tdst, tsrc, rowbytes * 4) != 0) verify_bad++;
            [tex getBytes:tdst bytesPerRow:rowbytes fromRegion:MTLRegionMake2D(0, H - 4, W, 4) mipmapLevel:0];
            if (memcmp(tdst, tsrc + (H - 4) * W, rowbytes * 4) != 0) verify_bad++;
            for (uint32_t i = 0; i < texbytes / 4; i++) tsrc[i] ^= 0x5A5A5A5Au;
            double v0 = now_ms();
            [tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:tsrc bytesPerRow:rowbytes];
            double v1 = now_ms();
            r1 = v1 - v0;
            [tex getBytes:tdst bytesPerRow:rowbytes fromRegion:MTLRegionMake2D(0, 0, W, 4) mipmapLevel:0];
            if (memcmp(tdst, tsrc, rowbytes * 4) != 0) verify_bad++;
        }
        printf("TEXUPLOAD newtex_ms=%.2f r0_ms=%.2f r1_ms=%.2f verify_bad=%u\n", nt1 - nt0, r0, r1, verify_bad);
        if (verify_bad == 0) ok("tex-40mb-upload"); else fail("tex-40mb-upload");
        free(tsrc); free(tdst);

        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
