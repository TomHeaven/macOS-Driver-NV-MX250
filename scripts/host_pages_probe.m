// host_pages_probe: isolates PowerPoint's 4K video surface rotation against NVMTL's host-pages import cache
// (nvmtl_vk.c: nvmtl_host_pages / nvmtl_host_pages_cap).
//
// NSURF BGRA IOSurfaces of 3840x2160 (33.2 MB each, 531 MB total) are created and each is wrapped once by an
// NVMTLTexture. NF frames rotate through them (frame f uses surface f % NSURF): the CPU writes one marker pixel
// through IOSurfaceLock/Unlock (bumping the IOSurface seed, so the texture looks changed to NVMTL) and a render pass
// samples that pixel through setFragmentTexture (deferred bind-time upload path, NVMTL_SURFIN_DEFER/Fresh), then
// commit + waitUntilCompleted and the 8x8 target is read back and checked against the frame just written.
//
// With the old 256 MB NVMTL_HOST_PAGES_MB default only the first ~7 surfaces kept a cached page import; frames that
// landed on the other 9 re-imported and pinned 33 MB every rotation (~5.5 ms each, logged as NVRMLegacy ioreg
// hostMemAllocs by the caller). With the adaptive default (physical memory / 16, clamped 256..1024 MB; 1024 MB on a
// 16 GB machine) all 16 surfaces stay cached and the steady per-frame time drops to the CE copy of the image alone.
// NVMTL_HOST_PAGES_MB=0 forces a re-import on every frame (worst case control).
//
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
//          -o tmp/host_pages_probe scripts/host_pages_probe.m
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdint.h>

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
static uint32_t marker(uint32_t f, uint32_t s) {
    return 0xff000000u | (((f * 37u + s * 11u + 17u) & 0xffu) << 16) | (((f * 53u + s * 3u + 5u) & 0xffu) << 8) | ((f * 19u + s * 7u + 1u) & 0xffu);
}
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y ? 1 : 0; }

static id<MTLDevice> pick_nv(void)
{
    NSArray<id<MTLDevice>> *devs = MTLCopyAllDevices();
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVIDIA" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"GeForce" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"NVK" options:NSCaseInsensitiveSearch].location != NSNotFound) return d;
    }
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound) return d;
    }
    return nil;
}

