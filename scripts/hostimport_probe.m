// hostimport_probe: exercises the VK_EXT_external_memory_host paths the NVMTL plugin takes once NVK advertises
// host-pointer import (NVRMLegacy NV_ESC_REGISTER_FD + device-node NVOS02 for the control connection's client):
//   1) newBufferWithBytesNoCopy over page-aligned caller pages -> GPU compute reads them (zero-copy import)
//   2) IOSurface-backed texture clear -> CPU reads the surface's own pages (surface-out host copy path)
//   3) 1024x1024 and 3000x2000 IOSurface clear/readback (multi-page host import; the 3000x2000 allocation size
//      24,000,000 is not a multiple of 4096, the case the host readback length must round up to whole pages)
//   4) deferred bind-time surface-in (NVMTL_SURFIN_DEFER): a render pass samples a 1280x720 IOSurface texture via
//      setFragmentTexture every frame (PowerPoint's slideshow shape); the sampled pixels must match each frame written
//      (no stale/torn/reordered frame while the upload runs on the nvmtl-surfin worker and the part is held)
// Built as tmp/nvmtltest so the plugin's built-in allow-list admits this process.
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -o nvmtltest scripts/hostimport_probe.m
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <stdlib.h>
#include <time.h>
#include <stdint.h>
#include <math.h>

static int g_fail = 0;
static void ok(const char *what)  { printf("PASS %s\n", what); fflush(stdout); }
static void bad(const char *what) { printf("FAIL %s\n", what); fflush(stdout); g_fail++; }

static id<MTLDevice> pick_nv(void)
{
    NSArray<id<MTLDevice>> *devs = MTLCopyAllDevices();
    printf("MTLCopyAllDevices: %lu device(s)\n", (unsigned long)devs.count);
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        printf("  device '%s'\n", [n UTF8String]);
        if ([n rangeOfString:@"NVIDIA" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"GeForce" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [n rangeOfString:@"MX" options:NSCaseInsensitiveSearch].location != NSNotFound) return d;
    }
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound) return d;
    }
    return nil;
}

static int test_imported_buffer(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    // mmap is page aligned and this length is a whole number of 4 KB pages (16 pages).
    const NSUInteger len = 65536;
    void *raw = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (raw == MAP_FAILED) { bad("mmap"); return 1; }
    if ((uintptr_t)raw & 4095) { bad("mmap not page aligned"); return 1; }
    const NSUInteger n = len / sizeof(uint32_t);
    uint32_t *in = (uint32_t *)raw;
    for (NSUInteger i = 0; i < n; i++) in[i] = 0x1000u + (uint32_t)i * 7u;

    id<MTLBuffer> ibuf = nil;
    {
        @autoreleasepool {
            ibuf = [nv newBufferWithBytesNoCopy:raw length:len options:MTLResourceStorageModeShared deallocator:nil];
            if (!ibuf) { bad("newBufferWithBytesNoCopy"); return 1; }
            printf("imported buffer: %s contents=%p raw=%p\n", [[ibuf description] UTF8String], [ibuf contents], raw);
            if ([ibuf contents] != raw) bad("imported buffer contents is not the caller's pointer");
            else ok("newBufferWithBytesNoCopy keeps the caller's pages");

            id<MTLBuffer> out = [nv newBufferWithLength:len options:MTLResourceStorageModeShared];
            if (!out) { bad("newBufferWithLength(out)"); return 1; }
            memset([out contents], 0, len);

            NSString *src = @"#include <metal_stdlib>\n"
                             "using namespace metal;\n"
                             "kernel void xormix(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint id [[thread_position_in_grid]]) { out[id] = in[id] ^ 0x55AA55AAu; }\n";
            NSError *err = nil;
            id<MTLLibrary> lib = [nv newLibraryWithSource:src options:nil error:&err];
            id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"xormix"] : nil;
            id<MTLComputePipelineState> pso = fn ? [nv newComputePipelineStateWithFunction:fn error:&err] : nil;
            if (!pso) { bad("compute pipeline for imported buffer"); printf("  %s\n", err ? [[err localizedDescription] UTF8String] : ""); return 1; }
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce setBuffer:ibuf offset:0 atIndex:0];
            [ce setBuffer:out offset:0 atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake(n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if ([cb status] != MTLCommandBufferStatusCompleted) {
                printf("compute cb status %ld error: %s\n", (long)[cb status],
                       [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
                bad("compute on imported buffer did not complete");
                return 1;
            }
            const uint32_t *op = (const uint32_t *)[out contents];
            NSUInteger good = 0;
            for (NSUInteger i = 0; i < n; i++) if (op[i] == (in[i] ^ 0x55AA55AAu)) good++;
            printf("imported buffer readback: %lu/%lu words\n", (unsigned long)good, (unsigned long)n);
            if (good == n) ok("GPU reads the imported host buffer");
            else bad("GPU read of the imported host buffer");
            // ibuf goes away at the end of this pool; the caller's pages stay mapped for the process lifetime.
            (void)ibuf;
        }
    }
    return 0;
}

// Read-only caller pages (VM_PROT_READ, maxprot=1): QuartzCore's CA::OGL::MetalContext::copy_image_to_texture wraps
// exactly such 4 KB image pages in newTiledTextureWithBytesNoCopy (windowed PowerPoint creates six per playback).
// NVRMLegacy used to build the NVOS02 IOMemoryDescriptor with kIODirectionInOut, prepare() failed over a read-only
// mapping and RM reported NV_ERR_INVALID_ADDRESS, so NVMTL copied the pages and resynced them on every submission.
// The kext now retries with kIODirectionOut (device output = the GPU reads the pages, VM_PROT_READ; kIODirectionIn
// is device input = VM_PROT_WRITE and still failed), with a kernel snapshot as the last resort. The GPU must read
// the caller's pages.
static int test_readonly_import(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    const NSUInteger len = 4096;
    void *raw = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (raw == MAP_FAILED) { bad("readonly import: mmap"); return 1; }
    const NSUInteger n = len / sizeof(uint32_t);
    uint32_t *in = (uint32_t *)raw;
    for (NSUInteger i = 0; i < n; i++) in[i] = 0x2000u + (uint32_t)i * 13u;
    if (mprotect(raw, len, PROT_READ) != 0) { bad("readonly import: mprotect(PROT_READ)"); return 1; }
    id<MTLBuffer> ibuf = nil;
    @autoreleasepool {
        ibuf = [nv newBufferWithBytesNoCopy:raw length:len options:MTLResourceStorageModeShared deallocator:nil];
        if (!ibuf) { bad("readonly import: newBufferWithBytesNoCopy"); return 1; }
        if ([ibuf contents] != raw) bad("readonly import: buffer contents is not the caller's pointer");
        else ok("readonly import: newBufferWithBytesNoCopy accepts read-only pages");
        if (!getenv("NVMTL_RO_GPU")) {
            // No GPU submission here: on a kext without the read-only import the buffer is a COPY whose completion
            // writes the caller's bytes back with memcpy, which SIGBUSes on a VM_PROT_READ page. The script reads
            // ioreg hostRoImports / the plugin log to tell zero-copy from the copy fallback, then reruns this test
            // with NVMTL_RO_ONLY=1 NVMTL_RO_GPU=1 to prove the GPU reads the pages.
            (void)ibuf;
            return 0;
        }
        id<MTLBuffer> out = [nv newBufferWithLength:len options:MTLResourceStorageModeShared];
        if (!out) { bad("readonly import: out buffer"); return 1; }
        memset([out contents], 0, len);
        NSString *src = @"#include <metal_stdlib>\n"
                         "using namespace metal;\n"
                         "kernel void roread(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint id [[thread_position_in_grid]]) { out[id] = in[id] * 3u + 7u; }\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [nv newLibraryWithSource:src options:nil error:&err];
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"roread"] : nil;
        id<MTLComputePipelineState> pso = fn ? [nv newComputePipelineStateWithFunction:fn error:&err] : nil;
        if (!pso) { bad("readonly import: compute pipeline"); return 1; }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:pso];
        [ce setBuffer:ibuf offset:0 atIndex:0];
        [ce setBuffer:out offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            bad("readonly import: compute command buffer did not complete");
            return 1;
        }
        const uint32_t *op = (const uint32_t *)[out contents];
        NSUInteger good = 0;
        for (NSUInteger i = 0; i < n; i++) if (op[i] == in[i] * 3u + 7u) good++;
        printf("readonly import readback: %lu/%lu words\n", (unsigned long)good, (unsigned long)n);
        if (good == n) ok("readonly import: GPU reads read-only caller pages (zero-copy path)");
        else { bad("readonly import: GPU read of read-only caller pages"); return 1; }
        (void)ibuf;
    }
    // raw stays mapped for the process lifetime (same as test_imported_buffer): deferred free must never miss pages.
    return 0;
}

