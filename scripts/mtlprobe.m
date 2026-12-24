// mtlprobe: list Metal devices and exercise the NVIDIA (NullMoth NVMTLDriver) device headlessly.
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface -o mtlprobe mtlprobe.m
// The binary must be named mtlprobe (the plugin allow-lists that name) and is normally run as root so the
// legacy RM bridge admits its GPFIFO channel (NVRMLegacy nvrmlchan policy).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <sys/sysctl.h>
#include <stdio.h>

static int g_fail = 0;
static void ok(const char *what)  { printf("PASS %s\n", what); fflush(stdout); }
static void bad(const char *what) { printf("FAIL %s\n", what); fflush(stdout); g_fail++; }

static int sysctl_int(const char *name, int *out)
{
    int v = 0; size_t n = sizeof v;
    if (sysctlbyname(name, &v, &n, NULL, 0) != 0) return -1;
    *out = v; return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        int hv = -1;
        if (sysctl_int("debug.nvaccel_headless", &hv) == 0) printf("sysctl debug.nvaccel_headless=%d\n", hv);
        else printf("sysctl debug.nvaccel_headless unreadable\n");

        NSArray<id<MTLDevice>> *devs = MTLCopyAllDevices();
        printf("MTLCopyAllDevices: %lu device(s)\n", (unsigned long)devs.count);
        id<MTLDevice> nv = nil;
        for (id<MTLDevice> d in devs) {
            printf("  device '%s' registryID=%llu lowPower=%d headless=%d removable=%d unified=%d maxWS=%llu\n",
                   [[d name] UTF8String], (unsigned long long)[d registryID], (int)[d isLowPower], (int)[d isHeadless],
                   (int)[d isRemovable], (int)[d hasUnifiedMemory], (unsigned long long)[d recommendedMaxWorkingSetSize]);
            NSString *n = [d name] ?: @"";
            if ([n rangeOfString:@"NVIDIA" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [n rangeOfString:@"GeForce" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [n rangeOfString:@"MX" options:NSCaseInsensitiveSearch].location != NSNotFound)
                if (!nv) nv = d;
        }
        if (!nv) {
            // fall back: a device that is not Intel/Apple
            for (id<MTLDevice> d in devs) {
                NSString *n = [d name] ?: @"";
                if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
                    [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound) { nv = d; break; }
            }
        }
        if (!nv) { bad("no NVIDIA Metal device enumerated"); printf("RESULT FAIL\n"); return 2; }
        printf("selected device: %s\n", [[nv name] UTF8String]);
        fflush(stdout);

        id<MTLCommandQueue> q = [nv newCommandQueue];
        if (!q) { bad("newCommandQueue"); printf("RESULT FAIL\n"); return 3; }

        // ---- compute: write v+id into a shared buffer, read back on the CPU ----
        const NSUInteger count = 4096;
        id<MTLBuffer> buf = [nv newBufferWithLength:count * sizeof(uint32_t) options:MTLResourceStorageModeShared];
        if (!buf) { bad("newBufferWithLength"); printf("RESULT FAIL\n"); return 4; }
        memset([buf contents], 0, count * sizeof(uint32_t));

        NSString *src = @"#include <metal_stdlib>\n"
                         "using namespace metal;\n"
                         "kernel void fill(device uint *out [[buffer(0)]], constant uint &v [[buffer(1)]], uint id [[thread_position_in_grid]]) { out[id] = v + id; }\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [nv newLibraryWithSource:src options:nil error:&err];
        printf("newLibraryWithSource: %s%s%s\n", lib ? "ok" : "FAILED",
               err ? " - " : "", err ? [[err localizedDescription] UTF8String] : "");
        if (!lib) { bad("newLibraryWithSource"); printf("RESULT FAIL\n"); return 5; }
        err = nil;
        id<MTLFunction> fn = [lib newFunctionWithName:@"fill"];
        id<MTLComputePipelineState> pso = fn ? [nv newComputePipelineStateWithFunction:fn error:&err] : nil;
        printf("compute pipeline: %s%s%s\n", pso ? "ok" : "FAILED", err ? " - " : "",
               err ? [[err localizedDescription] UTF8String] : "");
        if (!pso) { bad("newComputePipelineStateWithFunction"); printf("RESULT FAIL\n"); return 6; }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:pso];
        [ce setBuffer:buf offset:0 atIndex:0];
        uint32_t base = 0x1000;
        [ce setBytes:&base length:sizeof base atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(count / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            printf("compute command buffer status %ld error: %s\n", (long)[cb status],
                   [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
            bad("compute command buffer did not complete");
        } else {
            const uint32_t *p = (const uint32_t *)[buf contents];
            int good = 0;
            for (NSUInteger i = 0; i < count; i++) if (p[i] == base + (uint32_t)i) good++;
            printf("compute readback: %d/%lu words match (first %#x %#x, last %#x)\n", good, (unsigned long)count,
                   p[0], p[1], p[count-1]);
            if (good == (int)count) ok("compute fill");
            else bad("compute fill (readback mismatch)");
        }
        fflush(stdout);

        // ---- render: clear a BGRA8 texture, blit it to a buffer, check the pixel ----
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex = [nv newTextureWithDescriptor:td];
        if (!tex) { bad("newTextureWithDescriptor"); printf("RESULT FAIL\n"); return 7; }
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
        cb = [q commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re endEncoding];
        id<MTLBuffer> rb = [nv newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(64,64,1)
                   toBuffer:rb destinationOffset:0 destinationBytesPerRow:64*4 destinationBytesPerImage:64*64*4];
        [be endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            printf("render command buffer status %ld error: %s\n", (long)[cb status],
                   [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
            bad("render command buffer did not complete");
        } else {
            const uint8_t *px = (const uint8_t *)[rb contents];
            // BGRA: B=0.75 -> 191, G=0.5 -> 128, R=0.25 -> 64, A=255
            printf("render readback BGRA: %u %u %u %u\n", px[0], px[1], px[2], px[3]);
            if (px[0] >= 189 && px[0] <= 192 && px[1] >= 126 && px[1] <= 129 && px[2] >= 62 && px[2] <= 65 && px[3] >= 254)
                ok("render clear + blit readback");
            else
                bad("render clear + blit readback");
        }
        fflush(stdout);

        // ---- IOSurface-backed texture (the headless presentation path): clear it and read system memory ----
        NSDictionary *props = @{ (id)kIOSurfaceWidth: @64, (id)kIOSurfaceHeight: @64,
                                 (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(64*4),
                                 (id)kIOSurfaceAllocSize: @(64*64*4), (id)kIOSurfacePixelFormat: @(0x42475241) };
        IOSurfaceRef surf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        if (!surf) { bad("IOSurfaceCreate"); }
        else if ([nv respondsToSelector:@selector(newTextureWithDescriptor:iosurface:plane:)]) {
            MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
            sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            sd.storageMode = MTLStorageModeShared;
            id<MTLTexture> st = [nv newTextureWithDescriptor:sd iosurface:surf plane:0];
            if (!st) { bad("newTextureWithDescriptor:iosurface:"); }
            else {
                MTLRenderPassDescriptor *sp = [MTLRenderPassDescriptor renderPassDescriptor];
                sp.colorAttachments[0].texture = st;
                sp.colorAttachments[0].loadAction = MTLLoadActionClear;
                sp.colorAttachments[0].storeAction = MTLStoreActionStore;
                sp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.5, 1.0); // R=255 G=0 B=128 A=255
                id<MTLCommandBuffer> scb = [q commandBuffer];
                id<MTLRenderCommandEncoder> sr = [scb renderCommandEncoderWithDescriptor:sp];
                [sr endEncoding];
                [scb commit];
                [scb waitUntilCompleted];
                if ([scb status] != MTLCommandBufferStatusCompleted) {
                    printf("iosurface render status %ld error: %s\n", (long)[scb status],
                           [scb error] ? [[[scb error] localizedDescription] UTF8String] : "(none)");
                    bad("IOSurface render");
                } else {
                    IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL);
                    int stride = (int)IOSurfaceGetBytesPerRow(surf);
                    const uint8_t *spx = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
                    printf("iosurface readback BGRA: %u %u %u %u (stride %d)\n", spx[0], spx[1], spx[2], spx[3], stride);
                    if (spx[0] >= 126 && spx[0] <= 129 && spx[1] <= 2 && spx[2] >= 253 && spx[3] >= 254)
                        ok("IOSurface-backed texture clear visible in system memory");
                    else
                        bad("IOSurface-backed texture clear visible in system memory");
                    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
                }
            }
            CFRelease(surf);
        } else bad("newTextureWithDescriptor:iosurface: unsupported");

        printf("RESULT %s\n", g_fail ? "FAIL" : "OK");
        return g_fail ? 1 : 0;
    }
}