int main(void)
{
    const uint32_t w = 3840, h = 2160, NSURF = 16, NF = 64, tw = 8, th = 8;
    @autoreleasepool {
        id<MTLDevice> nv = pick_nv();
        if (!nv) { printf("no NVIDIA Metal device\nRESULT FAIL\n"); return 2; }
        id<MTLCommandQueue> q = [nv newCommandQueue];
        IOSurfaceRef *surf = calloc(NSURF, sizeof *surf);
        NSMutableArray<id<MTLTexture>> *tex = [NSMutableArray arrayWithCapacity:NSURF];
        if (!q || !surf) { printf("queue/calloc failed\nRESULT FAIL\n"); return 2; }
        uint64_t t0 = now_ns();
        for (uint32_t s = 0; s < NSURF; s++) {
            NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                                     (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                                     (id)kIOSurfaceAllocSize: @((uint64_t)w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
            surf[s] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
            if (!surf[s]) { printf("IOSurfaceCreate %u failed\nRESULT FAIL\n", s); return 3; }
            MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
            sd.usage = MTLTextureUsageShaderRead;
            sd.storageMode = MTLStorageModeShared;
            id<MTLTexture> t = [nv newTextureWithDescriptor:sd iosurface:surf[s] plane:0];
            if (!t) { printf("texture %u failed\nRESULT FAIL\n", s); return 4; }
            [tex addObject:t];
        }
        printf("created %u x %ux%u surfaces/textures in %.1f ms\n", NSURF, w, h, (now_ns() - t0) / 1e6);

        NSString *msl = @"#include <metal_stdlib>\n"
                         "using namespace metal;\n"
                         "vertex float4 vmain(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2u, vid & 2u); return float4(p * 2.0f - 1.0f, 0.0f, 1.0f); }\n"
                         "fragment float4 fmain(float4 pos [[position]], texture2d<float, access::read> s [[texture(0)]]) {\n"
                         "  return s.read(uint2(37u, 41u));\n"
                         "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [nv newLibraryWithSource:msl options:nil error:&err];
        id<MTLFunction> vfn = lib ? [lib newFunctionWithName:@"vmain"] : nil;
        id<MTLFunction> ffn = lib ? [lib newFunctionWithName:@"fmain"] : nil;
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = vfn; pd.fragmentFunction = ffn;
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> pso = (vfn && ffn) ? [nv newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
        if (!pso) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : ""); return 5; }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:tw height:th mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> dst = [nv newTextureWithDescriptor:td];
        if (!dst) { printf("dst failed\nRESULT FAIL\n"); return 6; }

        double *bind = calloc(NF, sizeof(double)), *tot = calloc(NF, sizeof(double));
        if (!bind || !tot) { printf("timing calloc failed\nRESULT FAIL\n"); return 6; }
        uint32_t bad = 0;
        for (uint32_t f = 0; f < NF && !bad; f++) {
            const uint32_t s = f % NSURF;
            uint32_t seed = 0;
            if (IOSurfaceLock(surf[s], 0, &seed) != kIOReturnSuccess) { printf("lock failed at frame %u\n", f); bad++; break; }
            {
                uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(surf[s]);
                const size_t stride = IOSurfaceGetBytesPerRow(surf[s]);
                const uint32_t v = marker(f, s);
                uint8_t *p = base + 41 * stride + 37 * 4;
                p[0] = v & 0xff; p[1] = (v >> 8) & 0xff; p[2] = (v >> 16) & 0xff; p[3] = 0xff;
            }
            IOSurfaceUnlock(surf[s], 0, &seed);
            @autoreleasepool {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dst;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re setRenderPipelineState:pso];
                const uint64_t a = now_ns();
                [re setFragmentTexture:tex[s] atIndex:0];
                const uint64_t b = now_ns();
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                const uint64_t c = now_ns();
                bind[f] = (b - a) / 1000.0; tot[f] = (c - b) / 1000.0;
                uint32_t rb[tw * th];
                memset(rb, 0, sizeof rb);
                [dst getBytes:rb bytesPerRow:tw * 4 fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];
                // the surface's BGRA8 bytes sample as B,G,R,A and land in the same byte order in the BGRA8 target
                const uint32_t v = marker(f, s);
                const uint32_t want = (v & 0xffu) | (v & 0xff00u) | (((v >> 16) & 0xffu) << 16);
                if ((rb[0] & 0xffffffu) != want) {
                    if (!bad) printf("MISMATCH frame %u surf %u got %06x want %06x\n", f, s, rb[0] & 0xffffffu, want);
                    bad++;
                }
            }
        }
        double sb = 0, st = 0;
        for (uint32_t i = 0; i < NF; i++) { sb += bind[i]; st += tot[i]; }
        double *bs = malloc(NF * sizeof(double)), *ts = malloc(NF * sizeof(double));
        if (bs && ts) {
            memcpy(bs, bind, NF * sizeof(double)); memcpy(ts, tot, NF * sizeof(double));
            qsort(bs, NF, sizeof(double), cmpd); qsort(ts, NF, sizeof(double), cmpd);
        }
        double sbs = 0, sts = 0; const uint32_t M = NF - NSURF;
        for (uint32_t i = NSURF; i < NF; i++) { sbs += bind[i]; sts += tot[i]; }
        printf("frames %u/%u verified; bind avg %.1f (p50 %.1f p90 %.1f max %.1f) us; total avg %.1f (p50 %.1f p90 %.1f max %.1f) us; steady bind %.1f total %.1f us; hostpages=%s\n",
               NF - bad, NF, sb / NF, bs ? bs[NF / 2] : 0, bs ? bs[(NF * 9) / 10] : 0, bs ? bs[NF - 1] : 0,
               st / NF, ts ? ts[NF / 2] : 0, ts ? ts[(NF * 9) / 10] : 0, ts ? ts[NF - 1] : 0, sbs / M, sts / M,
               getenv("NVMTL_HOST_PAGES_MB") ? getenv("NVMTL_HOST_PAGES_MB") : "default");
        free(bs); free(ts); free(bind); free(tot);
        [tex removeAllObjects];
        for (uint32_t s = 0; s < NSURF; s++) if (surf[s]) CFRelease(surf[s]);
        free(surf);
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
