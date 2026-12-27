// Bindless heap slot probe (normal Metal API only, no root):
// The plugin's bindless heap (descriptor set 2) holds NVMTL_BINDLESS_SLOTS (16384) entries per binding, allocated and
// prefilled on the first compute pipeline of every process. A Metal argument buffer holding texture2d fields is filled
// by MTLArgumentEncoder with the textures' gpuResourceID values; the translated shader masks each handle's low word to
// a heap slot and samples/writes through the heap. This probe encodes a sampled source texture and a storage dst
// texture into one argument buffer, runs a 16x16 copy kernel, reads dst back and checks every pixel, and creates eight
// more textures to confirm distinct nonzero handles.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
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
int main(void) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVIDIA/NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("newCommandQueue failed\nRESULT FAIL\n"); return 2; }
        const char *src =
            "#include <metal_stdlib>\nusing namespace metal;\n"
            "struct TexPair { texture2d<float> src; texture2d<float, access::write> dst; };\n"
            "kernel void copy_arg(device const TexPair &p [[buffer(0)]], device uint *out [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {\n"
            "  constexpr sampler s(coord::normalized, filter::nearest);\n"
            "  float4 v = p.src.sample(s, (float2(gid) + 0.5) / 16.0);\n"
            "  p.dst.write(v, gid);\n"
            "  if (gid.x == 0 && gid.y == 0) out[0] = 42u;\n"
            "}\n";
        NSError *err = nil;
        double l0 = now_ms();
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:src] options:nil error:&err];
        double l1 = now_ms();
        if (!lib) { printf("newLibraryWithSource failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"copy_arg"];
        if (!fn) { printf("newFunctionWithName failed\nRESULT FAIL\n"); return 2; }
        double p0 = now_ms();
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:fn error:&err];
        double p1 = now_ms();
        if (!ps) { printf("pipeline failed: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "?"); return 2; }
        printf("first pipeline creation %.1f ms (library %.1f ms)\n", p1 - p0, l1 - l0);
        id<MTLArgumentEncoder> enc = [fn newArgumentEncoderWithBufferIndex:0];
        if (!enc) { fail("argument-encoder"); printf("RESULT FAIL\n"); return 1; }
        printf("argument encoder length %lu\n", (unsigned long)[enc encodedLength]);
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead; sd.storageMode = MTLStorageModePrivate;
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
        dd.usage = MTLTextureUsageShaderWrite; dd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> st = [dev newTextureWithDescriptor:sd];
        id<MTLTexture> dt = [dev newTextureWithDescriptor:dd];
        if (!st || !dt) { fail("texture-create"); printf("RESULT FAIL\n"); return 1; }
        uint8_t pat[16 * 16 * 4];
        for (int y = 0; y < 16; y++) for (int x = 0; x < 16; x++) {
            uint8_t *p = &pat[(y * 16 + x) * 4];
            p[0] = (uint8_t)(x * 15); p[1] = (uint8_t)(y * 15); p[2] = (uint8_t)((x + y) * 7); p[3] = 255;
        }
        [st replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:pat bytesPerRow:16 * 4];
        id<MTLBuffer> ab = [dev newBufferWithLength:[enc encodedLength] options:MTLResourceStorageModeShared];
        id<MTLBuffer> outb = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> rb = [dev newBufferWithLength:16 * 256 options:MTLResourceStorageModeShared];
        if (!ab || !outb || !rb) { fail("buffer-create"); printf("RESULT FAIL\n"); return 1; }
        memset([ab contents], 0, [enc encodedLength]);
        memset([outb contents], 0, 16);
        [enc setArgumentBuffer:ab offset:0];
        [enc setTexture:st atIndex:0];
        [enc setTexture:dt atIndex:1];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps];
        [ce setBuffer:ab offset:0 atIndex:0];
        [ce setBuffer:outb offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(16, 16, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce endEncoding];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromTexture:dt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(16, 16, 1)
                   toBuffer:rb destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:16 * 256];
        [be endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            printf("command buffer status %ld error %s\n", (long)[cb status], [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
            fail("argbuf-cb"); printf("RESULT FAIL\n"); return 1;
        }
        if (*(uint32_t *)[outb contents] == 42u) ok("argbuf-kernel-ran"); else fail("argbuf-kernel-ran");
        const uint8_t *rows = (const uint8_t *)[rb contents];
        int mism = 0;
        for (int y = 0; y < 16; y++) for (int x = 0; x < 16; x++) {
            const uint8_t *got = &rows[y * 256 + x * 4], *exp = &pat[(y * 16 + x) * 4];
            for (int c = 0; c < 4; c++) if (abs((int)got[c] - (int)exp[c]) > 1) mism++;
        }
        printf("argbuf copy: mismatches %d / %d bytes\n", mism, 16 * 16 * 4);
        if (mism == 0) ok("argbuf-copy-roundtrip"); else fail("argbuf-copy-roundtrip");
        uint64_t h0 = [st gpuResourceID]._impl, h1 = [dt gpuResourceID]._impl;
        printf("texture handles: src=0x%llx dst=0x%llx (slots %llu %llu)\n",
               (unsigned long long)h0, (unsigned long long)h1, (unsigned long long)(h0 & 0xffff), (unsigned long long)(h1 & 0xffff));
        if (h0 && h1 && (h0 & 0xffff) != (h1 & 0xffff)) ok("handles-distinct"); else fail("handles-distinct");
        int distinct = 0;
        uint32_t seen[16]; int ns = 0; seen[ns++] = (uint32_t)(h0 & 0xffff); seen[ns++] = (uint32_t)(h1 & 0xffff);
        for (int k = 0; k < 8; k++) {
            id<MTLTexture> t = [dev newTextureWithDescriptor:sd];
            if (!t) { fail("extra-texture-create"); break; }
            uint32_t s = (uint32_t)([t gpuResourceID]._impl & 0xffff);
            int dup = 0; for (int j = 0; j < ns; j++) if (seen[j] == s) dup = 1;
            if (!dup && s) { distinct++; seen[ns++] = s; }
        }
        printf("extra textures: %d distinct new handles\n", distinct);
        if (distinct == 8) ok("slot-handles-distinct"); else fail("slot-handles-distinct");
        printf("RESULT %s\n", bad ? "FAIL" : "OK");
        return bad ? 1 : 0;
    }
}