static int test_iosurface(id<MTLDevice> nv, id<MTLCommandQueue> q, uint32_t w, uint32_t h)
{
    NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                             (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                             (id)kIOSurfaceAllocSize: @(w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surf) { bad("IOSurfaceCreate"); return 1; }
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    sd.storageMode = MTLStorageModeShared;
    id<MTLTexture> st = [nv newTextureWithDescriptor:sd iosurface:surf plane:0];
    if (!st) { bad("newTextureWithDescriptor:iosurface:"); CFRelease(surf); return 1; }
    MTLRenderPassDescriptor *sp = [MTLRenderPassDescriptor renderPassDescriptor];
    sp.colorAttachments[0].texture = st;
    sp.colorAttachments[0].loadAction = MTLLoadActionClear;
    sp.colorAttachments[0].storeAction = MTLStoreActionStore;
    sp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.5, 1.0); // BGRA 128 0 255 255
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:sp];
    [re endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) {
        printf("iosurface %ux%u render status %ld error: %s\n", w, h, (long)[cb status],
               [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
        bad("IOSurface render");
    } else {
        int stride = 0, good = 1; uint32_t first[4] = {0,0,0,0};
        if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) { bad("IOSurfaceLock"); }
        else {
            stride = (int)IOSurfaceGetBytesPerRow(surf);
            const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
            if (!base || stride < (int)(w * 4)) good = 0;
            else {
                for (uint32_t y = 0; y < h && good; y++) {
                    const uint8_t *row = base + (size_t)y * (size_t)stride;
                    for (uint32_t x = 0; x < w; x++) {
                        const uint8_t *p = row + (size_t)x * 4;
                        // 0.5 rounds to 127 or 128 depending on the hardware's rounding; both are 0.5*255.
                        if (p[0] < 126 || p[0] > 129 || p[1] > 2 || p[2] < 253 || p[3] < 254) {
                            if (first[0] == 0 && first[1] == 0 && first[2] == 0 && first[3] == 0) {
                                first[0] = p[0]; first[1] = p[1]; first[2] = p[2]; first[3] = p[3];
                                printf("  mismatch at %u,%u: %u %u %u %u\n", x, y, p[0], p[1], p[2], p[3]);
                            }
                            good = 0; break;
                        }
                    }
                }
            }
            IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
        }
        printf("iosurface %ux%u readback: stride %d, %s\n", w, h, stride, good ? "blue 127-128, green 0, red 255, alpha 255" : "MISMATCH");
        if (good) {
            char msg[96]; snprintf(msg, sizeof msg, "IOSurface %ux%u visible in system memory (surface-out host path)", w, h);
            ok(msg);
        } else bad("IOSurface visible in system memory");
    }
    CFRelease(surf);
    return 0;
}


