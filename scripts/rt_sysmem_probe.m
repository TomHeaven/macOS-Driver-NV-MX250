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
        NSMutableArray *hold = [NSMutableArray array];
        for (int i = 0; i < 3; i++) { id<MTLTexture> t = mkTex(dev, 16384, 8192, 1, @"fill"); if (t) [hold addObject:t]; }
        id<MTLTexture> t256 = mkTex(dev, 16384, 4096, 1, @"fill256"); if (t256) [hold addObject:t256];
        id<MTLTexture> rt = mkTex(dev, 3000, 1689, 1, @"rt-single");
        if (!rt) return 3;
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = rt;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.2, 0.4, 0.6, 1.0);
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        printf("cb status=%ld err=%s\n", (long)cb.status, cb.error ? [[cb.error localizedDescription] UTF8String] : "-");
        return cb.status == MTLCommandBufferStatusCompleted ? 0 : 1;
    }
}
