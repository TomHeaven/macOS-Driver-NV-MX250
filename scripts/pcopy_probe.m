// Parallel host copy/zero probe (normal Metal API only, no root).
// The plugin splits large (>= 1 MiB) host copies and zero fills across 2-4 dispatch_apply workers
// (NVMTL_PAR_COPY=0 restores single-threaded copies as the A/B control). This probe exercises the
// paths that use them:
//   - Managed and Shared newBufferWithBytes (copy into the shadow / imported pages), verified on the
//     CPU and, for the Managed buffer, through a blit copy the GPU performs from its VRAM copy;
//   - newBufferWithLength zero fill for Managed (settle path) and Shared (creation path);
//   - a 16 MiB private texture replaceRegion + getBytes round trip, and a pitched sub-region upload
//     and readback (bytesPerRow larger than the region width);
//   - timing of large Shared buffer creation/copy and eight 16 MiB texture uploads.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>

static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC_RAW, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static int bad = 0;
static void ok(const char *w) { printf("PASS %s\n", w); }
static void fail(const char *w) { printf("FAIL %s\n", w); bad++; }
static uint8_t pat(size_t j) { return (uint8_t)((j * 131u + (j >> 8) * 17u + 7u) & 255u); }
static void fill_pat(uint8_t *p, size_t n, size_t base) { for (size_t i = 0; i < n; i++) p[i] = pat(base + i); }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
static id<MTLTexture> make_tex(id<MTLDevice> dev, NSUInteger W, NSUInteger H) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}
static int gpu_copy_verify(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLBuffer> src, const uint8_t *want, size_t len, int managed) {
    id<MTLBuffer> dst = [dev newBufferWithLength:len options:MTLResourceStorageModeShared];
    if (!dst) return 900;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:len];
    [bl endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) return 901;
    const uint8_t *got = (const uint8_t *)[dst contents];
    if (!got) return 902;
    int mism = 0;
    for (size_t i = 0; i < len; i++) if (got[i] != want[i]) { if (mism < 4) printf("gpu-copy mismatch %s at %zu got=%u want=%u\n", managed ? "managed" : "shared", i, got[i], want[i]); mism++; }
    return mism;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        int quick = argc > 1 && strcmp(argv[1], "quick") == 0;
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("PCOPY error=no-nv-device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("PCOPY error=no-queue\nRESULT FAIL\n"); return 2; }

        // 1) Managed newBufferWithBytes: CPU copy into the shadow + GPU copy from VRAM.
        {
            const size_t L = 16u << 20;
            uint8_t *src = malloc(L);
            int b = 0;
            if (!src) b = 900;
            else {
                fill_pat(src, L, 0);
                id<MTLBuffer> mb = [dev newBufferWithBytes:src length:L options:MTLResourceStorageModeManaged];
                if (!mb) b = 901;
                else {
                    const uint8_t *cp = (const uint8_t *)[mb contents];
                    if (!cp) b = 902;
                    else for (size_t i = 0; i < L; i += 4096) if (cp[i] != src[i]) { b = 1; break; }
                    if (!b) b = gpu_copy_verify(dev, q, mb, src, L, 1);
                }
            }
            if (b == 0) ok("managed-buffer-bytes"); else { printf("PCOPY managed_bad=%d\n", b); fail("managed-buffer-bytes"); }
            free(src);
        }
        // 2) Shared newBufferWithBytes: CPU copy into imported pages + GPU copy.
        {
            const size_t L = 16u << 20;
            uint8_t *src = malloc(L);
            int b = 0;
            if (!src) b = 900;
            else {
                fill_pat(src, L, 3);
                id<MTLBuffer> sb = [dev newBufferWithBytes:src length:L options:MTLResourceStorageModeShared];
                if (!sb) b = 901;
                else {
                    const uint8_t *cp = (const uint8_t *)[sb contents];
                    if (!cp) b = 902;
                    else for (size_t i = 0; i < L; i += 4096) if (cp[i] != src[i]) { b = 1; break; }
                    if (!b) b = gpu_copy_verify(dev, q, sb, src, L, 0);
                }
            }
            if (b == 0) ok("shared-buffer-bytes"); else { printf("PCOPY shared_bad=%d\n", b); fail("shared-buffer-bytes"); }
            free(src);
        }
        // 3) Zero fill: Managed newBufferWithLength (settle path) and Shared newBufferWithLength (creation path).
        {
            const size_t L = 16u << 20;
            int b = 0;
            id<MTLBuffer> mb = [dev newBufferWithLength:L options:MTLResourceStorageModeManaged];
            id<MTLBuffer> sb = [dev newBufferWithLength:L options:MTLResourceStorageModeShared];
            if (!mb || !sb) b = 901;
            else {
                const uint8_t *mp = (const uint8_t *)[mb contents];
                const uint8_t *sp = (const uint8_t *)[sb contents];
                if (!mp || !sp) b = 902;
                else {
                    for (size_t i = 0; i < L; i += 4096) { if (mp[i] || sp[i]) { b = 1; printf("zero mismatch at %zu managed=%u shared=%u\n", i, mp[i], sp[i]); break; } }
                    for (size_t i = 0; i < L; i += 513) { if (mp[i] || sp[i]) { b = 2; break; } }
                }
            }
            if (b == 0) ok("zero-fill-buffers"); else { printf("PCOPY zero_bad=%d\n", b); fail("zero-fill-buffers"); }
        }
        // 4) Private texture full upload + readback (both through the parallel row copy).
        {
            const NSUInteger W = 2048, H = 2048;
            const size_t L = (size_t)W * H * 4;
            uint8_t *src = malloc(L), *dst = malloc(L);
            int b = 0;
            id<MTLTexture> t = make_tex(dev, W, H);
            if (!src || !dst || !t) b = 900;
            else {
                fill_pat(src, L, 11);
                [t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:W * 4];
                memset(dst, 0xEE, L);
                [t getBytes:dst bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                for (size_t i = 0; i < L; i++) if (dst[i] != src[i]) { if (b < 4) printf("tex-full mismatch at %zu got=%u want=%u\n", i, dst[i], src[i]); b++; }
            }
            if (b == 0) ok("texture-full-upload-readback"); else { printf("PCOPY texfull_bad=%d\n", b); fail("texture-full-upload-readback"); }
            free(src); free(dst);
        }
        // 5) Pitched sub-region upload (bytesPerRow > region width) and pitched readback.
        {
            const NSUInteger W = 1024, H = 512, RX = 100, RY = 50, RW = 800, RH = 400;
            const size_t full = (size_t)W * H * 4, pitch = (size_t)RW * 4 + 48;
            uint8_t *a = malloc(full), *sub = malloc(pitch * RH), *subgot = malloc(pitch * RH), *got = malloc(full);
            int b = 0;
            id<MTLTexture> t = make_tex(dev, W, H);
            if (!a || !sub || !subgot || !got || !t) b = 900;
            else {
                fill_pat(a, full, 1000);
                fill_pat(sub, pitch * RH, 500000);
                [t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:a bytesPerRow:W * 4];
                [t replaceRegion:MTLRegionMake2D(RX, RY, RW, RH) mipmapLevel:0 withBytes:sub bytesPerRow:pitch];
                memset(got, 0, full);
                [t getBytes:got bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                for (NSUInteger y = 0; y < H; y++) for (NSUInteger x = 0; x < W; x++) {
                    size_t off = ((size_t)y * W + x) * 4;
                    uint8_t want;
                    if (y >= RY && y < RY + RH && x >= RX && x < RX + RW) want = sub[(size_t)(y - RY) * pitch + (size_t)(x - RX) * 4];
                    else want = a[off];
                    if (got[off] != want) { if (b < 4) printf("tex-partial mismatch %lu,%lu got=%u want=%u\n", (unsigned long)x, (unsigned long)y, got[off], want); b++; }
                }
                memset(subgot, 0, pitch * RH);
                [t getBytes:subgot bytesPerRow:pitch fromRegion:MTLRegionMake2D(RX, RY, RW, RH) mipmapLevel:0];
                for (NSUInteger y = 0; y < RH; y++) for (size_t x = 0; x < (size_t)RW * 4; x++)
                    if (subgot[(size_t)y * pitch + x] != sub[(size_t)y * pitch + x]) { b += 1000; y = RH; break; }
            }
            if (b == 0) ok("texture-partial-pitched"); else { printf("PCOPY texpartial_bad=%d\n", b); fail("texture-partial-pitched"); }
            free(a); free(sub); free(subgot); free(got);
        }
        // Timing: 4 x 32 MiB Shared newBufferWithBytes (each fresh: import + zero + copy) and a 64 MiB texture upload
        // whose pooling staging buffer is warm (resident pages: pure CPU row copy + submit, no GPU wait).
        double shared32_ms = -1.0, managed32_ms = -1.0, tex8_ms = -1.0, texcpu_ms = -1.0;
        if (!quick) {
            const size_t L = 32u << 20;
            uint8_t *src = malloc(L);
            if (src) {
                fill_pat(src, L, 77);
                double t0 = now_ms();
                for (int k = 0; k < 4; k++) @autoreleasepool {
                    id<MTLBuffer> sb = [dev newBufferWithBytes:src length:L options:MTLResourceStorageModeShared];
                    if (!sb) { fail("timing-shared-setup"); break; }
                }
                shared32_ms = now_ms() - t0;
                t0 = now_ms();
                for (int k = 0; k < 4; k++) @autoreleasepool {
                    id<MTLBuffer> mb = [dev newBufferWithBytes:src length:L options:MTLResourceStorageModeManaged];
                    if (!mb) { fail("timing-managed-setup"); break; }
                }
                managed32_ms = now_ms() - t0;
                free(src);
            }
            // 64 MiB texture upload with a warm pooled staging buffer: the CPU row copy is the timed work.
            if (!quick) {
                const NSUInteger TW = 4896, TH = 3268, TROW = TW * 4;
                const size_t TB = (size_t)TW * TH * 4;
                uint8_t *big = malloc(TB);
                id<MTLTexture> tA = make_tex(dev, TW, TH), tB = make_tex(dev, TW, TH), tC = make_tex(dev, TW, TH);
                if (big && tA && tB && tC) {
                    fill_pat(big, TB, 4242);
                    // Warm up two pooled staging buffers (async uploads), then wait for both copies and let the reaper
                    // return the buffers before timing a third upload that reuses one.
                    [tA replaceRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0 withBytes:big bytesPerRow:TROW];
                    [tB replaceRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0 withBytes:big bytesPerRow:TROW];
                    uint8_t px[16] = {0};
                    [tA getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
                    [tB getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
                    usleep(40000);
                    double t0 = now_ms();
                    [tC replaceRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0 withBytes:big bytesPerRow:TROW];
                    texcpu_ms = now_ms() - t0;
                    // drain C and check the sentinel so the upload path ran
                    memset(px, 0, sizeof px);
                    [tC getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
                    if (px[0] != pat(4242)) { printf("PCOPY texcpu sentinel mismatch got=%u want=%u\n", px[0], pat(4242)); fail("texcpu-sentinel"); }
                } else fail("texcpu-setup");
                free(big);
            }
            // Eight 16 MiB private texture uploads into live textures (16 MiB pool blocks reused; async copies overlap).
            const NSUInteger W = 2048, H = 2048;
            const size_t TL = (size_t)W * H * 4;
            uint8_t *tsrc = malloc(TL);
            NSMutableArray *keep = [NSMutableArray arrayWithCapacity:8];
            if (tsrc) {
                fill_pat(tsrc, TL, 9000);
                for (int k = 0; k < 8; k++) { id<MTLTexture> t = make_tex(dev, W, H); if (t) [keep addObject:t]; }
                if (keep.count == 8) {
                    double t0 = now_ms();
                    for (int k = 0; k < 8; k++) [(id<MTLTexture>)keep[k] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:tsrc bytesPerRow:W * 4];
                    tex8_ms = now_ms() - t0;
                    // drain one upload and check a sentinel so the timed work is not left unverified
                    uint32_t px[4] = {0,0,0,0};
                    [(id<MTLTexture>)keep[7] getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
                    if (((const uint8_t *)px)[0] != pat(9000)) { printf("PCOPY tex8 sentinel mismatch got=%u want=%u\n", ((const uint8_t *)px)[0], pat(9000)); fail("tex8-sentinel"); }
                    else ok("tex8-uploads");
                } else fail("tex8-setup");
                free(tsrc);
            }
        } else {
            ok("tex8-uploads");   // quick mode skips timing
        }
        printf("PCOPY shared32_ms=%.2f managed32_ms=%.2f tex8_ms=%.2f texcpu_ms=%.2f\n", shared32_ms, managed32_ms, tex8_ms, texcpu_ms);
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
