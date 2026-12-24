// key_cost_probe: CPU cost of the plugin's hot per-frame metadata paths, measured on the installed plugin:
//  - newRenderPipelineStateWithDescriptor: cache-hit key cost, with fresh MTLFunction objects (as PowerPoint's
//    renderer does) and with the same function objects (descriptor still fresh)
//  - newSamplerStateWithDescriptor: equivalent sampler state requested repeatedly
//  - newFunctionWithName: fresh entry-point objects from a real metallib (AIR text path)
// Usage: key_cost_probe <metallib> [iterations]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <time.h>
static double now_ms(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC_RAW,&ts); return ts.tv_sec*1000.0 + ts.tv_nsec/1e6; }
static id<MTLDevice> pick(void){
    for (id<MTLDevice> d in MTLCopyAllDevices()) { NSString *n=[d name]?:@"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location==NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location==NSNotFound) return d; }
    return nil;
}
static MTLRenderPipelineDescriptor *make_desc(id vf, id ff) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vf; pd.fragmentFunction = ff;
    MTLRenderPipelineColorAttachmentDescriptor *ca = pd.colorAttachments[0];
    ca.pixelFormat = MTLPixelFormatBGRA8Unorm;
    ca.blendingEnabled = YES;
    ca.sourceRGBBlendFactor = MTLBlendFactorOne;
    ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    return pd;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { printf("usage: key_cost_probe <metallib> [iterations]\n"); return 2; }
        const int iters = argc > 2 ? atoi(argv[2]) : 200;
        id<MTLDevice> dev = pick(); if (!dev) { printf("no NVMTL device\n"); return 2; }
        NSData *data = [NSData dataWithContentsOfFile:@(argv[1])];
        if (!data.length) { printf("cannot read %s\n", argv[1]); return 2; }
        NSError *err = nil;
        dispatch_data_t ddata = dispatch_data_create(data.bytes, data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> lib = [dev newLibraryWithData:ddata error:&err];
        if (!lib) { printf("library failed: %s\n", [[err localizedDescription] UTF8String]); return 3; }
        id<MTLFunction> vf0 = [lib newFunctionWithName:@"vs"], ff0 = [lib newFunctionWithName:@"fstex"];
        if (!vf0 || !ff0) { printf("functions missing\n"); return 3; }
        { id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:make_desc(vf0, ff0) error:&err];
          if (!ps) { printf("pipeline failed: %s\n", [[err localizedDescription] UTF8String]); return 4; } }
        printf("device: %s\n", [[dev name] UTF8String]);
        // A: fresh function objects every call, fresh descriptor
        int hitsA = 0; id<MTLRenderPipelineState> firstA = nil;
        double t0 = now_ms();
        for (int i = 0; i < iters; i++) {
            @autoreleasepool {
                id<MTLFunction> vf = [lib newFunctionWithName:@"vs"], ff = [lib newFunctionWithName:@"fstex"];
                id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:make_desc(vf, ff) error:&err];
                if (!ps) { printf("pipeline A failed at %d\n", i); return 4; }
                if (!firstA) firstA = ps; else if (ps == firstA) hitsA++;
            }
        }
        double tA = (now_ms() - t0) / iters * 1000.0;
        // B: same function objects, fresh descriptor
        int hitsB = 0; id<MTLRenderPipelineState> firstB = nil;
        t0 = now_ms();
        for (int i = 0; i < iters; i++) {
            @autoreleasepool {
                id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:make_desc(vf0, ff0) error:&err];
                if (!ps) { printf("pipeline B failed at %d\n", i); return 4; }
                if (!firstB) firstB = ps; else if (ps == firstB) hitsB++;
            }
        }
        double tB = (now_ms() - t0) / iters * 1000.0;
        // C: equivalent sampler state requested repeatedly
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterNearest;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.rAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.normalizedCoordinates = YES; sd.maxAnisotropy = 1;
        sd.lodMinClamp = 0.0f; sd.lodMaxClamp = 65535.0f;
        // Enough calls that the few power-of-two cache census log lines and per-process noise do not dominate the
        // per-call average (1000 calls measured 2-5 us/call of noise; 10000 calls settle at the real ~1.5 us).
        int sAmt = iters * 50; if (sAmt < 4000) sAmt = 4000;
        int sameS = 0; id<MTLSamplerState> firstS = nil;
        t0 = now_ms();
        for (int i = 0; i < sAmt; i++) {
            @autoreleasepool {
                id<MTLSamplerState> ss = [dev newSamplerStateWithDescriptor:sd];
                if (!ss) { printf("sampler failed at %d\n", i); return 5; }
                if (!firstS) firstS = ss; else if (ss == firstS) sameS++;
            }
        }
        double tS = (now_ms() - t0) / sAmt * 1000.0;
        // D: fresh entry points from the library
        int fAmt = iters * 10; if (fAmt < 1000) fAmt = 1000;
        t0 = now_ms();
        for (int i = 0; i < fAmt; i++) {
            @autoreleasepool { id<MTLFunction> f = [lib newFunctionWithName:@"vs"]; if (!f) { printf("function D failed at %d\n", i); return 6; } }
        }
        double tF = (now_ms() - t0) / fAmt * 1000.0;
        // E: descriptor construction only (Metal framework + colour attachment lazy object)
        t0 = now_ms();
        for (int i = 0; i < iters; i++) {
            @autoreleasepool { MTLRenderPipelineDescriptor *d = make_desc(vf0, ff0); (void)d; }
        }
        double tD = (now_ms() - t0) / iters * 1000.0;
        printf("pso fresh-functions: %.1f us/call (same pipeline %d/%d)\n", tA, hitsA, iters - 1);
        printf("pso same-functions:  %.1f us/call (same pipeline %d/%d)\n", tB, hitsB, iters - 1);
        printf("sampler:             %.2f us/call (same state %d/%d)\n", tS, sameS, sAmt - 1);
        printf("newFunction:         %.2f us/call\n", tF);
        printf("descriptor-only:     %.1f us/call\n", tD);
        // F: a second library whose container bytes differ only in trailing padding: the library-key memo cannot answer
        // it, so its entries are decoded through nvmtl_air_to_text again and the entry AIR blobs (byte-identical to
        // lib1's) must come from the plugin's air text cache by content-addressed cache path, which is what the
        // "shared module texts reused by path" line reports. A second library with identical bytes would hit the
        // in-memory library memo before the AIR text path and prove nothing about this cache.
        NSMutableData *padded = [data mutableCopy];
        static const uint8_t pad[8] = {0};
        [padded appendBytes:pad length:sizeof pad];
        dispatch_data_t pdata = dispatch_data_create(padded.bytes, padded.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> lib2 = [dev newLibraryWithData:pdata error:&err];
        id<MTLFunction> vf2 = lib2 ? [lib2 newFunctionWithName:@"vs"] : nil;
        id<MTLFunction> ff2 = lib2 ? [lib2 newFunctionWithName:@"fstex"] : nil;
        if (!vf2 || !ff2) { printf("second library failed: %s\n", [[err localizedDescription] UTF8String]); return 7; }
        { id<MTLRenderPipelineState> ps2 = [dev newRenderPipelineStateWithDescriptor:make_desc(vf2, ff2) error:&err];
          if (!ps2 || ps2 != firstA) { printf("second library pipeline failed or missed the cache\n"); return 8; } }
        printf("second library: pipeline hit\n");
        printf("RESULT OK\n");
        return 0;
    }
}
