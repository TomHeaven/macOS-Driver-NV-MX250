// Dummy image pool bypass probe: the first compute pipeline of a fresh process creates the driver's six 1x1 dummy
// images (sampled 2D, storage 2D, 2D array, 3D, cube, cube array) inside ensure_descriptors. With the default plugin
// they bypass the image pools: a process that creates no small texture never opens the optimal image pool's 32 MiB
// tiled block (they take their own tiny VRAM instead); NVMTL_DUMMY_IMAGE_POOL=1 restores the pooled behaviour.
// Kernel 1 samples an unbound texture2d<float> (reads the zeroed sampled dummy -> all zeros); kernel 2 writes an unbound
// texture2d<float, access::write> (goes to the zeroed storage dummy, no fault) and writes a marker to the output buffer.
// In "full" mode (default) a real 256x256 render-target texture is cleared through the render pass and sampled by a
// compute kernel, proving real small app textures still pool and render correctly after the dummy bypass; "dummyonly"
// skips that texture so the log can be checked for the absence of any image pool block.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <time.h>
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static int bad = 0;
static void ok(const char *w) { printf("PASS %s\n", w); }
static void fail(const char *w) { printf("FAIL %s\n", w); bad++; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
static int run_compute(id<MTLCommandQueue> q, id<MTLComputePipelineState> pso, id<MTLTexture> tex, id<MTLBuffer> out) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:pso];
    if (tex) [ce setTexture:tex atIndex:0];
    [ce setBuffer:out offset:0 atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) {
        printf("command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
        return 1;
    }
    return 0;
}
int main(int argc, char **argv) {
    int dummyonly = argc > 1 && !strcmp(argv[1], "dummyonly");
    @autoreleasepool {
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVIDIA/NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s mode: %s\n", [[dev name] UTF8String], dummyonly ? "dummyonly" : "full");
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("newCommandQueue failed\nRESULT FAIL\n"); return 2; }
        const char *src = "#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void sample_tex(texture2d<float> tex [[texture(0)]], device float *out [[buffer(0)]], uint tid [[thread_position_in_grid]]) {\n"
            "  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);\n"
            "  if (tid == 0) { float4 v = tex.sample(s, float2(0.5, 0.5)); out[0]=v.r; out[1]=v.g; out[2]=v.b; out[3]=v.a; out[4]=123.0f; }\n"
            "}\n"
            "kernel void write_tex(texture2d<float, access::write> tex [[texture(0)]], device uint *out [[buffer(0)]], uint tid [[thread_position_in_grid]]) {\n"
            "  if (tid == 0) { tex.write(float4(1.0, 2.0, 3.0, 4.0), uint2(0, 0)); out[0] = 42; }\n"
            "}\n";
        NSError *err = nil;
        double l0 = now_ms();
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        double l1 = now_ms();
        if (!lib) { printf("newLibraryWithSource failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fs = [lib newFunctionWithName:@"sample_tex"], fw = [lib newFunctionWithName:@"write_tex"];
        double p0 = now_ms();
        id<MTLComputePipelineState> ps = fs ? [dev newComputePipelineStateWithFunction:fs error:&err] : nil;
        double p1 = now_ms();
        if (!ps) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLComputePipelineState> pw = fw ? [dev newComputePipelineStateWithFunction:fw error:&err] : nil;
        if (!pw) { printf("write pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        printf("first pipeline creation %.1f ms (library %.1f ms)\n", p1 - p0, l1 - l0);
        id<MTLBuffer> out = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        if (!out) { fail("output-buffer"); printf("RESULT FAIL\n"); return 1; }
        float *o = (float *)[out contents];
        memset(o, 0x7f, 64);
        if (run_compute(q, ps, nil, out)) { fail("unbound-sample-cb"); printf("RESULT FAIL\n"); return 1; }
        uint32_t mark_ok = fabsf(o[4] - 123.0f) < 1e-6f;
        int zero_ok = o[0] == 0.0f && o[1] == 0.0f && o[2] == 0.0f && o[3] == 0.0f && mark_ok;
        printf("unbound-sample: rgba %.3f %.3f %.3f %.3f marker %.1f\n", o[0], o[1], o[2], o[3], o[4]);
        if (zero_ok) ok("unbound-sampled-zero"); else fail("unbound-sampled-zero");
        uint32_t *u = (uint32_t *)(void *)o;
        memset(o, 0, 64);
        if (run_compute(q, pw, nil, out)) { fail("unbound-write-cb"); printf("RESULT FAIL\n"); return 1; }
        printf("unbound-write: marker %u\n", u[0]);
        if (u[0] == 42u) ok("unbound-storage-write"); else fail("unbound-storage-write");
        if (!dummyonly) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            td.storageMode = MTLStorageModePrivate;
            double t0 = now_ms();
            id<MTLTexture> tx = [dev newTextureWithDescriptor:td];
            double t1 = now_ms();
            printf("small 256x256 texture creation %.1f ms (%s)\n", t1 - t0, tx ? "ok" : "nil");
            if (!tx) { fail("small-texture-create"); printf("RESULT FAIL\n"); return 1; }
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = tx;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re endEncoding];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps];
            [ce setTexture:tx atIndex:0];
            [ce setBuffer:out offset:0 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if ([cb status] != MTLCommandBufferStatusCompleted) {
                printf("small-texture command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
                fail("small-texture-cb");
            } else {
                float exp[4] = { 0.25f, 0.5f, 0.75f, 1.0f };
                int mism = 0;
                for (int k = 0; k < 4; k++) if (fabsf(o[k] - exp[k]) > 2.0f / 255.0f) mism++;
                printf("small-sample: rgba %.4f %.4f %.4f %.4f (mismatch %d)\n", o[0], o[1], o[2], o[3], mism);
                if (mism == 0) ok("small-texture-pooled-sample"); else fail("small-texture-pooled-sample");
            }
        }
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