// Full-image blit (image->image) into the slideshow-shaped 3000x2000 IOSurface texture, then read the surface's
// pages.  Exercises the NVK copy-engine path for both the texture-to-texture blit and the surface-out readback.
static int test_copy_iosurface_full(id<MTLDevice> nv, id<MTLCommandQueue> q, uint32_t w, uint32_t h)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> src = [nv newTextureWithDescriptor:td];
    if (!src) { bad("copy source texture"); return 1; }
    NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                             (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                             (id)kIOSurfaceAllocSize: @(w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surf) { bad("IOSurfaceCreate(copy)"); return 1; }
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    sd.storageMode = MTLStorageModeShared;
    id<MTLTexture> dst = [nv newTextureWithDescriptor:sd iosurface:surf plane:0];
    if (!dst) { bad("copy destination surface texture"); CFRelease(surf); return 1; }
    id<MTLCommandBuffer> cb = [q commandBuffer];
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = src; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.10, 0.20, 0.30, 1.0);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp]; [re endEncoding];
    }
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp]; [re endEncoding];
    }
    {
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                  toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [be endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) {
        printf("copy %ux%u status %ld error: %s\n", w, h, (long)[cb status],
               [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
        bad("copy texture-to-texture command buffer");
    } else {
        int stride = 0, good = 1; uint32_t first[4] = {0, 0, 0, 0};
        if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) bad("IOSurfaceLock(copy)");
        else {
            stride = (int)IOSurfaceGetBytesPerRow(surf);
            const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
            // clear (R 0.10, G 0.20, B 0.30, A 1.0) in BGRA memory order: B 76-77, G 51, R 25-26, A 255
            if (!base || stride < (int)(w * 4)) good = 0;
            else {
                for (uint32_t y = 0; y < h && good; y++) {
                    const uint8_t *row = base + (size_t)y * (size_t)stride;
                    for (uint32_t x = 0; x < w; x++) {
                        const uint8_t *p = row + (size_t)x * 4;
                        if (p[0] < 75 || p[0] > 78 || p[1] < 50 || p[1] > 52 ||
                            p[2] < 24 || p[2] > 27 || p[3] < 254) {
                            first[0] = p[0]; first[1] = p[1]; first[2] = p[2]; first[3] = p[3];
                            printf("  copy mismatch at %u,%u: %u %u %u %u\n", x, y, p[0], p[1], p[2], p[3]);
                            good = 0; break;
                        }
                    }
                }
            }
            IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
        }
        printf("copy %ux%u blit+surface readback: stride %d, %s\n", w, h, stride,
               good ? "blue 75-78, green 50-52, red 24-27, alpha 255" : "MISMATCH");
        if (good) { char msg[112]; snprintf(msg, sizeof msg, "full %ux%u texture blit + surface-out visible in system memory", w, h); ok(msg); }
        else bad("full texture blit + surface-out");
    }
    CFRelease(surf);
    return 0;
}

// Sub-region blit must keep the meta path and copy exactly the selected pixels.
static int test_copy_region(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    const uint32_t w = 256, h = 256, rx = 10, ry = 20, rw = 100, rh = 50;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> src = [nv newTextureWithDescriptor:td], dst = [nv newTextureWithDescriptor:td];
    if (!src || !dst) { bad("region copy textures"); return 1; }
    id<MTLCommandBuffer> cb = [q commandBuffer];
    for (int i = 0; i < 2; i++) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = i ? dst : src;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = i ? MTLClearColorMake(0.0, 0.0, 1.0, 1.0) : MTLClearColorMake(0.0, 1.0, 0.0, 1.0);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp]; [re endEncoding];
    }
    {
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(rx, ry, 0) sourceSize:MTLSizeMake(rw, rh, 1)
                  toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(rx, ry, 0)];
        [be endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) { bad("region copy command buffer"); return 0; }
    uint8_t *buf = calloc((size_t)h * w * 4, 1);
    if (!buf) { bad("region copy buffer"); return 1; }
    [dst getBytes:buf bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    int good = 1;
    for (uint32_t y = 0; y < h && good; y++) for (uint32_t x = 0; x < w; x++) {
        const uint8_t *p = buf + ((size_t)y * w + x) * 4;
        const int inside = x >= rx && x < rx + rw && y >= ry && y < ry + rh;
        if (inside ? (p[1] < 254 || p[0] > 1 || p[2] > 1) : (p[0] < 254 || p[1] > 1 || p[2] > 1)) {
            printf("  region mismatch at %u,%u: %u %u %u %u\n", x, y, p[0], p[1], p[2], p[3]);
            good = 0; break;
        }
    }
    free(buf);
    if (good) ok("sub-region blit copies only its rectangle");
    else bad("sub-region blit");
    return 0;
}

