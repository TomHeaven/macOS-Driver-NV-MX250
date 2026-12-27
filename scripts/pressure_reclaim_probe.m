// pressure_reclaim_probe (test165): exercises the NVMTLDriver plugin's VRAM-pressure reclaim of parked cache through
// ordinary Metal API. scripts/pressure_reclaim_test.sh coordinates two processes:
//   fill [hold_seconds] [holdfile]
//       Fills VRAM with private RGBA8 textures in descending sizes (512 MiB down to 64 KiB, direct per-image
//       allocations: the test sets NVMTL_LARGE_IMG_POOL=0 NVMTL_IMAGE_POOL=0 for this process) until the driver
//       refuses a texture, then prints FILL_READY and sleeps holding every texture, so another process sees the
//       card full. When <holdfile>.release appears it drops the two smallest held textures, prints RELEASED and
//       touches <holdfile>.released (test166): that gives the main probe a few hundred KiB of free VRAM for the
//       tiny device-local submission metadata, so the verification blit is deterministic even when VRAM is 100%
//       full and the target fell back to system memory.
//   main <holdfile> [sparse|plain]
//       Parks cache: three 2048x2048 private RGBA8 textures (16 MB each -> 32 MiB large single-sample image-pool
//       blocks that park empty when dropped) and a 3 MiB private MTLBuffer (a parked device-local Private buffer
//       in the buffer park). Prints PARKED and waits for <holdfile> to appear (created by the test once the fill
//       process holds VRAM). Then creates a private MTLBuffer while VRAM is full:
//         sparse (default): 2 MiB -> the res3 stable-address sparse path that used to fall back to system memory;
//         plain:            512 KiB -> the ordinary non-sparse private buffer path.
//       After creating the target it touches <holdfile>.release, waits for <holdfile>.released (bounded), then
//       uses the target in a blit fill and waits on the command buffer, proving it works.
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -o tmp/pressure_reclaim_probe scripts/pressure_reclaim_probe.m
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static id<MTLDevice> pick_nv(void)
{
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}

static id<MTLTexture> mk_tex(id<MTLDevice> dev, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.pixelFormat = MTLPixelFormatRGBA8Unorm; td.width = w; td.height = h;
    td.mipmapLevelCount = 1; td.textureType = MTLTextureType2D;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate; td.sampleCount = 1;
    return [dev newTextureWithDescriptor:td];
}

static void sleep_s(double s)
{
    if (s <= 0) return;
    struct timespec req;
    req.tv_sec = (time_t)s; req.tv_nsec = (long)((s - (double)req.tv_sec) * 1e9);
    if (req.tv_nsec < 0) req.tv_nsec = 0;
    while (nanosleep(&req, &req) != 0) {}
}

