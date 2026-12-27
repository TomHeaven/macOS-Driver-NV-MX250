// lifecycle_stress_probe (test169, s4): concurrent Metal object-lifecycle stress and abnormal-exit probe.
// Uses only the public Metal API (the same reviewed path as mtlprobe / pool_idle_probe; no raw RM escapes).
//
// Modes:
//   stress [threads=4] [rounds=6]
//       Each worker thread compiles its OWN tiny shader library from source (concurrent AIR->SPIR-V / translator and
//       pipeline creation), then runs `rounds` cycles that create/use/destroy:
//         - shared + private MTLBuffers of varying sizes (4 KiB .. 3 MiB, crossing the >=1 MiB res3 sparse threshold)
//         - a 64x64 shared render-target texture, a 512x512 private texture and (every 3rd round) a 4x MSAA private
//           render target with a resolve texture
//         - a fresh compute pipeline state per round (pipeline-cache / descriptor lifecycle)
//         - command buffers with compute, blit and render encoders on a per-thread queue
//       Every round validates the GPU results (compute fill readback, blit fill of a private buffer, rendered pixel
//       values) before releasing all objects in an autoreleasepool. Prints progress and a final RESULT OK / RESULT FAIL.
//   spin [threads=1] [words=262144] [max_iters=0]
//       Creates a device, buffer, pipeline and queue, prints "READY pid=<pid>" and then keeps committing compute
//       command buffers (up to 4 in flight), printing "inflight <n>" periodically, for abnormal-exit testing
//       (SIGKILL / SIGTERM while GPU work is queued). With max_iters > 0 it drains, validates and prints RESULT OK.
// Release-safe: no files are written by the probe itself; no network, no sudo, no GUI.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int g_verbose = 0;
static pthread_mutex_t g_out_lock = PTHREAD_MUTEX_INITIALIZER;

static void tprintf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void tprintf(const char *fmt, ...)
{
    va_list ap;
    pthread_mutex_lock(&g_out_lock);
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    fflush(stdout);
    pthread_mutex_unlock(&g_out_lock);
}

static id<MTLDevice> pick_nv(void)
{
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound) return d;
    }
    return nil;
}

static NSString *shader_source(int uid)
{
    return [NSString stringWithFormat:
        @"#include <metal_stdlib>\n"
        @"using namespace metal;\n"
        @"kernel void filln_%d(device uint *out [[buffer(0)]], constant uint &v [[buffer(1)]], "
        @"constant uint &n [[buffer(2)]], uint id [[thread_position_in_grid]]) {\n"
        @"    if (id < n) out[id] = v + (id ^ v);\n"
        @"}\n", uid];
}

static int check_words(const uint32_t *p, uint32_t n, uint32_t v)
{
    for (uint32_t i = 0; i < n; i++)
        if (p[i] != v + (i ^ v)) return 0;
    return 1;
}

typedef struct {
    uint32_t r, g, b, a;   // expected BGRA8 bytes
} Pixel;

static int check_pixel(const uint8_t *px, Pixel e)
{
    return abs((int)px[0] - (int)e.b) <= 2 && abs((int)px[1] - (int)e.g) <= 2 &&
           abs((int)px[2] - (int)e.r) <= 2 && abs((int)px[3] - (int)e.a) <= 2;
}

#define MAX_THREADS 16
#define MAX_ROUNDS 64

@interface LSWorker : NSObject {
@public
    int tid;
    int rounds;
    id<MTLDevice> dev;
    int fails;
    int rounds_done;
}
- (void)run;
- (int)runRound:(int)r queue:(id<MTLCommandQueue>)q pso:(id<MTLComputePipelineState>)pso fn:(id<MTLFunction>)fn;
@end