// Full-image replaceRegion (buffer->image) and getBytes (image->buffer) with a non-uniform pattern.
static int test_upload_full(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    (void)q;
    const uint32_t w = 256, h = 128;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [nv newTextureWithDescriptor:td];
    if (!tex) { bad("upload texture"); return 1; }
    uint8_t *in = malloc((size_t)w * h * 4);
    if (!in) { bad("upload buffer"); return 1; }
    for (uint32_t y = 0; y < h; y++) for (uint32_t x = 0; x < w; x++) {
        uint8_t *p = in + ((size_t)y * w + x) * 4;
        p[0] = 128; p[1] = (uint8_t)(y * 255 / (h - 1)); p[2] = (uint8_t)(x * 255 / (w - 1)); p[3] = 255;
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:in bytesPerRow:(NSUInteger)w * 4];
    uint8_t *out = calloc((size_t)w * h * 4, 1);
    if (!out) { free(in); bad("upload out buffer"); return 1; }
    [tex getBytes:out bytesPerRow:(NSUInteger)w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    int good = memcmp(in, out, (size_t)w * h * 4) == 0;
    if (!good) {
        for (size_t i = 0; i < (size_t)w * h * 4; i++) if (in[i] != out[i]) {
            printf("  upload mismatch at byte %zu: got %u want %u\n", i, out[i], in[i]); break; }
    }
    free(in); free(out);
    if (good) ok("full replaceRegion + getBytes round-trips every pixel");
    else bad("full replaceRegion + getBytes");
    return 0;
}

// Asynchronous host-pages surface-in (NVMTL_ASYNC_SURFACE_UPLOAD): a 1280x720 IOSurface (the video frame shape) is
// written by the CPU every frame and sampled by a compute kernel in the next command buffer. Each frame's sampled
// pixels must match the frame just written (no stale frame, no torn/partial upload), and the per-frame setTexture time
// drops from a full GPU round trip (synchronous knob NVMTL_ASYNC_SURFACE_UPLOAD=0) to a submit.
static double us_between(uint64_t a, uint64_t b) { return (double)(b - a) / 1000.0; }
static int cmp_double(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y ? 1 : 0; }
static uint32_t surf_pixel(uint32_t f, uint32_t px, uint32_t py) {
    return ((f * 29u + px * 2u + py) & 0xffu) | (((f * 7u + px + py) & 0xffu) << 8) | (((f * 13u + px * 3u + py * 5u) & 0xffu) << 16);
}
static void surf_fill(IOSurfaceRef surf, uint32_t w, uint32_t h, uint32_t f)
{
    uint8_t *base = (uint8_t *)IOSurfaceGetBaseAddress(surf);
    const size_t stride = IOSurfaceGetBytesPerRow(surf);
    for (uint32_t y = 0; y < h; y++) {
        uint8_t *row = base + (size_t)y * stride;
        for (uint32_t x = 0; x < w; x++) {
            uint8_t *p = row + (size_t)x * 4;
            const uint32_t v = surf_pixel(f, x, y);
            p[0] = (uint8_t)(v >> 16); p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v & 0xff); p[3] = 255;
        }
    }
}
static int test_surface_in_async(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    const uint32_t w = 1280, h = 720, N = 120;
    NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                             (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                             (id)kIOSurfaceAllocSize: @(w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surf) { bad("surface-in async IOSurfaceCreate"); return 1; }
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    sd.usage = MTLTextureUsageShaderRead;
    sd.storageMode = MTLStorageModeShared;
    id<MTLTexture> src = [nv newTextureWithDescriptor:sd iosurface:surf plane:0];
    if (!src) { bad("surface-in async texture"); CFRelease(surf); return 1; }
    NSString *str = @"#include <metal_stdlib>\n"
                     "using namespace metal;\n"
                     "kernel void sample64(texture2d<float, access::read> s [[texture(0)]], device uint *out [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
                     "  uint2 p = uint2(gid.x * 160u + 37u, gid.y * 90u + 41u);\n"
                     "  float4 c = s.read(p);\n"
                     "  out[gid.y * 8u + gid.x] = uint(c.r * 255.0f + 0.5f) | (uint(c.g * 255.0f + 0.5f) << 8) | (uint(c.b * 255.0f + 0.5f) << 16);\n"
                     "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [nv newLibraryWithSource:str options:nil error:&err];
    id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"sample64"] : nil;
    id<MTLComputePipelineState> pso = fn ? [nv newComputePipelineStateWithFunction:fn error:&err] : nil;
    if (!pso) { bad("surface-in async pipeline"); printf("  %s\n", err ? [[err localizedDescription] UTF8String] : ""); CFRelease(surf); return 1; }
    id<MTLBuffer> out = [nv newBufferWithLength:64 * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!out) { bad("surface-in async out buffer"); CFRelease(surf); return 1; }
    double *settex = (double *)calloc(N, sizeof(double));
    double *enc = (double *)calloc(N, sizeof(double));
    double *wait = (double *)calloc(N, sizeof(double));
    if (!settex || !enc || !wait) { free(settex); free(enc); free(wait); bad("surface-in async timing buffer"); CFRelease(surf); return 1; }
    uint32_t mismatch = 0, firstbad = 0, firstgot = 0, firstwant = 0, firstframe = 0;
    for (uint32_t f = 0; f < N; f++) {
        uint32_t seed = 0;
        if (IOSurfaceLock(surf, 0, &seed) != kIOReturnSuccess) { bad("surface-in async IOSurfaceLock(write)"); mismatch++; break; }
        surf_fill(surf, w, h, f);
        IOSurfaceUnlock(surf, 0, &seed);
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce setTexture:src atIndex:0];
            uint64_t t1 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            [ce setBuffer:out offset:0 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];
            uint64_t t2 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            [cb commit];
            [cb waitUntilCompleted];
            uint64_t t3 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            settex[f] = us_between(t0, t1); enc[f] = us_between(t0, t2); wait[f] = us_between(t2, t3);
            if ([cb status] != MTLCommandBufferStatusCompleted) { printf("  surface-in async cb status %ld at frame %u\n", (long)[cb status], f); mismatch++; break; }
            const uint32_t *got = (const uint32_t *)[out contents];
            for (uint32_t gy = 0; gy < 8; gy++) for (uint32_t gx = 0; gx < 8; gx++) {
                const uint32_t px = gx * 160u + 37u, py = gy * 90u + 41u;
                const uint32_t want = surf_pixel(f, px, py), g = got[gy * 8u + gx] & 0xffffffu;
                if (g != want) { if (!mismatch) { firstbad = gy * 8u + gx; firstgot = g; firstwant = want; firstframe = f; } mismatch++; }
            }
        }
    }
    double set_avg = 0, enc_avg = 0, wait_avg = 0, set_p90 = 0;
    if (!mismatch) {
        double *sorted = (double *)malloc(N * sizeof(double));
        for (uint32_t i = 0; i < N; i++) { set_avg += settex[i]; enc_avg += enc[i]; wait_avg += wait[i]; }
        set_avg /= N; enc_avg /= N; wait_avg /= N;
        if (sorted) { memcpy(sorted, settex, N * sizeof(double)); qsort(sorted, N, sizeof(double), cmp_double); set_p90 = sorted[(N * 9) / 10]; free(sorted); }
    }
    printf("surface-in async: frames %u/%u verified; setTexture avg %.1f us (p90 %.1f), encode avg %.1f us, commit+wait avg %.1f us (NVMTL_ASYNC_SURFACE_UPLOAD=%s)\n",
           N - mismatch, N, set_avg, set_p90, enc_avg, wait_avg, getenv("NVMTL_ASYNC_SURFACE_UPLOAD") ? getenv("NVMTL_ASYNC_SURFACE_UPLOAD") : "default");
    if (mismatch) {
        printf("  surface-in async MISMATCH x%u: frame %u sample %u got 0x%06x want 0x%06x\n", mismatch, firstframe, firstbad, firstgot, firstwant);
        bad("surface-in async frames match the IOSurface contents");
    } else ok("surface-in async: every sampled frame matched the IOSurface contents");
    // A committed-but-unwaited upload must be ordered before an immediate CPU readback (getBytes finishes the handle).
    {
        const uint32_t f = 777;
        uint32_t seed = 0;
        if (IOSurfaceLock(surf, 0, &seed) == kIOReturnSuccess) { surf_fill(surf, w, h, f); IOSurfaceUnlock(surf, 0, &seed); }
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce setTexture:src atIndex:0];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];
            [cb commit];
            uint32_t rb[16 * 16];
            memset(rb, 0, sizeof rb);
            [src getBytes:rb bytesPerRow:16 * 4 fromRegion:MTLRegionMake2D(37, 41, 16, 16) mipmapLevel:0];
            const uint32_t wv = surf_pixel(f, 37, 41);
            const uint32_t want = ((wv >> 16) & 0xffu) | (wv & 0xff00u) | ((wv & 0xffu) << 16);   // bytes in memory: B G R A
            const uint32_t gotv = rb[0] & 0xffffffu;
            if (gotv == want) ok("surface-in async: immediate getBytes observed the pending upload");
            else { printf("  surface-in async immediate getBytes got 0x%06x want 0x%06x\n", gotv, want); bad("surface-in async immediate getBytes"); }
            [cb waitUntilCompleted];
            const uint32_t *got = (const uint32_t *)[out contents];
            if ((got[0] & 0xffffffu) == (surf_pixel(f, 37, 41) & 0xffffffu)) ok("surface-in async: compute after an immediate readback still sees its frame");
            else bad("surface-in async compute after immediate readback");
        }
    }
    free(settex); free(enc); free(wait);
    CFRelease(surf);
    return 0;
}