static int run_fill(double hold_s, const char *holdfile)
{
    id<MTLDevice> dev = pick_nv();
    if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
    printf("device: %s\n", [[dev name] UTF8String]);
    NSMutableArray *hold = [NSMutableArray array];
    size_t held_sizes[256]; unsigned nheld = 0;
    const size_t sizes[] = {
        512u << 20, 256u << 20, 128u << 20, 64u << 20, 32u << 20, 16u << 20, 8u << 20, 4u << 20,
        2u << 20, 1u << 20, 512u << 10, 256u << 10, 128u << 10, 64u << 10
    };
    unsigned long long held = 0;
    for (size_t si = 0; si < sizeof sizes / sizeof sizes[0]; si++) {
        const size_t sz = sizes[si];
        const unsigned long long pixels = sz / 4;
        const NSUInteger w = 16384;
        const NSUInteger h = (NSUInteger)(pixels / w);
        if (h < 1 || (unsigned long long)w * h * 4 != sz) { printf("FAIL fill size %zu\n", sz); return 3; }
        unsigned made = 0;
        for (unsigned a = 0; a < 16; a++) {
            id<MTLTexture> t = mk_tex(dev, w, h);
            if (!t) break;
            [hold addObject:t];
            if (nheld < sizeof held_sizes / sizeof held_sizes[0]) held_sizes[nheld++] = sz;
            held += sz;
            made++;
        }
        printf("fill %zu KiB: %u made\n", sz >> 10, made); fflush(stdout);
    }
    printf("FILL_READY textures=%lu held_mib=%llu\n", (unsigned long)hold.count, held >> 20); fflush(stdout);
    char rel[4096], done[4096];
    rel[0] = done[0] = 0;
    if (holdfile && holdfile[0]) {
        snprintf(rel, sizeof rel, "%s.release", holdfile);
        snprintf(done, sizeof done, "%s.released", holdfile);
    }
    int released = 0;
    struct timespec t0, now;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (;;) {
        if (!released && rel[0] && access(rel, F_OK) == 0) {
            released = 1;
            size_t freed_kib = 0; int nd = 0;
            while (nd < 2 && nheld > 0) {
                size_t s = held_sizes[--nheld];
                [hold removeLastObject];
                freed_kib += s >> 10;
                nd++;
            }
            printf("RELEASED %zu KiB (%d textures)\n", freed_kib, nd); fflush(stdout);
            if (done[0]) { FILE *f = fopen(done, "w"); if (f) fclose(f); }
        }
        clock_gettime(CLOCK_MONOTONIC, &now);
        const double el = (double)(now.tv_sec - t0.tv_sec) + (double)(now.tv_nsec - t0.tv_nsec) / 1e9;
        if (el >= hold_s) break;
        sleep_s(0.05);
    }
    return 0;
}

static int run_main(const char *holdfile, int sparse)
{
    id<MTLDevice> dev = pick_nv();
    if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
    printf("device: %s mode=%s\n", [[dev name] UTF8String], sparse ? "sparse" : "plain");
    @autoreleasepool {
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = mk_tex(dev, 2048, 2048);
            if (!t) { printf("FAIL park texture %d -> nil\nRESULT FAIL\n", i); return 3; }
        }
    }   // all three dropped: their 32 MiB large-image-pool blocks park empty
    @autoreleasepool {
        id<MTLBuffer> bp = [dev newBufferWithLength:(3u << 20) options:MTLResourceStorageModePrivate];
        if (!bp) { printf("FAIL park 3 MiB private buffer -> nil\nRESULT FAIL\n"); return 3; }
    }   // dropped: parked in the buffer park as a device-local Private buffer
    sleep_s(0.1);
    printf("PARKED\n"); fflush(stdout);
    int seen = 0;
    for (int i = 0; i < 600; i++) {
        if (access(holdfile, F_OK) == 0) { seen = 1; break; }
        sleep_s(0.05);
    }
    if (!seen) { printf("FAIL holdfile %s timeout\nRESULT FAIL\n", holdfile); return 4; }
    const size_t want = sparse ? (2u << 20) : (512u << 10);
    id<MTLBuffer> target = [dev newBufferWithLength:want options:MTLResourceStorageModePrivate];
    if (!target) { printf("FAIL target %zu bytes -> nil\nRESULT FAIL\n", want); return 5; }
    printf("created target %zu bytes (%s)\n", want, sparse ? "sparse" : "plain"); fflush(stdout);
    {
        char rel[4096], done[4096];
        snprintf(rel, sizeof rel, "%s.release", holdfile);
        snprintf(done, sizeof done, "%s.released", holdfile);
        FILE *f = fopen(rel, "w");
        if (f) fclose(f);
        for (int i = 0; i < 200; i++) {
            if (access(done, F_OK) == 0) break;
            sleep_s(0.05);
        }
        sleep_s(0.05);
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be fillBuffer:target range:NSMakeRange(0, want) value:0x5A];
    [be endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const int ok = (cb.status == MTLCommandBufferStatusCompleted);
    printf("target blit status=%ld err=%s\n", (long)cb.status,
           cb.error ? [[cb.error localizedDescription] UTF8String] : "-");
    fflush(stdout);
    target = nil;
    printf("%s\n", ok ? "RESULT OK" : "RESULT FAIL");
    return ok ? 0 : 6;
}

