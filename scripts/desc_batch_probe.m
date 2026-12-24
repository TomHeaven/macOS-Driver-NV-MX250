// desc_batch_probe: measures the plugin's per-draw CPU overhead for the PowerPoint slideshow pattern
// (33 single-draw command buffers per frame) and for a single 33-draw command buffer whose textures change per
// draw (descriptor batches grow adaptively). Built and run by scripts/desc_batch_test.sh.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
static double now_ms(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC_RAW,&ts); return ts.tv_sec*1000.0 + ts.tv_nsec/1e6; }
// Thread CPU time: excludes preemption and system load, so the plugin A/B is stable on a busy machine.
static double cpu_ms(void){ struct timespec ts; clock_gettime(CLOCK_THREAD_CPUTIME_ID,&ts); return ts.tv_sec*1000.0 + ts.tv_nsec/1e6; }
// Fixed arithmetic reference measured on the same thread right before each frame, timed with the same clock: the
// ratio frame_cpu / reference cancels CPU frequency scaling and sibling-CPU contention, which made the raw
// thread-CPU time of the same binary vary by 2x between runs on this machine.
static volatile unsigned long long g_ref_sink;
static double ref_cpu_ms(void) {
    double t0 = cpu_ms();
    unsigned long long x = 0x9e3779b97f4a7c15ULL;
    for (int i = 0; i < 60000; i++) { x ^= x >> 12; x ^= x << 25; x ^= x >> 27; }
    g_ref_sink = x;
    return cpu_ms() - t0;
}
static int cmp_double(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
static id<MTLDevice> pick(void){
    for (id<MTLDevice> d in MTLCopyAllDevices()) { NSString *n=[d name]?:@"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location==NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location==NSNotFound) return d; }
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        int frames = argc > 1 ? atoi(argv[1]) : 40;
        id<MTLDevice> dev = pick(); if (!dev) { printf("no NVMTL device\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
          "struct V { float4 pos [[position]]; float2 uv; };\n"
          "struct Xf { float sx, sy, tx, ty; };\n"
          "vertex V vs(uint vid [[vertex_id]], constant Xf &x [[buffer(0)]]) { V o; float2 p[4]={{0,0},{1,0},{0,1},{1,1}}; float2 u[4]={{0,0},{1,0},{0,1},{1,1}}; float2 s=p[vid]; float2 xy; xy.x = x.tx + s.x*x.sx; xy.y = x.ty + s.y*x.sy; o.pos=float4(xy,0,1); o.uv=u[vid]; return o; }\n"
          "fragment float4 fstex(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { float4 c=t.sample(s,in.uv); if (c.a < 0.9411f) discard_fragment(); return c; }\n";
        NSError *err = nil; id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) { printf("library failed: %s\n", [[err localizedDescription] UTF8String]); return 3; }
        id<MTLFunction> vf = [lib newFunctionWithName:@"vs"];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = vf; pd.fragmentFunction = [lib newFunctionWithName:@"fstex"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pd.colorAttachments[0].blendingEnabled = YES;
        pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!ps) { printf("pipeline failed: %s\n", [[err localizedDescription] UTF8String]); return 4; }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:3000 height:2000 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [dev newTextureWithDescriptor:td];
        id<MTLTexture> tex[33];
        for (int i = 0; i < 33; i++) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget; d.storageMode = MTLStorageModePrivate;
            tex[i] = [dev newTextureWithDescriptor:d];
        }
        double encA = 0, drawA = 0, comA = 0, waitA = 0, cpuA = 0;
        double ratio[4096]; int nratio = 0; double refA = 0;
        for (int f = -3; f < frames; f++) {
            @autoreleasepool {
                double refm = ref_cpu_ms();
                double frame_cpu0 = cpuA;
                NSMutableArray *cbs = [NSMutableArray new];
                for (int p = 0; p < 33; p++) {
                    double a = now_ms(), ca = cpu_ms();
                    id<MTLCommandBuffer> cb = [q commandBuffer];
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = target;
                    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    [re setRenderPipelineState:ps];
                    float xf[4] = { 0.49f, -0.199f, -0.93f + 0.01f * p, 0.97f };
                    [re setVertexBytes:xf length:16 atIndex:0];
                    [re setFragmentTexture:tex[p] atIndex:0];
                    [re setFragmentSamplerState:smp atIndex:0];
                    double b = now_ms();
                    [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    double c = now_ms();
                    [re endEncoding];
                    double d = now_ms();
                    [cb commit];
                    double e = now_ms(), ce = cpu_ms();
                    [cbs addObject:cb];
                    if (f >= 0) { encA += d - a; drawA += c - b; comA += e - d; cpuA += ce - ca; }
                }
                double w0 = now_ms();
                [cbs.lastObject waitUntilCompleted];
                if (f >= 0) {
                    waitA += now_ms() - w0;
                    refA += refm;
                    if (nratio < 4096 && refm > 0) ratio[nratio++] = (cpuA - frame_cpu0) / refm;
                }
            }
        }
        printf("single-draw cbs: %d frames x 33 passes: encode %.1f us/pass (draw %.1f, commit %.1f; cpu %.1f), wait %.2f ms/frame\n",
               frames, encA / (frames * 33.0) * 1000.0, drawA / (frames * 33.0) * 1000.0, comA / (frames * 33.0) * 1000.0,
               cpuA / (frames * 33.0) * 1000.0, waitA / frames);
        if (nratio > 0) {
            qsort(ratio, nratio, sizeof ratio[0], cmp_double);
            printf("normalized single-draw plugin cost: %.4f total, %.4f median ref-ratio (frame thread-cpu / reference-loop thread-cpu; %d frames, p10 %.4f, p90 %.4f; reference %.3f ms/frame)\n",
                   refA > 0 ? cpuA / refA : 0.0, ratio[nratio / 2], nratio, ratio[nratio / 10], ratio[(nratio * 9) / 10], frames > 0 ? refA / frames : 0.0);
        }
        double encB = 0, drawB = 0, cpuB = 0;
        for (int f = -3; f < frames; f++) {
            @autoreleasepool {
                double a = now_ms(), ca = cpu_ms();
                id<MTLCommandBuffer> cb = [q commandBuffer];
                for (int p = 0; p < 33; p++) {
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = target;
                    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    [re setRenderPipelineState:ps];
                    float xf[4] = { 0.49f, -0.199f, -0.93f + 0.01f * p, 0.97f };
                    [re setVertexBytes:xf length:16 atIndex:0];
                    [re setFragmentTexture:tex[p] atIndex:0];
                    [re setFragmentSamplerState:smp atIndex:0];
                    double b = now_ms();
                    [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    drawB += now_ms() - b;
                    [re endEncoding];
                }
                [cb commit];
                double c = now_ms(), ce = cpu_ms();
                [cb waitUntilCompleted];
                if (f >= 0) { encB += c - a; cpuB += ce - ca; }
            }
        }
        printf("one 33-draw cb (changing textures): encode %.1f us/pass (draw %.1f; cpu %.1f)\n",
               encB / (frames * 33.0) * 1000.0, drawB / (frames * 33.0) * 1000.0, cpuB / (frames * 33.0) * 1000.0);
        printf("RESULT OK\n");
        return 0;
    }
}
