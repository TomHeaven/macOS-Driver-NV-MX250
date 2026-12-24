#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>

static id<MTLTexture> mkTex(id<MTLDevice> dev, NSUInteger w, NSUInteger h, NSUInteger samples, NSString *tag) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    d.sampleCount = samples;
    if (samples > 1) d.textureType = MTLTextureType2DMultisample;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    printf("%s %lux%lu s=%lu -> %s\n", [tag UTF8String], (unsigned long)w, (unsigned long)h, (unsigned long)samples, t ? "ok" : "NIL");
    fflush(stdout);
    return t;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        printf("device: %s maxWS=%llu\n", [[dev name] UTF8String], (unsigned long long)[dev recommendedMaxWorkingSetSize]);
        fflush(stdout);
        NSMutableArray *hold = [NSMutableArray array];
        // Fill VRAM with large textures to force the next large allocation to spill to system memory.
        // 16384x8192 RGBA8 = 512 MB; 16384x4096 = 256 MB.
        int n512 = argc > 1 ? atoi(argv[1]) : 3;
        int n256 = argc > 2 ? atoi(argv[2]) : 1;
        for (int i = 0; i < n512; i++) { id<MTLTexture> t = mkTex(dev, 16384, 8192, 1, [NSString stringWithFormat:@"fill%d", i]); if (t) [hold addObject:t]; }
        for (int i = 0; i < n256; i++) { id<MTLTexture> t = mkTex(dev, 16384, 4096, 1, [NSString stringWithFormat:@"fill256_%d", i]); if (t) [hold addObject:t]; }
        // Now the exact MSAA target shape from the crash: 3000x1689 8x + single-sample resolve.
        id<MTLTexture> ms = mkTex(dev, 3000, 1689, 8, @"msaa");
        id<MTLTexture> rs = mkTex(dev, 3000, 1689, 1, @"resolve");
        if (!ms || !rs) { printf("textures missing\n"); return 3; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = ms;
        rp.colorAttachments[0].resolveTexture = rs;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.2, 0.4, 0.6, 1.0);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re endEncoding];
        // second frame
        id<MTLCommandBuffer> cb2 = [q commandBuffer];
        id<MTLRenderCommandEncoder> re2 = [cb2 renderCommandEncoderWithDescriptor:rp];
        [re2 endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        printf("cb1 status=%ld err=%s\n", (long)cb.status, cb.error ? [[cb.error localizedDescription] UTF8String] : "-");
        [cb2 commit];
        [cb2 waitUntilCompleted];
        printf("cb2 status=%ld err=%s\n", (long)cb2.status, cb2.error ? [[cb2.error localizedDescription] UTF8String] : "-");
        fflush(stdout);
        return (cb.status == MTLCommandBufferStatusCompleted && cb2.status == MTLCommandBufferStatusCompleted) ? 0 : 1;
    }
}
