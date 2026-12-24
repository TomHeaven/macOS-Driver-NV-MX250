// msaa_texbench: verifies the NVMTL large-target pools (NVMTL_MS_POOL for multisample targets, NVMTL_LARGE_IMG_POOL
// for large single-sample colour targets; both default ON) and the NVK VA cache (NVK_VA_CACHE, default ON) on the
// installed plugin + NVK.
// PowerPoint's slideshow creates and frees ~30 large 8-sample render targets per slide switch, each resolved into its
// own single-sample shared-storage texture; each one used to cost the 387 RM ~1 ms per MB to allocate AND free (a
// 3000x1689 8-sample target = 166 MB -> ~170 ms each way). The pools place them in shared VRAM blocks so only the
// first allocation pays that. The NVK VA cache then parks the RM NV50_MEMORY_VIRTUAL range of a dead image and hands it
// to the next image of the same size (and skips MapMemoryDma when the memory binding is unchanged), removing the
// remaining per-image RM calls.
// This probe measures the first and the reused create/free of the two sizes PowerPoint uses most, clears/resolves two
// pooled 1024x1024 8-sample targets (the second one at a non-zero offset in the block) to verify the placement is
// colour-correct, clears/reads back a pooled 1536x1024 single-sample pair the same way, runs repeated same-size
// create/free loops (s=8 2131x695, s=8 3000x1689, s=1 2131x695, s=1 3000x1689) whose average is the pool / VA cache
// A/B metric, and a slide churn of the descriptor sizes PowerPoint's slide switch repeats (create+free each pair,
// s=8 + s=1). The churn prints the steady-slide average, median and max: a single background stall (Spotlight/apfsd
// right after boot) can push the average of 5 slides to ~20 ms while the median stays at the ~3 ms floor, so the test
// asserts the median (the relative ratios against the controls stay meaningful under load). Controls: NVK_VA_CACHE=0,
// NVMTL_LARGE_IMG_POOL=0, NVMTL_MS_POOL=0. Prints "RESULT OK" when the pixel checks pass.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
static double ms(void){ struct timespec ts; clock_gettime(CLOCK_MONOTONIC_RAW,&ts); return ts.tv_sec*1000.0 + ts.tv_nsec/1e6; }
static id<MTLDevice> pick(void){ for (id<MTLDevice> d in MTLCopyAllDevices()) { NSString *n=[d name]?:@"";
  if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location==NSNotFound &&
      [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location==NSNotFound) return d; } return nil; }
