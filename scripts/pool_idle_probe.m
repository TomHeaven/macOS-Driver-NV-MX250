// pool_idle_probe (test164): verifies the NVMTL background pool idle reaper from the outside.
// Creates a 2048x2048 RGBA8 private 2D texture (16 MB -> the large single-sample image pool, a 32 MiB tiled
// VRAM block), drops it so the block parks empty, sleeps without making any further Metal call, then creates the
// same texture again. The plugin log shows whether the reaper freed the parked block after NVMTL_POOL_IDLE_S
// (default 30 s) or the next create simply reused the still-parked block.
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -o tmp/pool_idle_probe scripts/pool_idle_probe.m
// Usage: pool_idle_probe [sleep_seconds] [width] [height]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static id<MTLDevice> pick_nv(void)
{
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound) return d;
    }
    return nil;
}

static id<MTLTexture> mk(id<MTLDevice> dev, int w, int h)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.pixelFormat = MTLPixelFormatRGBA8Unorm; td.width = (NSUInteger)w; td.height = (NSUInteger)h;
    td.mipmapLevelCount = 1; td.textureType = MTLTextureType2D;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate; td.sampleCount = 1;
    return [dev newTextureWithDescriptor:td];
}

static double now_s(void)
{
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        double wait_s = argc > 1 ? atof(argv[1]) : 3.0;
        int w = argc > 2 ? atoi(argv[2]) : 2048;
        int h = argc > 3 ? atoi(argv[3]) : 2048;
        if (wait_s < 0) wait_s = 0;
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLTexture> a = mk(dev, w, h);
        if (!a) { printf("FAIL create a %dx%d\nRESULT FAIL\n", w, h); return 3; }
        printf("created a %dx%d\n", w, h); fflush(stdout);
        a = nil;   // last reference: MTLTexture dealloc returns its pooled range; the block parks empty
        printf("dropped a; sleeping %.2f s without any Metal call\n", wait_s); fflush(stdout);
        double t0 = now_s();
        struct timespec req;
        req.tv_sec = (time_t)wait_s;
        req.tv_nsec = (long)((wait_s - (double)(time_t)wait_s) * 1e9);
        if (req.tv_nsec < 0) req.tv_nsec = 0;
        while (nanosleep(&req, &req) != 0) {}
        printf("slept %.2f s\n", now_s() - t0); fflush(stdout);
        id<MTLTexture> b = mk(dev, w, h);
        if (!b) { printf("FAIL create b %dx%d\nRESULT FAIL\n", w, h); return 4; }
        printf("created b %dx%d\n", w, h); fflush(stdout);
        b = nil;
        printf("RESULT OK\n");
        return 0;
    }
}
