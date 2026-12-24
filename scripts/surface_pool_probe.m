// surface_pool_probe: proves the large single-sample image pool (NVMTL_LARGE_IMG_POOL, pool kind 5) now also places
// storage-capable / IOSurface-backed private images (Core Image's RGBA16Float IOSurface intermediates and PowerPoint's
// big IOSurface layers are storage-forced, and their NVK image requirement with tiling padding is >4 MiB, so they
// used to miss the <=4 MiB optimal pool and pay an RM allocation per wrapper: ~1-6 ms per CI texture, ~25 ms for a
// 3000x2000 layer).  Build as tmp/surface_pool_probe.
//   - correctness: 3 live 2158x151 RGBA16Float IOSurface wrappers (usage read|renderTarget|write, Managed, the CI
//     glow-intermediate shape, NVK requirement ~4.25 MiB) and 2 live 1536x1024 BGRA8 IOSurface wrappers are written
//     with a non-uniform pattern through replaceRegion and read back through getBytes (GPU round trip); every texel
//     must match (placement at nonzero pool offsets, block-linear layout).
//   - timing: 6 fresh 2158x151 RGBA16Float IOSurface wrappers created alive after one warm-up wrapper (pool block
//     already parked); mean/max create time printed as TIMING lines.  With NVMTL_LARGE_IMG_POOL=0 (control) each
//     create takes its own RM allocation; the test script asserts default <= 0.5x control and <= 1.5 ms mean.
// No force dylib needed: the NVMTL device is enumerated in MTLCopyAllDevices and the allow-list is '*' for apps.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdint.h>

static int g_fail = 0;
static void ok(const char *what)  { printf("PASS %s\n", what); fflush(stdout); }
static void bad(const char *what) { printf("FAIL %s\n", what); fflush(stdout); g_fail++; }
static double ms(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6; }

static id<MTLDevice> pick_nv(void)
{
    NSArray<id<MTLDevice>> *devs = MTLCopyAllDevices();
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound) return d;
    }
    return nil;
}
static IOSurfaceRef mk_surface(size_t w, size_t h, size_t bpp)
{
    size_t row = ((w * bpp + 31) / 32) * 32;
    NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                             (id)kIOSurfaceBytesPerRow: @(row), (id)kIOSurfaceBytesPerElement: @(bpp),
                             (id)kIOSurfaceAllocSize: @(row * h), (id)kIOSurfacePixelFormat: @(0x42475241) };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}