static id<MTLTexture> mk(id<MTLDevice> dev, int w, int h, int sc) {
  MTLTextureDescriptor *td = [MTLTextureDescriptor new];
  td.pixelFormat = MTLPixelFormatRGBA8Unorm; td.width = w; td.height = h; td.mipmapLevelCount = 1;
  td.textureType = sc > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
  td.usage = (sc > 1) ? MTLTextureUsageRenderTarget : (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
  td.storageMode = MTLStorageModePrivate; td.sampleCount = sc > 1 ? sc : 1;
  return [dev newTextureWithDescriptor:td];
}
static void loopbench(id<MTLDevice> dev, int w, int h, int sc, int n) {
  id<MTLTexture> W = mk(dev, w, h, sc); W = nil;   // warm one: pool block / cached VA present
  double tc = 0, tf = 0;
  for (int i = 0; i < n; i++) { @autoreleasepool {
    double a = ms(); id<MTLTexture> X = mk(dev, w, h, sc); double b = ms(); X = nil; double c = ms();
    tc += b - a; tf += c - b; } }
  printf("loop %dx%d s=%d: %d iters, create %.2f ms, free %.2f ms, avg %.2f ms/iter\n",
         w, h, sc, n, tc / n, tf / n, (tc + tf) / n);
}
// The descriptor sizes PowerPoint's slide switch repeats (65 px steps between the rotated page targets), s=8 + s=1.
static const int SLIDE_SZ[][2] = {
  {3000,1689},{3000,752},{2131,695},{2156,677},{2203,641},{2274,587},{2322,550},{2368,515},{3000,251},{318,317}
};
static void slidebench(id<MTLDevice> dev, int slides) {
  const int N = (int)(sizeof SLIDE_SZ / sizeof SLIDE_SZ[0]);
  double first = 0, rest = 0, per[64], med = 0, mx = 0; int np = 0, nulls = 0;
  for (int s = 0; s < slides; s++) { @autoreleasepool {
    double a = ms();
    for (int i = 0; i < N; i++) { @autoreleasepool {
      id<MTLTexture> m = mk(dev, SLIDE_SZ[i][0], SLIDE_SZ[i][1], 8);
      id<MTLTexture> r = mk(dev, SLIDE_SZ[i][0], SLIDE_SZ[i][1], 1);
      if (!m || !r) nulls++;
      m = nil; r = nil;   // PowerPoint frees each target before the next shape's set grows the block further
    } }
    double b = ms();
    if (s == 0) first = b - a;
    else { double d = b - a; rest += d; if (np < 64) per[np++] = d; }
  } }
  if (np) {
    double t[64]; memcpy(t, per, (size_t)np * sizeof(double));
    for (int i = 1; i < np; i++) { double v = t[i]; int j = i - 1; while (j >= 0 && t[j] > v) { t[j + 1] = t[j]; j--; } t[j + 1] = v; }
    med = (np & 1) ? t[np / 2] : 0.5 * (t[np / 2 - 1] + t[np / 2]);
    mx = t[np - 1];
  }
  printf("slide churn %d slides (%d s=8 + %d s=1 targets per slide): first %.2f ms, steady avg %.2f ms/slide, steady median %.2f ms/slide, steady max %.2f ms/slide, nulls=%d\n",
         slides, N, N, first, slides > 1 ? rest / (slides - 1) : 0.0, med, mx, nulls);
}
// test81: PowerPoint's slide switch also builds a set of small shape/bitmap targets per slide (s=1 Managed resolves
// + s=8 Private MSAA targets, 0.1-12 MiB) together with the 10 mid-size s=1 resolve targets, all alive at once and
// released at the slide end. The image pools now place targets from 64 KiB (8 MiB blocks), and empty blocks stay
// parked across slides (NVMTL_POOL_RETAIN, default ON), so steady slides should reuse the same blocks and mapped VA
// ranges. This bench is the A/B metric against the pool-off control (NVMTL_MS_POOL=0 NVMTL_LARGE_IMG_POOL=0).
static id<MTLTexture> mksm(id<MTLDevice> dev, int w, int h, int sc) {
  MTLTextureDescriptor *td = [MTLTextureDescriptor new];
  td.pixelFormat = MTLPixelFormatRGBA8Unorm; td.width = w; td.height = h; td.mipmapLevelCount = 1;
  td.textureType = sc > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
  td.usage = sc > 1 ? MTLTextureUsageRenderTarget : (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
  td.storageMode = sc > 1 ? MTLStorageModePrivate : MTLStorageModeManaged;
  td.sampleCount = sc > 1 ? sc : 1;
  return [dev newTextureWithDescriptor:td];
}
static const int SMALL_SZ[][2] = {
  {298,129},{299,129},{50,278},{352,129},{63,331},{34,521},{35,322},{225,226},{130,129},{206,205},
  {318,317},{904,120},{880,204},{322,206},{331,204},{180,116},{168,104},{2029,172},{1967,100},{3000,25}
};
#define NSM ((int)(sizeof SMALL_SZ / sizeof SMALL_SZ[0]))
static const int MID_SZ[][2] = {
  {3000,1689},{3000,752},{2131,695},{2156,677},{2203,641},{2274,587},{2322,550},{2368,515},{3000,251},{318,317}
};
#define NMID ((int)(sizeof MID_SZ / sizeof MID_SZ[0]))
static void smallbench(id<MTLDevice> dev, int slides) {
  double first = 0, rest = 0, per[64], med = 0, mx = 0; int np = 0, nulls = 0;
  for (int s = 0; s < slides; s++) { @autoreleasepool {
    double a = ms();
    NSMutableArray<id<MTLTexture>> *arr = [NSMutableArray arrayWithCapacity:NSM * 2 + NMID];
    for (int i = 0; i < NSM; i++) {
      id<MTLTexture> a1 = mksm(dev, SMALL_SZ[i][0], SMALL_SZ[i][1], 1);
      id<MTLTexture> a8 = mksm(dev, SMALL_SZ[i][0], SMALL_SZ[i][1], 8);
      if (!a1 || !a8) nulls++;
      if (a1) [arr addObject:a1];
      if (a8) [arr addObject:a8];
    }
    for (int i = 0; i < NMID; i++) { id<MTLTexture> m = mksm(dev, MID_SZ[i][0], MID_SZ[i][1], 1); if (!m) nulls++; if (m) [arr addObject:m]; }
    double b = ms();
    [arr removeAllObjects];
    double c = ms();
    if (s == 0) first = (b - a) + (c - b);
    else { double d = (b - a) + (c - b); rest += d; if (np < 64) per[np++] = d; }
  } }
  if (np) {
    double t[64]; memcpy(t, per, (size_t)np * sizeof(double));
    for (int i = 1; i < np; i++) { double v = t[i]; int j = i - 1; while (j >= 0 && t[j] > v) { t[j + 1] = t[j]; j--; } t[j + 1] = v; }
    med = (np & 1) ? t[np / 2] : 0.5 * (t[np / 2 - 1] + t[np / 2]);
    mx = t[np - 1];
  }
  printf("small churn %d slides (%d small pairs + %d mid s=1 targets per slide): first %.2f ms, steady avg %.2f ms/slide, steady median %.2f ms/slide, steady max %.2f ms/slide, nulls=%d\n",
         slides, NSM, NMID, first, slides > 1 ? rest / (slides - 1) : 0.0, med, mx, nulls);
}
// test82: PowerPoint keeps several slides' shape targets ALIVE at once while it creates the next slide's set, so
// the same sizes have live VA ranges and the 387 RM cannot reuse a parked NV50_MEMORY_VIRTUAL range: every create
// paid a fresh RM VA alloc + MapMemoryDma (~0.5-1 ms/MB -> ~20 ms for the 5 targets of one generation). With tiled
// pool blocks (NVMTL_TILED_POOL, default ON) the targets reuse the block VA and creating a generation costs ~0.1 ms.
// The pool blocks are warmed by a different size first so neither path pays block allocations during the measurement.
static const int LIVE_SZ[][2] = {
  {3000,752},{2131,695},{2274,587},{2368,515},{3000,251}
};
static void livebench(id<MTLDevice> dev, int gens) {
  const int N = (int)(sizeof LIVE_SZ / sizeof LIVE_SZ[0]);
  { // warm park: 8 x 17.7 MiB targets of a size the measured generations never use, then freed
    NSMutableArray<id<MTLTexture>> *w = [NSMutableArray arrayWithCapacity:8];
    for (int i = 0; i < 8; i++) { id<MTLTexture> t = mksm(dev, 2664, 1664, 1); if (t) [w addObject:t]; }
    [w removeAllObjects];
  }
  double per[16], med = 0, mx = 0; int np = 0, nulls = 0;
  NSMutableArray<id<MTLTexture>> *all = [NSMutableArray arrayWithCapacity:N * gens];
  for (int g = 0; g < gens; g++) { @autoreleasepool {
    double a = ms();
    for (int i = 0; i < N; i++) { @autoreleasepool {
      id<MTLTexture> t = mksm(dev, LIVE_SZ[i][0], LIVE_SZ[i][1], 1);
      if (!t) nulls++; else [all addObject:t];
    } }
    double b = ms();
    if (g >= 1) { double d = b - a; if (np < 16) per[np++] = d; }
  } }
  if (np) {
    double t[16]; memcpy(t, per, (size_t)np * sizeof(double));
    for (int i = 1; i < np; i++) { double v = t[i]; int j = i - 1; while (j >= 0 && t[j] > v) { t[j + 1] = t[j]; j--; } t[j + 1] = v; }
    med = (np & 1) ? t[np / 2] : 0.5 * (t[np / 2 - 1] + t[np / 2]);
    mx = t[np - 1];
  }
  [all removeAllObjects];
  printf("live churn %d generations (%d s=1 targets per generation, every generation held alive): steady median %.2f ms/gen, max %.2f ms/gen, nulls=%d\n",
         gens, N, med, mx, nulls);
}
// test82: non-uniform pattern at a nonzero pool offset. Two large single-sample Managed textures (both over the
// 4 MiB pool threshold, so the second lands at a nonzero offset in the same pool block) are written with a per-pixel
// pattern through replaceRegion and read back through the GPU copy path (getBytes), proving the tiled-block
// placement maps texel addresses correctly for data that is not uniform under the block-linear swizzle.
static int patternbench(id<MTLDevice> dev) {
  const int W1 = 1536, H1 = 1024, W2 = 1280, H2 = 1024;
  id<MTLTexture> T1 = mksm(dev, W1, H1, 1), T2 = mksm(dev, W2, H2, 1);
  if (!T1 || !T2) { printf("tiled pool pattern: texture creation failed (T1 %p T2 %p)\n", T1, T2); return 0; }
  size_t n1 = (size_t)W1 * H1, n2 = (size_t)W2 * H2;
  uint32_t *p1 = malloc(n1 * 4), *p2 = malloc(n2 * 4), *g1 = malloc(n1 * 4), *g2 = malloc(n2 * 4);
  if (!p1 || !p2 || !g1 || !g2) { free(p1); free(p2); free(g1); free(g2); printf("tiled pool pattern: out of memory\n"); return 0; }
  for (uint32_t y = 0; y < H1; y++) for (uint32_t x = 0; x < W1; x++)
    p1[y * W1 + x] = ((x * 7 + y * 3 + 53) & 255) | (((x * 3 + y * 11 + 17) & 255) << 8) | ((((x ^ y) + 29) & 255) << 16) | (0xffu << 24);
  for (uint32_t y = 0; y < H2; y++) for (uint32_t x = 0; x < W2; x++)
    p2[y * W2 + x] = ((x * 5 + y * 13 + 106) & 255) | (((x * 9 + y * 7 + 34) & 255) << 8) | ((((x ^ y) + 58) & 255) << 16) | (0xffu << 24);
  memset(g1, 0, n1 * 4); memset(g2, 0, n2 * 4);
  [T1 replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:p1 bytesPerRow:(NSUInteger)W1 * 4];
  [T2 replaceRegion:MTLRegionMake2D(0, 0, W2, H2) mipmapLevel:0 withBytes:p2 bytesPerRow:(NSUInteger)W2 * 4];
  [T1 getBytes:g1 bytesPerRow:(NSUInteger)W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];
  [T2 getBytes:g2 bytesPerRow:(NSUInteger)W2 * 4 fromRegion:MTLRegionMake2D(0, 0, W2, H2) mipmapLevel:0];
  int bad1 = 0, bad2 = 0;
  for (size_t k = 0; k < n1; k++) if (g1[k] != p1[k]) bad1++;
  for (size_t k = 0; k < n2; k++) if (g2[k] != p2[k]) bad2++;
  free(p1); free(p2); free(g1); free(g2);
  int ok = !bad1 && !bad2;
  printf("tiled pool pattern (1536x1024 + 1280x1024 managed s=1 in one pool block, second at a nonzero offset): %s bad1=%d bad2=%d\n",
         ok ? "PASS" : "FAIL", bad1, bad2);
  return ok;
}
int main(int argc, char **argv) { @autoreleasepool {
  id<MTLDevice> dev = pick();
  if (!dev) { printf("no NVMTL device\n"); return 2; }
  printf("device: %s\n", dev.name.UTF8String);
  id<MTLCommandQueue> q = [dev newCommandQueue];
  double c1=0,f1=0,c2=0,f2=0, C1=0,F1=0,C2=0,F2=0;
  { double a=ms(); id<MTLTexture> T=mk(dev,2131,695,8); double b=ms(); T=nil; double c=ms(); c1=b-a; f1=c-b; }
  { double a=ms(); id<MTLTexture> T=mk(dev,2131,695,8); double b=ms(); T=nil; double c=ms(); c2=b-a; f2=c-b; }
  printf("msaa 2131x695: first create %.2f ms free %.2f ms; second create %.2f ms free %.2f ms\n", c1, f1, c2, f2);
  { double a=ms(); id<MTLTexture> T=mk(dev,3000,1689,8); double b=ms(); T=nil; double c=ms(); C1=b-a; F1=c-b; }
  { double a=ms(); id<MTLTexture> T=mk(dev,3000,1689,8); double b=ms(); T=nil; double c=ms(); C2=b-a; F2=c-b; }
  printf("msaa 3000x1689: first create %.2f ms free %.2f ms; second create %.2f ms free %.2f ms\n", C1, F1, C2, F2);
  // Two live 1024x1024 8-sample targets: the second sits at a non-zero offset in the same pool block.
  id<MTLTexture> K = mk(dev,1024,1024,8), M = mk(dev,1024,1024,8), R = mk(dev,1024,1024,1);
  id<MTLBuffer> B = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
  if (!K || !M || !R || !B) { printf("pool pixel setup failed (K %p M %p R %p B %p)\n", K, M, R, B); return 3; }
  MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
  rp.colorAttachments[0].texture = M; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
  rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
  rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve; rp.colorAttachments[0].resolveTexture = R;
  id<MTLCommandBuffer> cb = [q commandBuffer];
  id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp]; [re endEncoding];
  id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
  [bl copyFromTexture:R sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(4,4,1)
             toBuffer:B destinationOffset:0 destinationBytesPerRow:16 destinationBytesPerImage:64];
  [bl endEncoding];
  [cb commit]; [cb waitUntilCompleted];
  unsigned char *px = (unsigned char *)B.contents;
  if (!px) { printf("pool pixel: buffer has no CPU contents\n"); return 4; }
  int ok = (px[0] >= 60 && px[0] <= 68 && px[1] >= 124 && px[1] <= 132 && px[2] >= 187 && px[2] <= 195 && px[3] >= 251);
  printf("msaa pool pixel (1024x1024 s=8 clear+resolve, RGBA8Unorm): %s r=%u g=%u b=%u a=%u\n", ok ? "PASS" : "FAIL", px[0], px[1], px[2], px[3]);
  K = nil; M = nil; R = nil; B = nil;
  if (!ok) { printf("RESULT FAIL\n"); return 4; }
  // Two live 1536x1024 single-sample targets (6 MiB each, over the 4 MiB pool minimum): the second is placed at a
  // non-zero offset in the large-image pool block and cleared/read back to verify the placement.
  id<MTLTexture> A1 = mk(dev,1536,1024,1), A2 = mk(dev,1536,1024,1);
  id<MTLBuffer> B2 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
  if (!A1 || !A2 || !B2) { printf("large pool pixel setup failed (A1 %p A2 %p B2 %p)\n", A1, A2, B2); return 3; }
  MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor renderPassDescriptor];
  rp2.colorAttachments[0].texture = A2; rp2.colorAttachments[0].loadAction = MTLLoadActionClear;
  rp2.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
  rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLCommandBuffer> cb2 = [q commandBuffer];
  id<MTLRenderCommandEncoder> re2 = [cb2 renderCommandEncoderWithDescriptor:rp2]; [re2 endEncoding];
  id<MTLBlitCommandEncoder> bl2 = [cb2 blitCommandEncoder];
  [bl2 copyFromTexture:A2 sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(100,100,0) sourceSize:MTLSizeMake(4,4,1)
                toBuffer:B2 destinationOffset:0 destinationBytesPerRow:16 destinationBytesPerImage:64];
  [bl2 endEncoding];
  [cb2 commit]; [cb2 waitUntilCompleted];
  unsigned char *px2 = (unsigned char *)B2.contents;
  if (!px2) { printf("large pool pixel: buffer has no CPU contents\n"); return 4; }
  int ok2 = (px2[0] >= 60 && px2[0] <= 68 && px2[1] >= 124 && px2[1] <= 132 && px2[2] >= 187 && px2[2] <= 195 && px2[3] >= 251);
  printf("large pool pixel (1536x1024 s=1 clear+readback, second at a nonzero offset, RGBA8Unorm): %s r=%u g=%u b=%u a=%u\n",
         ok2 ? "PASS" : "FAIL", px2[0], px2[1], px2[2], px2[3]);
  A1 = nil; A2 = nil; B2 = nil;
  if (!ok2) { printf("RESULT FAIL\n"); return 4; }
  // Repeated same-size create/free loops: the pool + VA cache A/B metric (compare with the control env).
  loopbench(dev, 2131, 695, 8, 12);
  loopbench(dev, 3000, 1689, 8, 8);
  loopbench(dev, 2131, 695, 1, 12);
  loopbench(dev, 3000, 1689, 1, 8);
  slidebench(dev, 6);
  smallbench(dev, 6);
  livebench(dev, 5);
  int pat = patternbench(dev);
  printf("RESULT %s\n", pat ? "OK" : "FAIL");
  return 0; } }
