// Metal 3 feature compatibility probe (normal Metal API only, no root).
// Exercises four areas of the Metal 3 feature surface the translator/plugin implements:
//   binary_archive    MTLBinaryArchive add / serialize / reopen / MTLPipelineOptionFailOnBinaryArchiveMiss
//   dynamic_library   MTLCompileOptions MTLLibraryTypeDynamic, newDynamicLibrary, serialize + newDynamicLibraryWithURL,
//                     consumer linked through preloadedLibraries, compute result verified
//   function_pointer  visible_function_table kernel + [[visible]] linked functions + functionHandleWithFunction +
//                     newVisibleFunctionTableWithDescriptor + setVisibleFunctionTable, two dispatches swapping the slot
//   sparse_texture    MTLHeapTypeSparse heap + sparse texture: map -> write -> read -> unmap -> remap -> write -> read ->
//                     partial map/write/read -> unmap. When sparse textures are off (the default; NVMTL_SPARSE_TEXTURES=1
//                     enables them), asserts the device reports no sparse tile size/byte size and refuses a sparse heap,
//                     as Metal does for a device without sparse support.
// Every case prints one CASE line; the probe ends with RESULT OK when all cases pass.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static int g_pass = 0, g_fail = 0;
static void report(const char *name, int ok, const char *fmt, ...) {
    char b[512]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
    printf("CASE %s status=%s %s\n", name, ok ? "PASS" : "FAIL", b);
    fflush(stdout);
    if (ok) g_pass++; else g_fail++;
}
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
static int run_compute_1buf(id<MTLCommandQueue> q, id<MTLComputePipelineState> ps, id<MTLBuffer> out, NSUInteger nthreads) {
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:ps];
        [e setBuffer:out offset:0 atIndex:0];
        [e dispatchThreads:MTLSizeMake(nthreads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [e endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        return cb.status == MTLCommandBufferStatusCompleted;
    }
}

static void test_binary_archive(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    @autoreleasepool {
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
                         "kernel void ba_add(device int *out [[buffer(0)]], uint tid [[thread_position_in_grid]]) { out[tid] = (int)tid + 7; }\n"
                         "kernel void ba_mul(device int *out [[buffer(0)]], uint tid [[thread_position_in_grid]]) { out[tid] = (int)tid * 3; }\n";
        NSError *e = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
        if (!lib) { report("binary_archive", 0, "library unavailable: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        id<MTLFunction> f1 = [lib newFunctionWithName:@"ba_add"];
        id<MTLFunction> f2 = [lib newFunctionWithName:@"ba_mul"];
        if (!f1 || !f2) { report("binary_archive", 0, "functions unavailable"); return; }
        MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
        e = nil;
        id<MTLBinaryArchive> ar = [dev newBinaryArchiveWithDescriptor:ad error:&e];
        if (!ar) { report("binary_archive", 0, "newBinaryArchive failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
        pd.computeFunction = f1; pd.binaryArchives = @[ar];
        e = nil;
        id<MTLComputePipelineState> miss = [dev newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e];
        int miss_ok = (miss == nil && e != nil);
        if (miss) [dev newComputePipelineStateWithFunction:f1 error:nil];   // warm the pipeline cache, not the archive
        e = nil;
        BOOL added = [ar addComputePipelineFunctionsWithDescriptor:pd error:&e];
        e = nil;
        id<MTLComputePipelineState> hit = [dev newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e];
        int hit_ok = (hit != nil);
        int ran = 0, val = -1;
        if (hit) {
            id<MTLBuffer> b = [dev newBufferWithLength:16 * sizeof(int) options:MTLResourceStorageModeShared];
            ran = run_compute_1buf(q, hit, b, 16);
            if (ran) val = ((int *)b.contents)[5];
            if (ran && val != 12) ran = 0;
        }
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"nvmtl_m3_archive.plist"];
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        e = nil;
        BOOL ser = [ar serializeToURL:[NSURL fileURLWithPath:path] error:&e];
        MTLBinaryArchiveDescriptor *ad2 = [MTLBinaryArchiveDescriptor new];
        ad2.url = [NSURL fileURLWithPath:path];
        e = nil;
        id<MTLBinaryArchive> ar2 = ser ? [dev newBinaryArchiveWithDescriptor:ad2 error:&e] : nil;
        e = nil;
        pd.binaryArchives = ar2 ? @[ar2] : @[];
        id<MTLComputePipelineState> hit2 = (ar2 && miss_ok) ? [dev newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e] : nil;
        e = nil;
        pd.computeFunction = f2;
        id<MTLComputePipelineState> other = [dev newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionFailOnBinaryArchiveMiss reflection:nil error:&e];
        int other_ok = (other == nil && e != nil);
        report("binary_archive", miss_ok && added && hit_ok && ran && ser && ar2 != nil && hit2 != nil && other_ok,
               "miss_refused=%d added=%d hit=%d ran=%d val=%d ser=%d reopen=%d hit2=%d other_refused=%d",
               miss_ok, added, hit_ok, ran, val, ser, ar2 != nil, hit2 != nil, other_ok);
    }
}

static void test_dynamic_library(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    @autoreleasepool {
        NSString *dynSrc = @"#include <metal_stdlib>\nusing namespace metal;\n"
                            "int dyn_add1(int x) { return x + 1; }\n"
                            "int dyn_mul3(int x) { return x * 3; }\n";
        MTLCompileOptions *dco = [MTLCompileOptions new];
        if (@available(macOS 11.0, *)) {
            dco.libraryType = MTLLibraryTypeDynamic;
            dco.installName = @"libm3dyn.metallib";
        } else { report("dynamic_library", 0, "API unavailable"); return; }
        NSError *e = nil;
        id<MTLLibrary> dl = [dev newLibraryWithSource:dynSrc options:dco error:&e];
        if (!dl) { report("dynamic_library", 0, "dynamic library compile failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        NSString *dynNames = [[dl functionNames] componentsJoinedByString:@","];
        e = nil;
        id<MTLDynamicLibrary> dyn = [dev newDynamicLibrary:dl error:&e];
        if (!dyn) { report("dynamic_library", 0, "newDynamicLibrary failed (funcs=[%s]): %s", dynNames.UTF8String, e.localizedDescription.UTF8String ?: "-"); return; }
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"nvmtl_m3_dyn.metallib"];
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        e = nil;
        BOOL ser = [dyn serializeToURL:[NSURL fileURLWithPath:path] error:&e];
        e = nil;
        id<MTLDynamicLibrary> dyn2 = ser ? [dev newDynamicLibraryWithURL:[NSURL fileURLWithPath:path] error:&e] : nil;
        NSString *csrc = @"#include <metal_stdlib>\nusing namespace metal;\n"
                          "extern int dyn_add1(int);\nextern int dyn_mul3(int);\n"
                          "kernel void call_dyn(device int *out [[buffer(0)]], uint tid [[thread_position_in_grid]]) {\n"
                          "  out[tid] = dyn_add1((int)tid) + dyn_mul3((int)tid) * 10;\n}\n";
        MTLCompileOptions *cco = [MTLCompileOptions new];
        if (@available(macOS 11.0, *)) cco.libraries = @[dyn];
        e = nil;
        id<MTLLibrary> cl = [dev newLibraryWithSource:csrc options:cco error:&e];
        if (!cl) { report("dynamic_library", 0, "consumer library compile failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        id<MTLFunction> ck = [cl newFunctionWithName:@"call_dyn"];
        if (!ck) { report("dynamic_library", 0, "consumer function unavailable"); return; }
        MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
        pd.computeFunction = ck;
        if (@available(macOS 12.0, *)) pd.preloadedLibraries = @[dyn];
        e = nil;
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&e];
        if (!ps) { report("dynamic_library", 0, "pipeline link failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        int ran = 0, bad = 0;
        {
            id<MTLBuffer> b = [dev newBufferWithLength:16 * sizeof(int) options:MTLResourceStorageModeShared];
            ran = run_compute_1buf(q, ps, b, 16);
            if (ran) for (int i = 0; i < 16; i++) { int want = (i + 1) + (i * 3) * 10; if (((int *)b.contents)[i] != want) bad++; }
        }
        MTLComputePipelineDescriptor *pd2 = [MTLComputePipelineDescriptor new];
        pd2.computeFunction = ck;
        BOOL hasPre = NO;
        if (@available(macOS 12.0, *)) {
            pd2.preloadedLibraries = dyn2 ? @[dyn2] : @[];
            hasPre = dyn2 != nil;
        }
        e = nil;
        id<MTLComputePipelineState> ps2 = hasPre ? [dev newComputePipelineStateWithDescriptor:pd2 options:0 reflection:nil error:&e] : nil;
        int ran2 = 0, bad2 = 0;
        if (ps2) {
            id<MTLBuffer> b2 = [dev newBufferWithLength:16 * sizeof(int) options:MTLResourceStorageModeShared];
            ran2 = run_compute_1buf(q, ps2, b2, 16);
            if (ran2) for (int i = 0; i < 16; i++) { int want = (i + 1) + (i * 3) * 10; if (((int *)b2.contents)[i] != want) bad2++; }
        }
        report("dynamic_library", ran && bad == 0 && ser && dyn2 != nil && ran2 && bad2 == 0,
               "funcs=[%s] ser=%d reopen=%d ran=%d bad=%d ran2=%d bad2=%d", dynNames.UTF8String, ser, dyn2 != nil, ran, bad, ran2, bad2);
    }
}

static void test_function_pointer(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    @autoreleasepool {
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
                         "[[visible]] int fp_add1(int x) { return x + 1; }\n"
                         "[[visible]] int fp_mul2(int x) { return x * 2; }\n"
                         "kernel void fp_call(device int *out [[buffer(0)]], visible_function_table<int(int)> table [[buffer(1)]], uint tid [[thread_position_in_grid]]) {\n"
                         "  auto f = table[0];\n  out[tid] = f((int)tid);\n}\n";
        NSError *e = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
        if (!lib) { report("function_pointer", 0, "library compile failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        id<MTLFunction> k = [lib newFunctionWithName:@"fp_call"];
        id<MTLFunction> f1 = [lib newFunctionWithName:@"fp_add1"];
        id<MTLFunction> f2 = [lib newFunctionWithName:@"fp_mul2"];
        if (!k || !f1 || !f2) { report("function_pointer", 0, "functions unavailable (kernel=%d f1=%d f2=%d)", k != nil, f1 != nil, f2 != nil); return; }
        MTLLinkedFunctions *lf = [MTLLinkedFunctions new];
        lf.functions = @[f1, f2];
        MTLComputePipelineDescriptor *pd = [MTLComputePipelineDescriptor new];
        pd.computeFunction = k; pd.linkedFunctions = lf;
        e = nil;
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithDescriptor:pd options:0 reflection:nil error:&e];
        if (!ps) { report("function_pointer", 0, "pipeline creation failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        id<MTLFunctionHandle> h1 = [ps functionHandleWithFunction:f1];
        id<MTLFunctionHandle> h2 = [ps functionHandleWithFunction:f2];
        MTLVisibleFunctionTableDescriptor *vd = [MTLVisibleFunctionTableDescriptor new];
        vd.functionCount = 2;
        id<MTLVisibleFunctionTable> vt = [ps newVisibleFunctionTableWithDescriptor:vd];
        if (!vt) { report("function_pointer", 0, "newVisibleFunctionTable returned nil"); return; }
        [vt setFunction:h1 atIndex:0]; [vt setFunction:h2 atIndex:1];
        id<MTLBuffer> out = [dev newBufferWithLength:16 * sizeof(int) options:MTLResourceStorageModeShared];
        id<MTLBuffer> out2 = [dev newBufferWithLength:16 * sizeof(int) options:MTLResourceStorageModeShared];
        int ran = 0, ok1 = 0, ok2 = 0;
        for (int pass = 0; pass < 2; pass++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:ps];
            [enc setBuffer:(pass ? out2 : out) offset:0 atIndex:0];
            [enc setVisibleFunctionTable:vt atBufferIndex:1];
            [enc dispatchThreads:MTLSizeMake(16, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [enc endEncoding];
            [cb commit]; [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) break;
            ran++;
            if (pass == 0) {
                ok1 = 1; for (int i = 0; i < 16; i++) if (((int *)out.contents)[i] != i + 1) ok1 = 0;
                [vt setFunction:h2 atIndex:0];
            } else {
                ok2 = 1; for (int i = 0; i < 16; i++) if (((int *)out2.contents)[i] != i * 2) ok2 = 0;
            }
        }
        report("function_pointer", ran == 2 && ok1 && ok2, "handles=%d/%d ran=%d call_add1=%d call_mul2=%d", h1 != nil, h2 != nil, ran, ok1, ok2);
    }
}

static int nearf(float a, float b) { return fabsf(a - b) < 0.01f; }

static void test_sparse_texture(id<MTLDevice> dev, id<MTLCommandQueue> q) {
    @autoreleasepool {
        MTLSize ts = [dev sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:MTLPixelFormatRGBA8Unorm sampleCount:1];
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypeSparse;
        hd.size = 8 * 1024 * 1024;
        hd.storageMode = MTLStorageModePrivate;
        id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
        if (ts.width == 0 || ts.height == 0) {
            // sparse textures are off: the device must advertise no sparse support at all
            NSUInteger bytes = [dev sparseTileSizeInBytes];
            MTLSize ts2 = MTLSizeMake(0, 0, 0);
            NSUInteger bytes2 = 0;
            if (@available(macOS 13.0, *)) {
                ts2 = [dev sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:MTLPixelFormatRGBA8Unorm sampleCount:1 sparsePageSize:1];
                bytes2 = [dev sparseTileSizeInBytesForSparsePageSize:1];
            }
            report("sparse_texture_disabled", bytes == 0 && bytes2 == 0 && ts2.width == 0 && ts2.height == 0 && heap == nil,
                   "tile=%lux%lu bytes=%lu page_tile=%lux%lu page_bytes=%lu heap=%s",
                   (unsigned long)ts.width, (unsigned long)ts.height, (unsigned long)bytes,
                   (unsigned long)ts2.width, (unsigned long)ts2.height, (unsigned long)bytes2, heap ? "created" : "nil");
            return;
        }
        if (!heap) { report("sparse_texture", 0, "sparse heap creation failed (tile %lux%lu)", (unsigned long)ts.width, (unsigned long)ts.height); return; }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> tex = [heap newTextureWithDescriptor:td];
        if (!tex) { report("sparse_texture", 0, "sparse texture creation failed"); return; }
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
                         "kernel void sp_write(texture2d<float, access::write> t [[texture(0)]], constant float *in [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) { if (gid.x == 0 && gid.y == 0) t.write(float4(in[0], in[1], in[2], in[3]), gid); }\n"
                         "kernel void sp_read(texture2d<float, access::read> t [[texture(0)]], device float *out [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) { if (gid.x == 0 && gid.y == 0) { float4 v = t.read(gid); out[0] = v.x; out[1] = v.y; out[2] = v.z; out[3] = v.w; } }\n";
        NSError *e = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&e];
        if (!lib) { report("sparse_texture", 0, "helper library failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        id<MTLFunction> fw = [lib newFunctionWithName:@"sp_write"];
        id<MTLFunction> fr = [lib newFunctionWithName:@"sp_read"];
        id<MTLComputePipelineState> pw = fw ? [dev newComputePipelineStateWithFunction:fw error:&e] : nil;
        id<MTLComputePipelineState> pr = fr ? [dev newComputePipelineStateWithFunction:fr error:&e] : nil;
        if (!pw || !pr) { report("sparse_texture", 0, "helper pipelines failed: %s", e.localizedDescription.UTF8String ?: "-"); return; }
        id<MTLBuffer> out = [dev newBufferWithLength:4 * sizeof(float) options:MTLResourceStorageModeShared];
        const float v1[4] = { 0.25f, 0.5f, 0.75f, 1.0f }, v2[4] = { 1.0f, 0.75f, 0.5f, 0.25f };
        MTLRegion whole = MTLRegionMake2D(0, 0, 256, 256), part = MTLRegionMake2D(0, 0, 128, 128);
        int map_ok = 0, read1 = 0, unmap1 = 0, map2 = 0, read2 = 0, unmap2 = 0, pmap = 0, pread = 0, punmap = 0;
        // phases: 0 map+write v1, 1 read v1, 2 unmap, 3 map+write v2, 4 read v2, 5 unmap,
        //         6 partial map+write v1, 7 read v1, 8 partial unmap
        for (int phase = 0; phase < 9; phase++) {
            @autoreleasepool {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                if (phase == 0 || phase == 2 || phase == 3 || phase == 5 || phase == 6 || phase == 8) {
                    id<MTLResourceStateCommandEncoder> rs = [cb resourceStateCommandEncoder];
                    if (!rs) { break; }
                    BOOL map = !(phase == 2 || phase == 5 || phase == 8);
                    MTLRegion r = (phase >= 6) ? part : whole;
                    [rs updateTextureMapping:tex mode:(map ? MTLSparseTextureMappingModeMap : MTLSparseTextureMappingModeUnmap) region:r mipLevel:0 slice:0];
                    [rs endEncoding];
                }
                if (phase == 0 || phase == 1 || phase == 3 || phase == 4 || phase == 6 || phase == 7) {
                    int write = (phase == 0 || phase == 3 || phase == 6);
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    [enc setComputePipelineState:(write ? pw : pr)];
                    [enc setTexture:tex atIndex:0];
                    if (write) {
                        const float *v = (phase == 3) ? v2 : v1;
                        [enc setBytes:v length:sizeof v1 atIndex:0];
                        [enc setBuffer:out offset:0 atIndex:1];
                    } else [enc setBuffer:out offset:0 atIndex:0];
                    [enc dispatchThreads:MTLSizeMake(32, 32, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
                    [enc endEncoding];
                }
                [cb commit]; [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) {
                    printf("  sparse phase %d: command buffer status %ld err=%s\n", phase, (long)cb.status,
                           cb.error ? cb.error.localizedDescription.UTF8String : "-");
                    break;
                }
                float *v = (float *)out.contents;
                if (phase == 0) map_ok = 1;
                else if (phase == 1) read1 = nearf(v[0], 0.25f) && nearf(v[1], 0.5f) && nearf(v[2], 0.75f) && nearf(v[3], 1.0f);
                else if (phase == 2) unmap1 = 1;
                else if (phase == 3) map2 = 1;
                else if (phase == 4) read2 = nearf(v[0], 1.0f) && nearf(v[1], 0.75f) && nearf(v[2], 0.5f) && nearf(v[3], 0.25f);
                else if (phase == 5) unmap2 = 1;
                else if (phase == 6) pmap = 1;
                else if (phase == 7) pread = nearf(v[0], 0.25f) && nearf(v[1], 0.5f) && nearf(v[2], 0.75f) && nearf(v[3], 1.0f);
                else if (phase == 8) punmap = 1;
            }
        }
        report("sparse_texture", map_ok && read1 && unmap1 && map2 && read2 && unmap2 && pmap && pread && punmap,
               "tile=%lux%lu map=%d read1=%d unmap1=%d map2=%d read2=%d unmap2=%d partial=%d/%d/%d",
               (unsigned long)ts.width, (unsigned long)ts.height, map_ok, read1, unmap1, map2, read2, unmap2, pmap, pread, punmap);
    }
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("RESULT FAIL no NVMTL device\n"); return 1; }
        printf("device %s dynamic=%d fnptr=%d\n", dev.name.UTF8String, dev.supportsDynamicLibraries, dev.supportsFunctionPointers);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        test_binary_archive(dev, q);
        test_dynamic_library(dev, q);
        test_function_pointer(dev, q);
        test_sparse_texture(dev, q);
        printf("SUMMARY pass=%d fail=%d\n", g_pass, g_fail);
        printf("%s\n", g_fail == 0 ? "RESULT OK" : "RESULT FAIL");
        return g_fail ? 1 : 0;
    }
}