static int run_park(const char *exitfile)
{
    id<MTLDevice> dev = pick_nv();
    if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
    printf("device: %s mode=park\n", [[dev name] UTF8String]); fflush(stdout);
    @autoreleasepool {
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> t = mk_tex(dev, 2048, 2048);
            if (!t) { printf("FAIL park texture %d -> nil\nRESULT FAIL\n", i); return 3; }
        }
    }   // three 16 MB textures dropped: their 32 MiB large-image-pool block parks empty
    @autoreleasepool {
        id<MTLBuffer> bp = [dev newBufferWithLength:(3u << 20) options:MTLResourceStorageModePrivate];
        if (!bp) { printf("FAIL park 3 MiB private buffer -> nil\nRESULT FAIL\n"); return 3; }
    }   // dropped: parked in the buffer park as a device-local Private buffer
    sleep_s(0.1);
    printf("PARKED\n"); fflush(stdout);
    for (int i = 0; i < 1200; i++) {
        if (exitfile && access(exitfile, F_OK) == 0) return 0;
        sleep_s(0.05);
    }
    return 0;
}

static int run_target(const char *gofile, const char *blitfile, int sparse)
{
    id<MTLDevice> dev = pick_nv();
    if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
    printf("device: %s mode=target=%s\n", [[dev name] UTF8String], sparse ? "sparse" : "plain"); fflush(stdout);
    int seen = 0;
    for (int i = 0; i < 6000; i++) {
        if (access(gofile, F_OK) == 0) { seen = 1; break; }
        sleep_s(0.01);
    }
    if (!seen) { printf("FAIL go file %s timeout\nRESULT FAIL\n", gofile); return 4; }
    const size_t want = sparse ? (2u << 20) : (512u << 10);
    id<MTLBuffer> target = [dev newBufferWithLength:want options:MTLResourceStorageModePrivate];
    if (!target) { printf("FAIL target %zu bytes -> nil\nRESULT FAIL\n", want); return 5; }
    printf("created target %zu bytes (%s)\n", want, sparse ? "sparse" : "plain"); fflush(stdout);
    seen = 0;
    for (int i = 0; i < 6000; i++) {
        if (access(blitfile, F_OK) == 0) { seen = 1; break; }
        sleep_s(0.01);
    }
    if (!seen) { printf("FAIL blit file %s timeout\nRESULT FAIL\n", blitfile); return 6; }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be fillBuffer:target range:NSMakeRange(0, want) value:0x5A];
    [be endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const int ok = (cb.status == MTLCommandBufferStatusCompleted);
    printf("target blit status=%ld err=%s\n", (long)cb.status,
           cb.error ? [[cb.error localizedDescription] UTF8String] : "-");
    fflush(stdout);
    target = nil;
    printf("%s\n", ok ? "RESULT OK" : "RESULT FAIL");
    return ok ? 0 : 7;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc >= 2 && !strcmp(argv[1], "fill")) return run_fill(argc > 2 ? atof(argv[2]) : 20.0, argc > 3 ? argv[3] : NULL);
        if (argc >= 3 && !strcmp(argv[1], "main")) {
            int sparse = 1;
            if (argc > 3 && !strcmp(argv[3], "plain")) sparse = 0;
            return run_main(argv[2], sparse);
        }
        if (argc >= 3 && !strcmp(argv[1], "park")) return run_park(argv[2]);
        if (argc >= 5 && !strcmp(argv[1], "target")) return run_target(argv[2], argv[3], strcmp(argv[4], "plain") != 0);
        printf("usage: %s fill [hold_s] [holdfile] | main <holdfile> [sparse|plain] | park <exitfile> | target <gofile> <blitfile> <sparse|plain>\n", argv[0]);
        return 2;
    }
}