@implementation LSWorker
- (int)runRound:(int)r queue:(id<MTLCommandQueue>)q pso:(id<MTLComputePipelineState>)pso fn:(id<MTLFunction>)fn
{
    static const NSUInteger kSizes[] = { 4096, 65536, 262144, 524288, 1048576, 3 * 1024 * 1024 };
    const NSUInteger nsz = sizeof kSizes / sizeof kSizes[0];
    NSUInteger sz = kSizes[(NSUInteger)(tid + r) % nsz];
    uint32_t base = (uint32_t)(0x2000 + (r * 37) + (tid * 101));

    // Per-round pipeline state (cache hit; exercises PSO create/destroy lifetime).
    NSError *err = nil;
    id<MTLComputePipelineState> rpso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!rpso) {
        tprintf("FAIL thread %d round %d: newComputePipelineStateWithFunction: %s\n", tid, r,
                err ? [[err localizedDescription] UTF8String] : "(nil error)");
        return 1;
    }

    id<MTLBuffer> bShared = [dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    id<MTLBuffer> bPriv = [dev newBufferWithLength:sz options:MTLResourceStorageModePrivate];
    id<MTLBuffer> comp = [dev newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> rb = [dev newBufferWithLength:256 + 64 * 64 * 4 options:MTLResourceStorageModeShared];
    if (!bShared || !bPriv || !comp || !rb) {
        tprintf("FAIL thread %d round %d: buffer allocation failed (size %lu)\n", tid, r, (unsigned long)sz);
        return 1;
    }
    memset([comp contents], 0, 4096 * 4);
    memset([rb contents], 0, 256 + 64 * 64 * 4);
    uint32_t nwords = 4096;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:64 height:64 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> texShared = [dev newTextureWithDescriptor:td];
    if (!texShared) { tprintf("FAIL thread %d round %d: shared texture\n", tid, r); return 1; }

    MTLTextureDescriptor *ptd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:512 height:512 mipmapped:NO];
    ptd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    ptd.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texPriv = [dev newTextureWithDescriptor:ptd];
    if (!texPriv) { tprintf("FAIL thread %d round %d: private texture\n", tid, r); return 1; }

    const BOOL wantMsaa = (r % 3 == 0) && [dev supportsTextureSampleCount:4];
    id<MTLTexture> texMsaa = nil, texResolve = nil;
    if (wantMsaa) {
        MTLTextureDescriptor *mtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:256 height:256 mipmapped:NO];
        mtd.usage = MTLTextureUsageRenderTarget;
        mtd.storageMode = MTLStorageModePrivate;
        mtd.textureType = MTLTextureType2DMultisample;
        mtd.sampleCount = 4;
        texMsaa = [dev newTextureWithDescriptor:mtd];
        MTLTextureDescriptor *rtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:256 height:256 mipmapped:NO];
        rtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        rtd.storageMode = MTLStorageModePrivate;
        texResolve = [dev newTextureWithDescriptor:rtd];
        if (!texMsaa || !texResolve) { tprintf("FAIL thread %d round %d: msaa textures\n", tid, r); return 1; }
    }

    id<MTLBuffer> privRead = [dev newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
    if (!privRead) { tprintf("FAIL thread %d round %d: privRead\n", tid, r); return 1; }
    memset([privRead contents], 0, 4096 * 4);

    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (!cb) { tprintf("FAIL thread %d round %d: command buffer\n", tid, r); return 1; }

    // Compute fill into `comp` with this round's fresh PSO.
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:rpso];
    [ce setBuffer:comp offset:0 atIndex:0];
    [ce setBytes:&base length:sizeof base atIndex:1];
    [ce setBytes:&nwords length:sizeof nwords atIndex:2];
    [ce dispatchThreadgroups:MTLSizeMake((4096 + 63) / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding];

    // Blit: fill the head of the private buffer, copy it back; blit the compute result too.
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be fillBuffer:bPriv range:NSMakeRange(0, 64) value:0xAB];
    [be copyFromBuffer:bPriv sourceOffset:0 toBuffer:rb destinationOffset:0 size:64];
    [be copyFromBuffer:comp sourceOffset:0 toBuffer:privRead destinationOffset:0 size:4096 * 4];
    [be endEncoding];

    // Render: clear 64x64 shared, 512x512 private, and (sometimes) 4x MSAA -> resolve; blit each to a buffer.
    const MTLClearColor clearShared = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = texShared;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = clearShared;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re endEncoding];

    const MTLClearColor clearPriv = MTLClearColorMake(1.0, 0.25, 0.5, 1.0);   // R=255 G=64 B=128 A=255
    MTLRenderPassDescriptor *pp = [MTLRenderPassDescriptor renderPassDescriptor];
    pp.colorAttachments[0].texture = texPriv;
    pp.colorAttachments[0].loadAction = MTLLoadActionClear;
    pp.colorAttachments[0].storeAction = MTLStoreActionStore;
    pp.colorAttachments[0].clearColor = clearPriv;
    re = [cb renderCommandEncoderWithDescriptor:pp];
    [re endEncoding];

    int msaaIdx = -1;
    id<MTLBuffer> msaaRead = nil;
    if (wantMsaa) {
        const MTLClearColor clearMsaa = MTLClearColorMake(0.5, 1.0, 0.25, 1.0);  // R=128 G=255 B=64 A=255
        MTLRenderPassDescriptor *mp = [MTLRenderPassDescriptor renderPassDescriptor];
        mp.colorAttachments[0].texture = texMsaa;
        mp.colorAttachments[0].resolveTexture = texResolve;
        mp.colorAttachments[0].loadAction = MTLLoadActionClear;
        mp.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
        mp.colorAttachments[0].clearColor = clearMsaa;
        re = [cb renderCommandEncoderWithDescriptor:mp];
        [re endEncoding];
        msaaRead = [dev newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
        if (!msaaRead) { tprintf("FAIL thread %d round %d: msaaRead\n", tid, r); return 1; }
        msaaIdx = 1;
    }

    id<MTLBuffer> texRead = [dev newBufferWithLength:512 * 512 * 4 options:MTLResourceStorageModeShared];
    if (!texRead) { tprintf("FAIL thread %d round %d: texRead\n", tid, r); return 1; }
    const uint8_t *texReadPtr = (const uint8_t *)[texRead contents];
    id<MTLBlitCommandEncoder> be2 = [cb blitCommandEncoder];
    [be2 copyFromTexture:texShared sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                  sourceSize:MTLSizeMake(64, 64, 1) toBuffer:rb destinationOffset:256 destinationBytesPerRow:64 * 4
      destinationBytesPerImage:64 * 64 * 4];
    [be2 copyFromTexture:texPriv sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                  sourceSize:MTLSizeMake(64, 64, 1) toBuffer:texRead destinationOffset:0 destinationBytesPerRow:512 * 4
      destinationBytesPerImage:512 * 512 * 4];
    if (msaaIdx >= 0)
        [be2 copyFromTexture:texResolve sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(64, 64, 1) toBuffer:msaaRead destinationOffset:0 destinationBytesPerRow:64 * 4
          destinationBytesPerImage:64 * 64 * 4];
    [be2 endEncoding];

    [cb commit];
    [cb waitUntilCompleted];
    if ([cb status] != MTLCommandBufferStatusCompleted) {
        tprintf("FAIL thread %d round %d: command buffer status %ld error: %s\n", tid, r, (long)[cb status],
                [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
        return 1;
    }

    // Validate every GPU result before the objects go away.
    const uint32_t *cw = (const uint32_t *)[comp contents];
    if (!check_words(cw, 4096, base)) {
        tprintf("FAIL thread %d round %d: compute readback mismatch (first %#x %#x expected %#x %#x)\n",
                tid, r, cw[0], cw[1], base, base + (1u ^ base));
        return 1;
    }
    const uint8_t *fb = (const uint8_t *)[rb contents];
    for (int i = 0; i < 64; i++)
        if (fb[i] != 0xAB) { tprintf("FAIL thread %d round %d: private buffer blit fill value %#x at %d\n", tid, r, fb[i], i); return 1; }
    if (!check_pixel(fb + 256, (Pixel){ 0x40, 0x80, 0xC0, 0xFF })) {
        tprintf("FAIL thread %d round %d: shared render pixel %u %u %u %u\n", tid, r,
                fb[256 + 2], fb[256 + 1], fb[256], fb[256 + 3]);
        return 1;
    }
    if (!check_pixel(texReadPtr, (Pixel){ 0xFF, 0x40, 0x80, 0xFF })) {
        tprintf("FAIL thread %d round %d: private render pixel %u %u %u %u\n", tid, r,
                texReadPtr[2], texReadPtr[1], texReadPtr[0], texReadPtr[3]);
        return 1;
    }
    if (msaaIdx >= 0) {
        const uint8_t *mp = (const uint8_t *)[msaaRead contents];
        if (!check_pixel(mp, (Pixel){ 0x80, 0xFF, 0x40, 0xFF })) {
            tprintf("FAIL thread %d round %d: msaa resolve pixel %u %u %u %u\n", tid, r,
                    mp[2], mp[1], mp[0], mp[3]);
            return 1;
        }
    }
    if (g_verbose)
        tprintf("  thread %d round %d ok (buf %lu B, msaa=%d)\n", tid, r, (unsigned long)sz, wantMsaa ? 1 : 0);
    return 0;
}

- (void)run
{
    @autoreleasepool {
        NSError *err = nil;
        // Every thread compiles its own unique shader source concurrently (translator / pipeline path).
        NSString *src = shader_source(1000 + tid);
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) {
            tprintf("FAIL thread %d: newLibraryWithSource: %s\n", tid,
                    err ? [[err localizedDescription] UTF8String] : "(nil error)");
            fails++;
            return;
        }
        NSString *fname = [NSString stringWithFormat:@"filln_%d", 1000 + tid];
        id<MTLFunction> fn = [lib newFunctionWithName:fname];
        if (!fn) { tprintf("FAIL thread %d: newFunctionWithName %s\n", tid, [fname UTF8String]); fails++; return; }
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
        if (!pso) {
            tprintf("FAIL thread %d: initial pipeline: %s\n", tid,
                    err ? [[err localizedDescription] UTF8String] : "(nil error)");
            fails++;
            return;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { tprintf("FAIL thread %d: newCommandQueue\n", tid); fails++; return; }
        tprintf("thread %d: unique shader compiled and pipeline ready\n", tid);
        for (int r = 0; r < rounds; r++) {
            @autoreleasepool {
                if ([self runRound:r queue:q pso:pso fn:fn] != 0) { fails++; return; }
                rounds_done++;
            }
        }
        tprintf("PASS thread %d completed %d rounds\n", tid, rounds_done);
    }
}
@end

static void *worker_entry(void *p)
{
    @autoreleasepool {
        [(__bridge LSWorker *)p run];
    }
    return NULL;
}

static int run_stress(int threads, int rounds)
{
    if (threads < 1) threads = 1;
    if (threads > MAX_THREADS) threads = MAX_THREADS;
    if (rounds < 1) rounds = 1;
    if (rounds > MAX_ROUNDS) rounds = MAX_ROUNDS;
    id<MTLDevice> dev = pick_nv();
    if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
    printf("device: %s\nmode: stress threads=%d rounds=%d\n", [[dev name] UTF8String], threads, rounds);
    fflush(stdout);
    NSMutableArray *workers = [NSMutableArray arrayWithCapacity:(NSUInteger)threads];
    pthread_t th[MAX_THREADS];
    for (int i = 0; i < threads; i++) {
        LSWorker *w = [[LSWorker alloc] init];
        w->tid = i; w->rounds = rounds; w->dev = dev; w->fails = 0; w->rounds_done = 0;
        [workers addObject:w];
    }
    for (int i = 0; i < threads; i++) {
        LSWorker *w = workers[(NSUInteger)i];
        if (pthread_create(&th[i], NULL, worker_entry, (__bridge void *)w) != 0) {
            printf("FAIL pthread_create %d\n", i);
            return 3;
        }
    }
    for (int i = 0; i < threads; i++) pthread_join(th[i], NULL);
    int fails = 0, total_rounds = 0;
    for (LSWorker *w in workers) {
        fails += w->fails;
        total_rounds += w->rounds_done;
        if (g_verbose) printf("  worker %d: fails=%d rounds=%d\n", w->tid, w->fails, w->rounds_done);
    }
    printf("threads=%d rounds_requested=%d rounds_completed=%d fails=%d\n", threads, threads * rounds,
           total_rounds, fails);
    printf("RESULT %s\n", fails == 0 && total_rounds == threads * rounds ? "OK" : "FAIL");
    return fails == 0 && total_rounds == threads * rounds ? 0 : 1;
}

static int run_spin(int words, long max_iters)
{
    if (words < 4096) words = 4096;
    if (words > (1 << 22)) words = (1 << 22);   // up to 16 MiB of uint32
    id<MTLDevice> dev = pick_nv();
    if (!dev) { printf("FAIL no NVMTL device\nRESULT FAIL\n"); return 2; }
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:shader_source(77) options:nil error:&err];
    id<MTLFunction> fn = lib ? [lib newFunctionWithName:@"filln_77"] : nil;
    id<MTLComputePipelineState> pso = fn ? [dev newComputePipelineStateWithFunction:fn error:&err] : nil;
    if (!lib || !fn || !pso) {
        printf("FAIL spin setup: %s\nRESULT FAIL\n", err ? [[err localizedDescription] UTF8String] : "(nil error)");
        return 3;
    }
    id<MTLBuffer> buf = [dev newBufferWithLength:(NSUInteger)words * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (!buf || !q) { printf("FAIL spin buffer/queue\nRESULT FAIL\n"); return 4; }
    printf("device: %s\nmode: spin words=%d max_iters=%ld\n", [[dev name] UTF8String], words, max_iters);
    printf("READY pid=%d\n", (int)getpid());
    fflush(stdout);
    const NSUInteger nwords = (NSUInteger)words;
    MTLSize grid = MTLSizeMake((nwords + 63) / 64, 1, 1);
    MTLSize tg = MTLSizeMake(64, 1, 1);
    NSMutableArray *pending = [NSMutableArray arrayWithCapacity:8];
    uint32_t last_base = 0;
    int queued_printed = 0;
    for (long it = 0;; it++) {
        @autoreleasepool {
            uint32_t base = (uint32_t)(0x3000 + (it & 0xffff));
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce setBuffer:buf offset:0 atIndex:0];
            [ce setBytes:&base length:sizeof base atIndex:1];
            [ce setBytes:&nwords length:sizeof nwords atIndex:2];
            [ce dispatchThreadgroups:grid threadsPerThreadgroup:tg];
            [ce endEncoding];
            [cb commit];
            [pending addObject:cb];
            last_base = base;
            if (!queued_printed && [pending count] >= 2) {
                printf("QUEUED %lu\n", (unsigned long)[pending count]);
                fflush(stdout);
                queued_printed = 1;
            }
            if ([pending count] >= 4) {
                id<MTLCommandBuffer> old = pending[0];
                [old waitUntilCompleted];
                if ([old status] != MTLCommandBufferStatusCompleted) {
                    printf("FAIL spin command buffer status %ld error: %s\n", (long)[old status],
                           [old error] ? [[[old error] localizedDescription] UTF8String] : "(none)");
                    printf("RESULT FAIL\n");
                    return 5;
                }
                [pending removeObjectAtIndex:0];
            }
            if (it < 12 || (it % 64) == 0) {
                printf("inflight %ld\n", it + 1);
                fflush(stdout);
            }
            if (max_iters > 0 && it + 1 >= max_iters) break;
        }
    }
    for (id<MTLCommandBuffer> cb in pending) {
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            printf("FAIL spin drain status %ld error: %s\n", (long)[cb status],
                   [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
            printf("RESULT FAIL\n");
            return 5;
        }
    }
    const uint32_t *p = (const uint32_t *)[buf contents];
    if (!check_words(p, (uint32_t)nwords, last_base)) {
        printf("FAIL spin readback mismatch (first %#x expected %#x)\n", p[0], last_base);
        printf("RESULT FAIL\n");
        return 6;
    }
    printf("PASS spin drained and validated after %ld commits\n", max_iters > 0 ? max_iters : 0);
    printf("RESULT OK\n");
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            printf("usage: lifecycle_stress_probe stress [threads] [rounds] | spin [words] [max_iters]\n");
            return 64;
        }
        if (!strcmp(argv[1], "stress")) {
            int threads = argc > 2 ? atoi(argv[2]) : 4;
            int rounds = argc > 3 ? atoi(argv[3]) : 6;
            if (getenv("LIFECYCLE_VERBOSE")) g_verbose = 1;
            return run_stress(threads, rounds);
        }
        if (!strcmp(argv[1], "spin")) {
            int words = argc > 2 ? atoi(argv[2]) : 262144;
            long iters = argc > 3 ? atol(argv[3]) : 0;
            return run_spin(words, iters);
        }
        printf("unknown mode %s\n", argv[1]);
        return 64;
    }
}
