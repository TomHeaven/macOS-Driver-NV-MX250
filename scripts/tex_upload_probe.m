// Texture upload probe (normal Metal API only, no root).
// Exercises replaceRegion the way Geekbench and image apps do: a 2576x3872 RGBA8 private texture (39,897,088 bytes)
// uploaded repeatedly, alternating between two textures, plus a compute dispatch that reads the texture right after
// an upload (no CPU wait in between), a partial-region upload, and upload-then-destroy (the #96 lifetime case).
// The shell driver compares the default asynchronous path against NVMTL_ASYNC_TEX_UPLOAD=0 (synchronous control):
// the default copies the caller's bytes before returning, submits the GPU copy without waiting, and the reaper thread
// returns the pooled staging buffer once its fence signals, so back-to-back uploads overlap the CPU copy with the
// previous GPU copy.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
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
static id<MTLTexture> make_tex(id<MTLDevice> dev, NSUInteger W, NSUInteger H) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    td.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:td];
}

int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("TEXUP error=no-nv-device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("TEXUP error=no-queue\nRESULT FAIL\n"); return 2; }

        // 1) 40 MB alternating uploads (steady state: two warm-up uploads + drain, then 16 timed uploads).
        const NSUInteger W = 2576, H = 3872, row = W * 4, bytes = W * H * 4;
        id<MTLTexture> tex[2] = { make_tex(dev, W, H), make_tex(dev, W, H) };
        uint32_t *src = (uint32_t *)malloc(bytes);
        uint32_t firstpx[4] = {0, 0, 0, 0};
        int verify_bad = 0;
        double total_ms = -1.0, first_ms = -1.0, last8_avg = -1.0;
        if (!tex[0] || !tex[1] || !src) {
            fail("texalt-setup");
        } else {
            for (NSUInteger i = 0; i < bytes / 4; i++) src[i] = pat((uint32_t)i);
            // warm-up: create both pooled staging buffers and let the reaper return them, then drain both uploads.
            src[0] = 0x10000000u;
            [tex[0] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:row];
            src[0] = 0x10000001u;
            [tex[1] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:row];
            [tex[0] getBytes:firstpx bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
            [tex[1] getBytes:firstpx bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];

            double t0 = now_ms();
            double per[16];
            for (int k = 0; k < 16; k++) {
                src[0] = 0x20000000u | (uint32_t)k;
                double s0 = now_ms();
                [tex[k & 1] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:row];
                per[k] = now_ms() - s0;
            }
            total_ms = now_ms() - t0;
            first_ms = per[0];
            double s8 = 0; for (int k = 8; k < 16; k++) s8 += per[k];
            last8_avg = s8 / 8.0;

            // Ordering/visibility: the last write to each texture must be its last timed upload's sentinel
            // (tex0: k=14, tex1: k=15); getBytes finishes a pending upload first.
            uint32_t a0[4] = {0}, a1[4] = {0};
            [tex[0] getBytes:a0 bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
            [tex[1] getBytes:a1 bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
            if (a0[0] != (0x20000000u | 14u)) { verify_bad++; printf("tex0 sentinel got %08x want %08x\n", a0[0], 0x20000000u | 14u); }
            if (a1[0] != (0x20000000u | 15u)) { verify_bad++; printf("tex1 sentinel got %08x want %08x\n", a1[0], 0x20000000u | 15u); }
            if (verify_bad == 0) ok("texalt-sentinels"); else fail("texalt-sentinels");
        }

        // 2) Compute dispatch reading the texture immediately after an async replaceRegion (no CPU wait between).
        {
            NSError *err = nil;
            NSString *ksrc = @"#include <metal_stdlib>\nusing namespace metal;\n"
                              "kernel void rdpix(device float *out [[buffer(0)]], texture2d<float, access::read> t [[texture(0)]],\n"
                              "                  uint2 gid [[thread_position_in_grid]]) { out[gid.x] = t.read(gid).r; }\n";
            id<MTLLibrary> lib = [dev newLibraryWithSource:ksrc options:nil error:&err];
            id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"rdpix"] : nil;
            id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
            id<MTLBuffer> out = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
            int cr_bad = 0;
            if (!pso || !out || !tex[0] || !src) {
                cr_bad = 999;
            } else {
                src[0] = 0x10203040u;   // R=0x40=64 -> 64/255 = 0.25098 (little-endian bytes R,G,B,A)
                [tex[0] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src bytesPerRow:row];
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:pso];
                [ce setTexture:tex[0] atIndex:0];
                [ce setBuffer:out offset:0 atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 1, 1)];
                [ce endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                float *fp = (float *)[out contents];
                float want = 64.0f / 255.0f;
                if ([cb status] != MTLCommandBufferStatusCompleted || !fp) cr_bad = 998;
                else if (fabsf(fp[0] - want) > 0.01f) { cr_bad = 1; printf("compute read got %.4f want %.4f\n", fp[0], want); }
            }
            printf("TEXUP compute_read_bad=%d\n", cr_bad);
            if (cr_bad == 0) ok("compute-read-after-upload"); else fail("compute-read-after-upload");
        }

        // 3) Partial-region upload, then read the region back.
        {
            int pr_bad = 0;
            if (!tex[1] || !src) pr_bad = 999;
            else {
                const NSUInteger RX = 100, RY = 50, RW = 16, RH = 16;
                for (int i = 0; i < 16; i++) src[i] = 0xC0DE0000u | (uint32_t)i;
                [tex[1] replaceRegion:MTLRegionMake2D(RX, RY, RW, RH) mipmapLevel:0 withBytes:src bytesPerRow:RW * 4];
                uint32_t got[16 * 16];
                memset(got, 0, sizeof got);
                [tex[1] getBytes:got bytesPerRow:RW * 4 fromRegion:MTLRegionMake2D(RX, RY, RW, RH) mipmapLevel:0];
                for (int i = 0; i < 16; i++) if (got[i] != (0xC0DE0000u | (uint32_t)i)) pr_bad++;
            }
            printf("TEXUP partial_bad=%d\n", pr_bad);
            if (pr_bad == 0) ok("partial-region-upload"); else fail("partial-region-upload");
        }

        // 4) Upload then release the texture immediately (pending async copy must be finished before image memory free).
        {
            @autoreleasepool {
                for (int k = 0; k < 3; k++) {
                    id<MTLTexture> t = make_tex(dev, 1536, 1536);
                    if (!t || !src) { fail("upload-destroy-setup"); break; }
                    src[0] = 0x30000000u | (uint32_t)k;
                    [t replaceRegion:MTLRegionMake2D(0, 0, 1536, 1536) mipmapLevel:0 withBytes:src bytesPerRow:1536 * 4];
                }
            }
            id<MTLTexture> t = make_tex(dev, 1536, 1536);
            if (t) ok("upload-destroy"); else fail("upload-destroy");
        }

        printf("TEXALT total_ms=%.2f first_ms=%.2f last8_avg_ms=%.2f verify_bad=%d\n", total_ms, first_ms, last8_avg, verify_bad);
        free(src);
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