// Deferred bind-time surface-in through setFragmentTexture (NVMTL_SURFIN_DEFER): PowerPoint's slideshow shape in
// miniature. A 1280x720 BGRA IOSurface is written by the CPU every frame and sampled by a render pass (an 8x8
// BGRA8Unorm target, the fragment shader reading 8x8 source pixels through [[texture(0)]]). The surface image rests in
// SHADER_READ_ONLY_OPTIMAL after its first upload and the graphics bind path never moves it, so every later changed
// frame is queued for the nvmtl-surfin worker and the command buffer part is held until the upload copy is on the
// queue. The sampled pixels must be the frame just written: an early/late upload or a part that ran out of order
// would sample the previous frame or a torn one.
static int test_surface_in_deferred_render(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    const uint32_t w = 1280, h = 720, N = 120, tw = 8, th = 8;
    NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                             (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                             (id)kIOSurfaceAllocSize: @(w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surf) { bad("deferred render IOSurfaceCreate"); return 1; }
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    sd.usage = MTLTextureUsageShaderRead;
    sd.storageMode = MTLStorageModeShared;
    id<MTLTexture> src = [nv newTextureWithDescriptor:sd iosurface:surf plane:0];
    if (!src) { bad("deferred render texture"); CFRelease(surf); return 1; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:tw height:th mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> dst = [nv newTextureWithDescriptor:td];
    if (!dst) { bad("deferred render target"); CFRelease(surf); return 1; }
    NSString *msl = @"#include <metal_stdlib>\n"
                     "using namespace metal;\n"
                     "vertex float4 vmain(uint vid [[vertex_id]]) {\n"
                     "  float2 p = float2((vid << 1) & 2u, vid & 2u);\n"
                     "  return float4(p * 2.0f - 1.0f, 0.0f, 1.0f);\n"
                     "}\n"
                     "fragment float4 fmain(float4 pos [[position]], texture2d<float, access::read> s [[texture(0)]]) {\n"
                     "  uint2 p = uint2(uint(pos.x) * 160u + 37u, uint(pos.y) * 90u + 41u);\n"
                     "  return s.read(p);\n"
                     "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [nv newLibraryWithSource:msl options:nil error:&err];
    id<MTLFunction> vfn = lib ? [lib newFunctionWithName:@"vmain"] : nil;
    id<MTLFunction> ffn = lib ? [lib newFunctionWithName:@"fmain"] : nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vfn; pd.fragmentFunction = ffn;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> pso = (vfn && ffn) ? [nv newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
    if (!pso) { bad("deferred render pipeline"); printf("  %s\n", err ? [[err localizedDescription] UTF8String] : ""); CFRelease(surf); return 1; }
    uint32_t mismatch = 0, firstframe = 0, firstbad = 0, firstgot = 0, firstwant = 0;
    double set_us = 0, set_first_us = -1, set_max_us = 0;
    uint32_t set_over1ms = 0;
    for (uint32_t f = 0; f < N; f++) {
        uint32_t seed = 0;
        if (IOSurfaceLock(surf, 0, &seed) != kIOReturnSuccess) { bad("deferred render IOSurfaceLock(write)"); mismatch++; break; }
        surf_fill(surf, w, h, f);
        IOSurfaceUnlock(surf, 0, &seed);
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:pso];
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            [re setFragmentTexture:src atIndex:0];
            const double set_this_us = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1000.0;
            if (f == 0) set_first_us = set_this_us;
            if (set_this_us > set_max_us) set_max_us = set_this_us;
            if (set_this_us > 1000.0) set_over1ms++;
            set_us += set_this_us;
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if ([cb status] != MTLCommandBufferStatusCompleted) { printf("  deferred render cb status %ld at frame %u\n", (long)[cb status], f); mismatch++; break; }
            uint32_t rb[tw * th];
            memset(rb, 0, sizeof rb);
            [dst getBytes:rb bytesPerRow:tw * 4 fromRegion:MTLRegionMake2D(0, 0, tw, th) mipmapLevel:0];
            for (uint32_t gy = 0; gy < th; gy++) for (uint32_t gx = 0; gx < tw; gx++) {
                const uint32_t v = surf_pixel(f, gx * 160u + 37u, gy * 90u + 41u);
                // surf_fill writes the bytes [B=v>>16, G=v>>8, R=v&0xff, A=255] into the surface; BGRA8Unorm
                // sampling and a BGRA8Unorm render target keep that byte order in memory
                const uint32_t want = ((v >> 16) & 0xffu) | (v & 0xff00u) | ((v & 0xffu) << 16) | 0xff000000u;
                const uint32_t g = rb[gy * tw + gx];
                int good = ((g >> 24) & 0xffu) == 0xffu;
                for (int sh = 0; sh < 24 && good; sh += 8) {
                    int d = (int)((g >> sh) & 0xffu) - (int)((want >> sh) & 0xffu);
                    if (d < -1 || d > 1) good = 0;
                }
                if (!good) { if (!mismatch) { firstbad = gy * tw + gx; firstgot = g; firstwant = want; firstframe = f; } mismatch++; }
            }
        }
    }
    printf("surface-in deferred render: frames %u/%u verified; setFragmentTexture avg %.1f us (first %.1f us, max %.1f us, >1ms %u)\n", N - mismatch, N, set_us / N, set_first_us, set_max_us, set_over1ms);
    if (mismatch) {
        printf("  surface-in deferred render MISMATCH x%u: frame %u sample %u got 0x%08x want 0x%06x\n", mismatch, firstframe, firstbad, firstgot, firstwant);
        bad("surface-in deferred render: every frame's sampled pixels match the frame just written");
    } else ok("surface-in deferred render: every frame's sampled pixels match the frame just written");
    CFRelease(surf);
    return mismatch ? 1 : 0;
}

// Fresh IOSurface first bound by a render pass and then sampled by a compute encoder in the SAME command buffer
// (NVMTL_SURFIN_FRESH): the render bind queues a deferred upload of the fresh (UNDEFINED-layout) image; the compute
// bind must complete that upload synchronously before prepare_sampled_image transitions the image to GENERAL. Both
// the render target and the compute output must hold the frame written before the command buffer.
static int test_surface_in_fresh_mixed(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    const uint32_t w = 256, h = 256, te = 8, N = 4;
    NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                             (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                             (id)kIOSurfaceAllocSize: @(w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
    IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (!surf) { bad("fresh mixed IOSurfaceCreate"); return 1; }
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    sd.usage = MTLTextureUsageShaderRead;
    sd.storageMode = MTLStorageModeShared;
    id<MTLTexture> src = [nv newTextureWithDescriptor:sd iosurface:surf plane:0];
    if (!src) { bad("fresh mixed texture"); CFRelease(surf); return 1; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:te height:te mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> dst = [nv newTextureWithDescriptor:td];
    if (!dst) { bad("fresh mixed render target"); CFRelease(surf); return 1; }
    NSString *msl = @"#include <metal_stdlib>\n"
                     "using namespace metal;\n"
                     "vertex float4 vmain(uint vid [[vertex_id]]) {\n"
                     "  float2 p = float2((vid << 1) & 2u, vid & 2u);\n"
                     "  return float4(p * 2.0f - 1.0f, 0.0f, 1.0f);\n"
                     "}\n"
                     "fragment float4 fmain(float4 pos [[position]], texture2d<float, access::read> s [[texture(0)]]) {\n"
                     "  uint2 p = uint2(uint(pos.x) * 20u + 3u, uint(pos.y) * 20u + 5u);\n"
                     "  return s.read(p);\n"
                     "}\n"
                     "kernel void sample64(texture2d<float, access::read> s [[texture(0)]], device uint *out [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
                     "  uint2 p = uint2(gid.x * 20u + 3u, gid.y * 20u + 5u);\n"
                     "  float4 c = s.read(p);\n"
                     "  out[gid.y * 8u + gid.x] = uint(c.r * 255.0f + 0.5f) | (uint(c.g * 255.0f + 0.5f) << 8) | (uint(c.b * 255.0f + 0.5f) << 16);\n"
                     "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [nv newLibraryWithSource:msl options:nil error:&err];
    id<MTLFunction> vfn = lib ? [lib newFunctionWithName:@"vmain"] : nil;
    id<MTLFunction> ffn = lib ? [lib newFunctionWithName:@"fmain"] : nil;
    id<MTLFunction> kfn = lib ? [lib newFunctionWithName:@"sample64"] : nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vfn; pd.fragmentFunction = ffn;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> rpso = (vfn && ffn) ? [nv newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
    id<MTLComputePipelineState> cpso = kfn ? [nv newComputePipelineStateWithFunction:kfn error:&err] : nil;
    if (!rpso || !cpso) { bad("fresh mixed pipelines"); printf("  %s\n", err ? [[err localizedDescription] UTF8String] : ""); CFRelease(surf); return 1; }
    id<MTLBuffer> out = [nv newBufferWithLength:te * te * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    if (!out) { bad("fresh mixed out buffer"); CFRelease(surf); return 1; }
    uint32_t mismatch = 0, firstframe = 0, which = 0;
    double bind0_us = -1;
    for (uint32_t f = 0; f < N; f++) {
        uint32_t seed = 0;
        if (IOSurfaceLock(surf, 0, &seed) != kIOReturnSuccess) { bad("fresh mixed IOSurfaceLock(write)"); mismatch++; break; }
        surf_fill(surf, w, h, f);
        IOSurfaceUnlock(surf, 0, &seed);
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:rpso];
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            [re setFragmentTexture:src atIndex:0];
            if (f == 0) bind0_us = (double)(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - t0) / 1000.0;
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:cpso];
            [ce setTexture:src atIndex:0];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(te, te, 1)];
            [ce endEncoding];
            uint64_t tc = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            [cb commit];
            [cb waitUntilCompleted];
            (void)tc;
            if ([cb status] != MTLCommandBufferStatusCompleted) { printf("  fresh mixed cb status %ld at frame %u\n", (long)[cb status], f); mismatch++; break; }
            uint32_t rb[te * te];
            memset(rb, 0, sizeof rb);
            [dst getBytes:rb bytesPerRow:te * 4 fromRegion:MTLRegionMake2D(0, 0, te, te) mipmapLevel:0];
            const uint32_t *got = (const uint32_t *)[out contents];
            for (uint32_t gy = 0; gy < te; gy++) for (uint32_t gx = 0; gx < te; gx++) {
                const uint32_t v = surf_pixel(f, gx * 20u + 3u, gy * 20u + 5u);
                const uint32_t wantR = ((v >> 16) & 0xffu) | (v & 0xff00u) | ((v & 0xffu) << 16) | 0xff000000u;
                const uint32_t gr = rb[gy * te + gx];
                int goodR = ((gr >> 24) & 0xffu) == 0xffu;
                for (int sh = 0; sh < 24 && goodR; sh += 8) {
                    int d = (int)((gr >> sh) & 0xffu) - (int)((wantR >> sh) & 0xffu);
                    if (d < -1 || d > 1) goodR = 0;
                }
                if (!goodR) { if (!mismatch) { firstframe = f; which = 1; } mismatch++; break; }
                const uint32_t gc = got[gy * te + gx] & 0xffffffu;
                if (gc != (v & 0xffffffu)) { if (!mismatch) { firstframe = f; which = 2; } mismatch++; break; }
            }
        }
    }
    printf("surface-in fresh mixed render+compute: frames %u/%u verified; first setFragmentTexture %.1f us\n", N - (mismatch ? 1 : 0), N, bind0_us);
    if (mismatch) {
        printf("  surface-in fresh mixed MISMATCH x%u: frame %u %s\n", mismatch, firstframe, which == 2 ? "compute output" : "render target");
        bad("surface-in fresh mixed: render and compute both see the frame just written");
    } else ok("surface-in fresh mixed: render and compute both see the frame just written");
    CFRelease(surf);
    return mismatch ? 1 : 0;
}

// Blit -> surface readback fusion: a full copy from a private 3000x2000 image to a single-plane IOSurface texture,
// recorded in a blit-only command buffer (PowerPoint's slideshow shape). The plugin records the copy from the source
// image straight into the surface's host pages instead of blitting into the surface's image and reading it back.
// Checks: the surface pages hold the cleared colour after the copied command buffer completes; the surface texture is
// still usable on the GPU afterwards (the next sample uploads the published host pages into the surface image); a
// second fused copy to the other surface of a pair picks up new contents; a command buffer that records another blit
// op after the copy still leaves the destination image and pages correct (the materialize fallback).
static int check_surface_color(IOSurfaceRef surf, uint32_t w, uint32_t h, float r, float g, float b, const char *what)
{
    const uint8_t er = (uint8_t)(r * 255.0f + 0.5f), eg = (uint8_t)(g * 255.0f + 0.5f), eb = (uint8_t)(b * 255.0f + 0.5f);
    int good = 1; int first[4] = {0, 0, 0, 0};
    if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) { bad(what); return 1; }
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    const size_t stride = IOSurfaceGetBytesPerRow(surf);
    if (!base || stride < (size_t)w * 4) good = 0;
    for (uint32_t y = 0; y < h && good; y++) {
        const uint8_t *row = base + (size_t)y * stride;
        for (uint32_t x = 0; x < w; x++) {
            const uint8_t *p = row + (size_t)x * 4;
            if (p[0] + 1 < eb || p[0] > eb + 1 || p[1] + 1 < eg || p[1] > eg + 1 ||
                p[2] + 1 < er || p[2] > er + 1 || p[3] < 254) {
                if (!first[0] && !first[1] && !first[2] && !first[3]) { first[0] = p[0]; first[1] = p[1]; first[2] = p[2]; first[3] = p[3]; }
                good = 0; break;
            }
        }
    }
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
    if (!good) printf("  %s: first mismatch B %d G %d R %d A %d (want B %d G %d R %d)\n", what, first[0], first[1], first[2], first[3], eb, eg, er);
    return good ? 0 : 1;
}
static void render_clear(id<MTLCommandQueue> q, id<MTLTexture> t, float r, float g, float b)
{
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, 1.0);
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re endEncoding];
    [cb commit]; [cb waitUntilCompleted];
}
static int test_blit_fusion(id<MTLDevice> nv, id<MTLCommandQueue> q)
{
    const uint32_t w = 3000, h = 2000;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> src = [nv newTextureWithDescriptor:td];
    if (!src) { bad("fusion src texture"); return 1; }
    IOSurfaceRef surf[2] = { NULL, NULL };
    id<MTLTexture> dst[2] = { nil, nil };
    for (int i = 0; i < 2; i++) {
        NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                                 (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(w * 4),
                                 (id)kIOSurfaceAllocSize: @(w * h * 4), (id)kIOSurfacePixelFormat: @(0x42475241) };
        surf[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
        sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        sd.storageMode = MTLStorageModeShared;
        dst[i] = surf[i] ? [nv newTextureWithDescriptor:sd iosurface:surf[i] plane:0] : nil;
        if (!surf[i] || !dst[i]) { bad("fusion surface texture"); if (surf[0]) CFRelease(surf[0]); if (surf[1]) CFRelease(surf[1]); return 1; }
    }
    // A blit-only command buffer, as PowerPoint records each slideshow present (copy the private image into the surface).
    const float col[3][3] = { {0.10f, 0.20f, 0.30f}, {0.60f, 0.25f, 0.75f}, {0.85f, 0.55f, 0.15f} };
    int bads = 0;
    for (int k = 0; k < 3; k++) {
        render_clear(q, src, col[k][0], col[k][1], col[k][2]);
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                      toTexture:dst[k & 1] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [be endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            if ([cb status] != MTLCommandBufferStatusCompleted) { bad("fusion blit command buffer"); bads++; break; }
        }
        char what[64]; snprintf(what, sizeof what, "fusion copy %d surface pages", k);
        if (check_surface_color(surf[k & 1], w, h, col[k][0], col[k][1], col[k][2], what)) bads++;
        else { char msg[96]; snprintf(msg, sizeof msg, "fusion: surface pages hold the source image after copy %d", k); ok(msg); }
    }
    // The surface texture must still be sampled correctly after the fused copy (its private image was stale until the
    // sample uploads the host pages).
    {
        NSString *ks = @"#include <metal_stdlib>\nusing namespace metal;\n"
                        "kernel void peek(texture2d<float, access::read> s [[texture(0)]], device float4 *out [[buffer(0)]], uint id [[thread_position_in_grid]]) {\n"
                        "  float4 c = s.read(uint2(5 + id * 17, 7 + id * 11)); out[id] = c;\n}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [nv newLibraryWithSource:ks options:nil error:&err];
        id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"peek"] : nil;
        id<MTLComputePipelineState> pso = fn ? [nv newComputePipelineStateWithFunction:fn error:&err] : nil;
        id<MTLBuffer> out = [nv newBufferWithLength:8 * sizeof(float) * 4 options:MTLResourceStorageModeShared];
        if (!pso || !out) { bad("fusion sample pipeline"); bads++; }
        else {
            @autoreleasepool {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:pso];
                [ce setTexture:dst[0] atIndex:0];   // last written by copy k=2 -> col[2]
                [ce setBuffer:out offset:0 atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
                [ce endEncoding];
                [cb commit]; [cb waitUntilCompleted];
            }
            const float *got = (const float *)[out contents];
            int good = 1;
            for (int i = 0; i < 8; i++) {
                if (fabsf(got[i * 4 + 0] - col[2][0]) > 0.02f || fabsf(got[i * 4 + 1] - col[2][1]) > 0.02f ||
                    fabsf(got[i * 4 + 2] - col[2][2]) > 0.02f || got[i * 4 + 3] < 0.98f) {
                    printf("  fusion sample %d: %.3f %.3f %.3f %.3f (want %.3f %.3f %.3f)\n", i,
                           got[i * 4 + 0], got[i * 4 + 1], got[i * 4 + 2], got[i * 4 + 3], col[2][0], col[2][1], col[2][2]);
                    good = 0; break;
                }
            }
            if (good) ok("fusion: the surface texture samples its published pixels afterwards (stale image refreshed)");
            else { bad("fusion: surface texture sample after fused copy"); bads++; }
        }
    }
    // Fallback: one command buffer with the full copy AND another blit op after it (the destination image is materialized
    // from the host pages before the later work; the ordinary surface-out then reads the image).
    {
        render_clear(q, src, col[1][0], col[1][1], col[1][2]);
        id<MTLBuffer> b = [nv newBufferWithLength:64 options:MTLResourceStorageModeShared];
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                      toTexture:dst[1] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            [be fillBuffer:b range:NSMakeRange(0, 64) value:0x5a];
            [be endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            if ([cb status] != MTLCommandBufferStatusCompleted) { bad("fusion fallback command buffer"); bads++; }
            else {
                if (check_surface_color(surf[1], w, h, col[1][0], col[1][1], col[1][2], "fusion fallback surface pages")) bads++;
                else ok("fusion fallback: surface pages correct when the command buffer records more blit work");
                const uint8_t *fb = (const uint8_t *)[b contents];
                int fgood = 1; for (int i = 0; i < 64; i++) if (fb[i] != 0x5a) fgood = 0;
                if (fgood) ok("fusion fallback: the later blit op was recorded");
                else { bad("fusion fallback: later blit op"); bads++; }
            }
        }
    }
    for (int i = 0; i < 2; i++) if (surf[i]) CFRelease(surf[i]);
    return bads ? 1 : 0;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> nv = pick_nv();
        if (!nv) { bad("no NVIDIA Metal device enumerated"); printf("RESULT FAIL\n"); return 2; }
        printf("selected device: %s\n", [[nv name] UTF8String]);
        id<MTLCommandQueue> q = [nv newCommandQueue];
        if (!q) { bad("newCommandQueue"); printf("RESULT FAIL\n"); return 3; }
        if (getenv("NVMTL_RO_ONLY")) {
            test_readonly_import(nv, q);
            printf("RESULT %s\n", g_fail ? "FAIL" : "OK");
            return g_fail ? 1 : 0;
        }
        test_imported_buffer(nv, q);
        test_readonly_import(nv, q);
        test_iosurface(nv, q, 256, 256);
        test_iosurface(nv, q, 1024, 1024);
        test_iosurface(nv, q, 3000, 2000);   // the slideshow surface's shape: allocSize 24,000,000 is not page-rounded
        test_copy_iosurface_full(nv, q, 3000, 2000);   // full blit into an IOSurface + surface-out (NVK copy-engine path)
        test_copy_region(nv, q);
        test_upload_full(nv, q);
        test_surface_in_async(nv, q);
        test_surface_in_deferred_render(nv, q);
        test_surface_in_fresh_mixed(nv, q);
        test_blit_fusion(nv, q);
        printf("RESULT %s\n", g_fail ? "FAIL" : "OK");
        return g_fail ? 1 : 0;
    }
}