static id<MTLTexture> wrap(id<MTLDevice> dev, IOSurfaceRef s, size_t w, size_t h, MTLPixelFormat pf, size_t bpp)
{
    size_t row = ((w * bpp + 31) / 32) * 32;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModeManaged;
    (void)row;
    return [dev newTextureWithDescriptor:d iosurface:s plane:0];
}
// Writes a deterministic nonzero pattern to w*h texels of `bpp` bytes through replaceRegion and reads it back through
// getBytes; returns the number of mismatching texels.
static size_t roundtrip(id<MTLTexture> t, size_t w, size_t h, size_t bpp, uint32_t seed)
{
    const size_t bytes = w * h * bpp;
    uint8_t *src = malloc(bytes), *dst = calloc(1, bytes);
    if (!src || !dst) { free(src); free(dst); return (size_t)-1; }
    for (size_t y = 0; y < h; y++) for (size_t x = 0; x < w; x++) {
        uint8_t *p = src + (y * w + x) * bpp;
        for (size_t c = 0; c < bpp; c++) p[c] = (uint8_t)((x * 131u + y * 197u + c * 53u + seed * 29u + 7u) & 0xFFu);
    }
    [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:src bytesPerRow:(NSUInteger)(w * bpp)];
    [t getBytes:dst bytesPerRow:(NSUInteger)(w * bpp) fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    size_t bad = 0;
    for (size_t k = 0; k < bytes; k++) if (dst[k] != src[k]) bad++;
    free(src); free(dst);
    return bad;
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        (void)argc; (void)argv;
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("FAIL no NVMTL device\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);

        // --- correctness: 3 live RGBA16Float CI-shaped surfaces + 2 live 1536x1024 BGRA8 surfaces ---
        const size_t W1 = 2158, H1 = 151, BPP1 = 8;
        NSMutableArray *s1 = [NSMutableArray arrayWithCapacity:3], *t1 = [NSMutableArray arrayWithCapacity:3];
        for (int i = 0; i < 3; i++) {
            IOSurfaceRef s = mk_surface(W1, H1, BPP1);
            id<MTLTexture> t = s ? wrap(dev, s, W1, H1, MTLPixelFormatRGBA16Float, BPP1) : nil;
            if (!s || !t) { bad("RGBA16Float IOSurface wrapper create"); break; }
            [s1 addObject:(__bridge id)s]; [t1 addObject:t]; CFRelease(s);
        }
        size_t bad1 = 0;
        if (t1.count == 3) {
            for (int i = 0; i < 3; i++) bad1 += roundtrip(t1[i], W1, H1, BPP1, (uint32_t)i);
            printf("pattern 2158x151 RGBA16Float x3 live: bad=%zu\n", bad1);
            if (bad1 == 0) ok("pooled RGBA16Float IOSurface private images round-trip a non-uniform pattern");
            else bad("pooled RGBA16Float IOSurface pattern");
        }
        [t1 removeAllObjects]; [s1 removeAllObjects];

        const size_t W2 = 1536, H2 = 1024, BPP2 = 4;
        NSMutableArray *s2 = [NSMutableArray arrayWithCapacity:2], *t2 = [NSMutableArray arrayWithCapacity:2];
        for (int i = 0; i < 2; i++) {
            IOSurfaceRef s = mk_surface(W2, H2, BPP2);
            id<MTLTexture> t = s ? wrap(dev, s, W2, H2, MTLPixelFormatBGRA8Unorm, BPP2) : nil;
            if (!s || !t) { bad("BGRA8 IOSurface wrapper create"); break; }
            [s2 addObject:(__bridge id)s]; [t2 addObject:t]; CFRelease(s);
        }
        size_t bad2 = 0;
        if (t2.count == 2) {
            for (int i = 0; i < 2; i++) bad2 += roundtrip(t2[i], W2, H2, BPP2, (uint32_t)(10 + i));
            printf("pattern 1536x1024 BGRA8 x2 live: bad=%zu\n", bad2);
            if (bad2 == 0) ok("pooled BGRA8 IOSurface private images round-trip a non-uniform pattern");
            else bad("pooled BGRA8 IOSurface pattern");
        }
        [t2 removeAllObjects]; [s2 removeAllObjects];

        // --- timing: warm one wrapper so the pool block exists, then create 6 fresh wrappers alive ---
        {
            IOSurfaceRef sq = mk_surface(W1, H1, BPP1);
            id<MTLTexture> tq = sq ? wrap(dev, sq, W1, H1, MTLPixelFormatRGBA16Float, BPP1) : nil;
            if (!tq) bad("warm-up RGBA16Float wrapper");
            tq = nil; if (sq) CFRelease(sq);
        }
        const int N = 6;
        NSMutableArray *ks = [NSMutableArray arrayWithCapacity:N], *kt = [NSMutableArray arrayWithCapacity:N];
        for (int i = 0; i < N; i++) { IOSurfaceRef s = mk_surface(W1, H1, BPP1); if (s) { [ks addObject:(__bridge id)s]; CFRelease(s); } }
        double per[8]; int nulls = 0;
        for (int i = 0; i < N && i < (int)ks.count; i++) {
            IOSurfaceRef s = (__bridge IOSurfaceRef)ks[i];
            double a = ms();
            @autoreleasepool { id<MTLTexture> t = wrap(dev, s, W1, H1, MTLPixelFormatRGBA16Float, BPP1); if (t) [kt addObject:t]; else nulls++; }
            per[i] = ms() - a;
        }
        if ((int)ks.count < N) nulls += N - (int)ks.count;
        double total = 0, mx = 0;
        for (int i = 0; i < N && i < (int)ks.count; i++) { total += per[i]; if (per[i] > mx) mx = per[i]; }
        printf("TIMING shape=2158x151_rgba16f n=%d nulls=%d total_ms=%.2f mean_ms=%.3f max_ms=%.3f\n",
               N, nulls, total, total / N, mx);
        if (nulls == 0 && (int)kt.count == N) ok("6 fresh RGBA16Float IOSurface wrappers created");
        else bad("RGBA16Float IOSurface wrapper creation");
        [kt removeAllObjects]; [ks removeAllObjects];

        if (g_fail == 0) { printf("RESULT OK\n"); return 0; }
        printf("RESULT FAIL (%d)\n", g_fail); return 1;
    }
}
