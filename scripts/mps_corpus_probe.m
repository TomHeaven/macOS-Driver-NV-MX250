// MPS / AIR corpus probe (normal Metal API only, no root).
// Runs a spread of Apple MetalPerformanceShaders kernels (image filters, histograms, reductions,
// resampling, matrix math, softmax, float16, MPSNDArray and MPSGraph matrix/FFT/convolution/pooling/
// reduction/softmax/activation ops) through the NVMTL device and verifies each result
// against a CPU reference or an analytic invariant. Every case prints one CASE line and the probe
// ends with RESULT OK when all cases pass. Used to find translator / pipeline gaps in MPS's
// precompiled AIR libraries (MPSImage.default.metallib, MPSMatrix.default.metallib,
// MPSGraph's MetalPerformanceShadersGraph framework libraries).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <MetalPerformanceShadersGraph/MetalPerformanceShadersGraph.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <math.h>
#include <time.h>

// macOS 15 MPSNDArray APIs: this build uses the macOS 14.4 SDK headers, so declare the two selectors here.
@interface MPSNDArrayDescriptor (NVMTLPackedRowsCompat)
@property (readwrite, nonatomic) BOOL preferPackedRows;
@end
@interface MPSNDArray (NVMTLUserBufferCompat)
- (instancetype)initWithBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset descriptor:(MPSNDArrayDescriptor *)descriptor;
@end

static int g_pass = 0, g_fail = 0;
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static void report(const char *name, int ok, const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    printf("CASE %s status=%s %s\n", name, ok ? "PASS" : "FAIL", buf);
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

static id<MTLTexture> mktex(id<MTLDevice> dev, MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [dev newTextureWithDescriptor:td];
}

static int run_unary(id<MTLCommandQueue> q, MPSUnaryImageKernel *k, id<MTLTexture> src, id<MTLTexture> dst, double *ms) {
    @autoreleasepool {
        double t0 = now_ms();
        id<MTLCommandBuffer> cb = [q commandBuffer];
        [k encodeToCommandBuffer:cb sourceTexture:src destinationTexture:dst];
        [cb commit];
        [cb waitUntilCompleted];
        double t1 = now_ms();
        if (ms) *ms = t1 - t0;
        if (cb.status != MTLCommandBufferStatusCompleted) {
            printf("  run_unary: status=%ld err=%s\n", (long)cb.status, cb.error ? cb.error.localizedDescription.UTF8String : "-");
            return 0;
        }
        return 1;
    }
}

// Deterministic byte pattern covering the full 0..255 range, different per channel.
static void fill_pattern_u8(unsigned char *p, int w, int h, int nch) {
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) for (int c = 0; c < nch; c++) {
        unsigned hsh = (unsigned)(x * 73 + y * 151 + c * 37 + 11);
        hsh ^= hsh >> 5; hsh *= 2654435761u; hsh ^= hsh >> 13;
        p[(y * w + x) * nch + c] = (unsigned char)(hsh & 255u);
    }
}
static void fill_const_u8(unsigned char *p, int w, int h, int nch, int v) {
    for (int i = 0; i < w * h * nch; i++) p[i] = (unsigned char)v;
}

static int clamp_i(int v, int lo, int hi) { return v < lo ? lo : v > hi ? hi : v; }

// CPU reference for an odd-sized per-channel convolution with clamp edges on u8 RGBA.
static void ref_conv_u8(const unsigned char *src, unsigned char *dst, int w, int h, int nch,
                        int kw, int kh, const float *wts, float bias) {
    int cx = kw / 2, cy = kh / 2;
    for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) for (int c = 0; c < nch; c++) {
        float acc = bias;
        for (int j = 0; j < kh; j++) for (int i = 0; i < kw; i++) {
            int sx = clamp_i(x + i - cx, 0, w - 1), sy = clamp_i(y + j - cy, 0, h - 1);
            acc += wts[j * kw + i] * src[(sy * w + sx) * nch + c];
        }
        int v = (int)lrintf(acc);
        dst[(y * w + x) * nch + c] = (unsigned char)clamp_i(v, 0, 255);
    }
}

static int cmp_u8(const unsigned char *a, const unsigned char *b, int n, int tol, int *maxd) {
    int bad = 0, md = 0;
    for (int i = 0; i < n; i++) {
        int d = abs((int)a[i] - (int)b[i]);
        if (d > md) md = d;
        if (d > tol) bad++;
    }
    if (maxd) *maxd = md;
    return bad;
}

static float half_to_float(uint16_t h) {
    uint32_t sign = (uint32_t)(h >> 15) << 31;
    uint32_t exp = (h >> 10) & 0x1f, man = h & 0x3ff;
    uint32_t f;
    if (exp == 0) {
        if (man == 0) f = sign;
        else {
            exp = 1;
            while ((man & 0x400) == 0) { man <<= 1; exp--; }
            man &= 0x3ff;
            f = sign | ((exp + 127 - 15) << 23) | (man << 13);
        }
    } else if (exp == 31) {
        f = sign | 0x7f800000u | (man << 13);
    } else {
        f = sign | ((exp + 127 - 15) << 23) | (man << 13);
    }
    float out;
    memcpy(&out, &f, 4);
    return out;
}
static uint16_t float_to_half(float x) {
    uint32_t f;
    memcpy(&f, &x, 4);
    uint32_t sign = (f >> 16) & 0x8000u;
    int exp = (int)((f >> 23) & 0xff) - 127 + 15;
    uint32_t man = f & 0x7fffffu;
    if (exp <= 0) {
        if (exp < -10) return (uint16_t)sign;
        man |= 0x800000u;
        return (uint16_t)(sign | (man >> (14 - exp)));
    }
    if (exp >= 31) return (uint16_t)(sign | 0x7c00u);
    uint32_t hm = man >> 13;
    if (man & 0x1000u) hm++;  // round half up
    if (hm == 0x400u) { hm = 0; exp++; if (exp >= 31) return (uint16_t)(sign | 0x7c00u); }
    return (uint16_t)(sign | ((uint32_t)exp << 10) | (hm & 0x3ffu));
}

#define W 48
#define H 32

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVMTL device\nRESULT FAIL\n"); return 2; }
        printf("device: %s\n", [[dev name] UTF8String]);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) { printf("no command queue\nRESULT FAIL\n"); return 2; }
        const int nch = 4, npix = W * H * nch;
        unsigned char *src8 = malloc(npix), *dst8 = malloc(npix), *ref8 = malloc(npix);
        fill_pattern_u8(src8, W, H, nch);

        id<MTLTexture> srcRGBA = mktex(dev, MTLPixelFormatRGBA8Unorm, W, H);
        id<MTLTexture> dstRGBA = mktex(dev, MTLPixelFormatRGBA8Unorm, W, H);
        if (!srcRGBA || !dstRGBA) { printf("texture alloc failed\nRESULT FAIL\n"); return 2; }
        [srcRGBA replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src8 bytesPerRow:W * nch];
        [dstRGBA replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src8 bytesPerRow:W * nch];

        // ---- 1. MPSImageGaussianBlur (sigma 1.5) ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageGaussianBlur *k = [[MPSImageGaussianBlur alloc] initWithDevice:dev sigma:1.5];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                // approximate gaussian 1D weights truncated at 3.7*sigma
                float w1[16]; int r = (int)ceilf(3.7f * 1.5f); if (r > 7) r = 7;
                float sum = 0; for (int i = -r; i <= r; i++) { w1[i + r] = expf(-(float)(i * i) / (2.0f * 1.5f * 1.5f)); sum += w1[i + r]; }
                for (int i = 0; i < 2 * r + 1; i++) w1[i] /= sum;
                float w2[15 * 15];
                for (int j = 0; j < 2 * r + 1; j++) for (int i = 0; i < 2 * r + 1; i++) w2[j * (2 * r + 1) + i] = w1[i] * w1[j];
                ref_conv_u8(src8, ref8, W, H, nch, 2 * r + 1, 2 * r + 1, w2, 0.0f);
                bad = cmp_u8(dst8, ref8, npix, 8, &md);
                ok = (bad * 20 <= npix);  // <=5% pixels off by more than 8 counts (approximate gaussian)
            }
            report("gaussian_blur", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 2. MPSImageBox 5x5 ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageBox *k = [[MPSImageBox alloc] initWithDevice:dev kernelWidth:5 kernelHeight:5];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                float wts[25]; for (int i = 0; i < 25; i++) wts[i] = 1.0f / 25.0f;
                ref_conv_u8(src8, ref8, W, H, nch, 5, 5, wts, 0.0f);
                bad = cmp_u8(dst8, ref8, npix, 3, &md);
                ok = (bad == 0);
            }
            report("box_5x5", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 3. MPSImageTent 5x5 ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageTent *k = [[MPSImageTent alloc] initWithDevice:dev kernelWidth:5 kernelHeight:5];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                const float t1[5] = {1, 2, 3, 2, 1};
                float wts[25]; for (int j = 0; j < 5; j++) for (int i = 0; i < 5; i++) wts[j * 5 + i] = t1[i] * t1[j] / 81.0f;
                ref_conv_u8(src8, ref8, W, H, nch, 5, 5, wts, 0.0f);
                bad = cmp_u8(dst8, ref8, npix, 3, &md);
                ok = (bad == 0);
            }
            report("tent_5x5", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 4. MPSImageConvolution 5x3 asymmetric weights ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            const float wts[15] = {
                0.02f, -0.05f, 0.10f, -0.03f, 0.04f,
                0.08f,  0.15f, 0.20f,  0.10f, 0.01f,
                -0.02f, 0.06f, 0.12f,  0.07f, -0.04f,
            };
            MPSImageConvolution *k = [[MPSImageConvolution alloc] initWithDevice:dev kernelWidth:5 kernelHeight:3 weights:wts];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                ref_conv_u8(src8, ref8, W, H, nch, 5, 3, wts, 0.0f);
                bad = cmp_u8(dst8, ref8, npix, 3, &md);
                ok = (bad == 0);
            }
            report("convolution_5x3", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 5. MPSImageSobel (per-channel RGBA -> RGBA) ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageSobel *k = [[MPSImageSobel alloc] initWithDevice:dev];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                // MPSImageSobel (matching texture formats) applies the Sobel operator to RGB per channel and writes
                // the raw gradient magnitude sqrt(gx^2+gy^2) clamped to the unorm range; alpha is set to 1.0 (255).
                int alpha_bad = 0;
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                    for (int c = 0; c < 3; c++) {
                        int gx = 0, gy = 0;
                        const int kx[9] = {-1, 0, 1, -2, 0, 2, -1, 0, 1};
                        const int ky[9] = {-1, -2, -1, 0, 0, 0, 1, 2, 1};
                        for (int j = 0; j < 3; j++) for (int i = 0; i < 3; i++) {
                            int sx = clamp_i(x + i - 1, 0, W - 1), sy = clamp_i(y + j - 1, 0, H - 1);
                            int px = src8[(sy * W + sx) * nch + c];
                            gx += kx[j * 3 + i] * px; gy += ky[j * 3 + i] * px;
                        }
                        int mag = (int)lrintf(sqrtf((float)gx * gx + (float)gy * gy));
                        ref8[(y * W + x) * nch + c] = (unsigned char)clamp_i(mag, 0, 255);
                    }
                    ref8[(y * W + x) * nch + 3] = 255;
                    if (dst8[(y * W + x) * nch + 3] != 255) alpha_bad++;
                }
                bad = cmp_u8(dst8, ref8, npix, 2, &md);
                printf("  sobel alpha_bad=%d\n", alpha_bad);
                ok = (bad == 0 && alpha_bad == 0);
            }
            report("sobel_rgba", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 6. MPSImageThresholdBinary / ToZero on R8Unorm single-channel ----
        {
            double ms1 = 0, ms2 = 0; int ok = 0; int md = -1, bad = -1;
            unsigned char *s1 = malloc(W * H), *d1 = malloc(W * H), *r1 = malloc(W * H);
            fill_pattern_u8(s1, W, H, 1);
            id<MTLTexture> ts = mktex(dev, MTLPixelFormatR8Unorm, W, H);
            id<MTLTexture> td = mktex(dev, MTLPixelFormatR8Unorm, W, H);
            if (ts && td) {
                [ts replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:s1 bytesPerRow:W];
                MPSImageThresholdBinary *k = [[MPSImageThresholdBinary alloc] initWithDevice:dev thresholdValue:0.5f maximumValue:1.0f linearGrayColorTransform:NULL];
                int ok1 = run_unary(q, k, ts, td, &ms1);
                if (ok1) {
                    [td getBytes:d1 bytesPerRow:W fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                    for (int i = 0; i < W * H; i++) r1[i] = s1[i] > 127 ? 255 : 0;
                    bad = cmp_u8(d1, r1, W * H, 0, &md);
                }
                MPSImageThresholdToZero *k2 = [[MPSImageThresholdToZero alloc] initWithDevice:dev thresholdValue:0.5f linearGrayColorTransform:NULL];
                int ok2 = run_unary(q, k2, ts, td, &ms2);
                int md2 = -1, bad2 = -1;
                if (ok1 && ok2) {
                    [td getBytes:d1 bytesPerRow:W fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                    for (int i = 0; i < W * H; i++) r1[i] = s1[i] > 127 ? s1[i] : 0;
                    bad2 = cmp_u8(d1, r1, W * H, 0, &md2);
                }
                ok = (ok1 && ok2 && bad == 0 && bad2 == 0);
                report("threshold_binary", ok, "binary_bad=%d tozero_bad=%d maxdiff=%d,%d ms=%.1f,%.1f", bad, bad2, md, md2, ms1, ms2);
            } else report("threshold_binary", 0, "texture alloc failed");
            free(s1); free(d1); free(r1);
        }

        // ---- 7. MPSImageAreaMax / AreaMin 3x3 ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageAreaMax *k = [[MPSImageAreaMax alloc] initWithDevice:dev kernelWidth:3 kernelHeight:3];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < nch; c++) {
                    int mx = 0;
                    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
                        int sx = clamp_i(x + i, 0, W - 1), sy = clamp_i(y + j, 0, H - 1);
                        int v = src8[(sy * W + sx) * nch + c]; if (v > mx) mx = v;
                    }
                    ref8[(y * W + x) * nch + c] = (unsigned char)mx;
                }
                bad = cmp_u8(dst8, ref8, npix, 0, &md);
                ok = (bad == 0);
            }
            report("area_max_3x3", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageAreaMin *k = [[MPSImageAreaMin alloc] initWithDevice:dev kernelWidth:3 kernelHeight:3];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < nch; c++) {
                    int mn = 255;
                    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
                        int sx = clamp_i(x + i, 0, W - 1), sy = clamp_i(y + j, 0, H - 1);
                        int v = src8[(sy * W + sx) * nch + c]; if (v < mn) mn = v;
                    }
                    ref8[(y * W + x) * nch + c] = (unsigned char)mn;
                }
                bad = cmp_u8(dst8, ref8, npix, 0, &md);
                ok = (bad == 0);
            }
            report("area_min_3x3", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 8. MPSImageMedian diameter 3 ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            MPSImageMedian *k = [[MPSImageMedian alloc] initWithDevice:dev kernelDiameter:3];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (run_unary(q, k, srcRGBA, dstRGBA, &ms)) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                // MPSImageMedian filters the colour channels with a per-channel median and passes alpha through.
                int alpha_bad = 0;
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                    for (int c = 0; c < 3; c++) {
                        int vals[9], n = 0;
                        for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
                            int sx = clamp_i(x + i, 0, W - 1), sy = clamp_i(y + j, 0, H - 1);
                            vals[n++] = src8[(sy * W + sx) * nch + c];
                        }
                        for (int a = 0; a < 9; a++) for (int b = a + 1; b < 9; b++) if (vals[b] < vals[a]) { int t = vals[a]; vals[a] = vals[b]; vals[b] = t; }
                        ref8[(y * W + x) * nch + c] = (unsigned char)vals[4];
                    }
                    ref8[(y * W + x) * nch + 3] = src8[(y * W + x) * nch + 3];
                    if (dst8[(y * W + x) * nch + 3] != ref8[(y * W + x) * nch + 3]) alpha_bad++;
                }
                bad = cmp_u8(dst8, ref8, npix, 0, &md);
                printf("  median alpha_bad=%d\n", alpha_bad);
                ok = (bad == 0 && alpha_bad == 0);
            }
            report("median_3x3", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 9. MPSImageDilate / Erode 3x3 flat probe ----
        {
            double ms1 = 0, ms2 = 0; int ok = 0; int md = -1, bad = -1, md2 = -1, bad2 = -1;
            const float vals[9] = {0, 0, 0, 0, 0, 0, 0, 0, 0};
            MPSImageDilate *kd = [[MPSImageDilate alloc] initWithDevice:dev kernelWidth:3 kernelHeight:3 values:vals];
            kd.edgeMode = MPSImageEdgeModeClamp;
            int ok1 = run_unary(q, kd, srcRGBA, dstRGBA, &ms1);
            if (ok1) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                // flat probe dilate = max (same as AreaMax)
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < nch; c++) {
                    int mx = 0;
                    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
                        int sx = clamp_i(x + i, 0, W - 1), sy = clamp_i(y + j, 0, H - 1);
                        int v = src8[(sy * W + sx) * nch + c]; if (v > mx) mx = v;
                    }
                    ref8[(y * W + x) * nch + c] = (unsigned char)mx;
                }
                bad = cmp_u8(dst8, ref8, npix, 2, &md);
            }
            MPSImageErode *ke = [[MPSImageErode alloc] initWithDevice:dev kernelWidth:3 kernelHeight:3 values:vals];
            ke.edgeMode = MPSImageEdgeModeClamp;
            int ok2 = run_unary(q, ke, srcRGBA, dstRGBA, &ms2);
            if (ok1 && ok2) {
                [dstRGBA getBytes:dst8 bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < nch; c++) {
                    int mn = 255;
                    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
                        int sx = clamp_i(x + i, 0, W - 1), sy = clamp_i(y + j, 0, H - 1);
                        int v = src8[(sy * W + sx) * nch + c]; if (v < mn) mn = v;
                    }
                    ref8[(y * W + x) * nch + c] = (unsigned char)mn;
                }
                bad2 = cmp_u8(dst8, ref8, npix, 2, &md2);
            }
            ok = (ok1 && ok2 && bad == 0 && bad2 == 0);
            report("dilate_erode_3x3", ok, "dilate_bad=%d erode_bad=%d maxdiff=%d,%d ms=%.1f,%.1f", bad, bad2, md, md2, ms1, ms2);
        }

        // ---- 10. MPSImageTranspose 48x32 -> 32x48 ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            id<MTLTexture> tdst = mktex(dev, MTLPixelFormatRGBA8Unorm, H, W);
            MPSImageTranspose *k = [[MPSImageTranspose alloc] initWithDevice:dev];
            if (tdst && run_unary(q, k, srcRGBA, tdst, &ms)) {
                unsigned char *out = malloc(npix);
                [tdst getBytes:out bytesPerRow:H * nch fromRegion:MTLRegionMake2D(0, 0, H, W) mipmapLevel:0];
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) for (int c = 0; c < nch; c++)
                    ref8[(x * H + y) * nch + c] = src8[(y * W + x) * nch + c];
                bad = cmp_u8(out, ref8, npix, 0, &md);
                ok = (bad == 0);
                free(out);
            }
            report("transpose", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 11. MPSImageBilinearScale 2x (48x32 -> 96x64) ----
        {
            double ms = 0; int ok = 0; int md = -1, bad = -1;
            const int DW = W * 2, DH = H * 2;
            id<MTLTexture> tdst = mktex(dev, MTLPixelFormatRGBA8Unorm, DW, DH);
            MPSImageBilinearScale *k = [[MPSImageBilinearScale alloc] initWithDevice:dev];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (tdst && run_unary(q, k, srcRGBA, tdst, &ms)) {
                unsigned char *out = malloc(DW * DH * nch);
                unsigned char *refs = malloc(DW * DH * nch);
                [tdst getBytes:out bytesPerRow:DW * nch fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
                // pixel-center bilinear mapping: src = (dst + 0.5) * srcSize/dstSize - 0.5
                for (int y = 0; y < DH; y++) for (int x = 0; x < DW; x++) for (int c = 0; c < nch; c++) {
                    float fx = (x + 0.5f) * (float)W / (float)DW - 0.5f;
                    float fy = (y + 0.5f) * (float)H / (float)DH - 0.5f;
                    int x0 = (int)floorf(fx), y0 = (int)floorf(fy);
                    float tx = fx - x0, ty = fy - y0;
                    int x1 = clamp_i(x0 + 1, 0, W - 1), y1 = clamp_i(y0 + 1, 0, H - 1);
                    x0 = clamp_i(x0, 0, W - 1); y0 = clamp_i(y0, 0, H - 1);
                    float v = (1 - tx) * (1 - ty) * src8[(y0 * W + x0) * nch + c] + tx * (1 - ty) * src8[(y0 * W + x1) * nch + c] +
                              (1 - tx) * ty * src8[(y1 * W + x0) * nch + c] + tx * ty * src8[(y1 * W + x1) * nch + c];
                    refs[(y * DW + x) * nch + c] = (unsigned char)clamp_i((int)lrintf(v), 0, 255);
                }
                bad = cmp_u8(out, refs, DW * DH * nch, 4, &md);
                ok = (bad * 20 <= DW * DH * nch);
                free(out); free(refs);
            }
            report("bilinear_scale_2x", ok, "maxdiff=%d bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 12. MPSImageLanczosScale 2x + 0.5x on constant image (preserved) and impulse (localized) ----
        {
            double ms = 0; int ok = 0; int md = 255; int const_ok = 0, imp_ok = 0;
            unsigned char *ci = malloc(npix); fill_const_u8(ci, W, H, nch, 100);
            [srcRGBA replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:ci bytesPerRow:W * nch];
            const int DW = W * 2, DH = H * 2;
            id<MTLTexture> tdst = mktex(dev, MTLPixelFormatRGBA8Unorm, DW, DH);
            MPSImageLanczosScale *k = [[MPSImageLanczosScale alloc] initWithDevice:dev];
            k.edgeMode = MPSImageEdgeModeClamp;
            if (tdst && run_unary(q, k, srcRGBA, tdst, &ms)) {
                unsigned char *out = malloc(DW * DH * nch);
                [tdst getBytes:out bytesPerRow:DW * nch fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
                md = 0;
                for (int i = 0; i < DW * DH * nch; i++) { int d = abs((int)out[i] - 100); if (d > md) md = d; }
                const_ok = (md <= 2);
                // downscale 0.5x
                id<MTLTexture> tdown = mktex(dev, MTLPixelFormatRGBA8Unorm, W / 2, H / 2);
                double ms2 = 0; int down_ok = 0;
                if (tdown && run_unary(q, k, tdst, tdown, &ms2)) {
                    unsigned char *od = malloc(W / 2 * H / 2 * nch);
                    [tdown getBytes:od bytesPerRow:(W / 2) * nch fromRegion:MTLRegionMake2D(0, 0, W / 2, H / 2) mipmapLevel:0];
                    int dmd = 0; for (int i = 0; i < W / 2 * H / 2 * nch; i++) { int d = abs((int)od[i] - 100); if (d > dmd) dmd = d; }
                    down_ok = (dmd <= 2);
                    printf("  lanczos down 0.5x maxdiff_const=%d ms=%.1f\n", dmd, ms2);
                    free(od);
                    free(out);
                    out = NULL;
                }
                // impulse: single bright pixel at center
                unsigned char *im = calloc(npix, 1);
                for (int c = 0; c < 3; c++) im[((H / 2) * W + W / 2) * nch + c] = 255;
                im[((H / 2) * W + W / 2) * nch + 3] = 255;
                [srcRGBA replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:im bytesPerRow:W * nch];
                double ms3 = 0;
                if (run_unary(q, k, srcRGBA, tdst, &ms3)) {
                    unsigned char *oi = malloc(DW * DH * nch);
                    [tdst getBytes:oi bytesPerRow:DW * nch fromRegion:MTLRegionMake2D(0, 0, DW, DH) mipmapLevel:0];
                    int peak = 0, peakx = -1, peaky = -1;
                    for (int y = 0; y < DH; y++) for (int x = 0; x < DW; x++) {
                        int v = oi[(y * DW + x) * nch];
                        if (v > peak) { peak = v; peakx = x; peaky = y; }
                    }
                    int far = 0;
                    for (int y = 0; y < DH; y++) for (int x = 0; x < DW; x++) {
                        int dx = abs(x - peakx), dy = abs(y - peaky);
                        if (dx > 8 || dy > 8) if (oi[(y * DW + x) * nch] > 2) far++;
                    }
                    imp_ok = (peak > 180 && far == 0 && peakx >= W - 2 && peakx <= W + 1 && peaky >= H - 2 && peaky <= H + 1);
                    printf("  lanczos impulse peak=%d at (%d,%d) far=%d ms=%.1f\n", peak, peakx, peaky, far, ms3);
                    free(oi);
                    if (out) free(out);
                    free(im);
                } else { if (out) free(out); free(im); }
                ok = const_ok && imp_ok && down_ok;
                report("lanczos_scale", ok, "const_maxdiff=%d const_ok=%d impulse_ok=%d ms=%.1f", md, const_ok, imp_ok, ms);
            } else report("lanczos_scale", 0, "encode failed");
            free(ci);
            // restore patterned source
            [srcRGBA replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src8 bytesPerRow:W * nch];
        }

        // ---- 13. MPSImageHistogram + Equalization (RGBA8, 256 bins, alpha included) ----
        {
            double ms = 0; int ok = 0; int hist_bad = -1, eq_ok = 0;
            MPSImageHistogramInfo info;
            memset(&info, 0, sizeof info);
            info.numberOfHistogramEntries = 256;
            info.histogramForAlpha = YES;
            info.minPixelValue = (vector_float4){0, 0, 0, 0};
            info.maxPixelValue = (vector_float4){1, 1, 1, 1};
            MPSImageHistogram *hk = [[MPSImageHistogram alloc] initWithDevice:dev histogramInfo:&info];
            size_t hbytes = [hk histogramSizeForSourceFormat:MTLPixelFormatRGBA8Unorm];
            id<MTLBuffer> hbuf = [dev newBufferWithLength:hbytes options:MTLResourceStorageModeShared];
            if (hbuf) {
                memset(hbuf.contents, 0xA5, hbytes);
                double t0 = now_ms();
                id<MTLCommandBuffer> cb = [q commandBuffer];
                [hk encodeToCommandBuffer:cb sourceTexture:srcRGBA histogram:hbuf histogramOffset:0];
                [cb commit]; [cb waitUntilCompleted];
                ms = now_ms() - t0;
                if (cb.status == MTLCommandBufferStatusCompleted) {
                    uint32_t *devh = (uint32_t *)hbuf.contents;
                    uint32_t refh[4][256]; memset(refh, 0, sizeof refh);
                    for (int i = 0; i < W * H; i++) for (int c = 0; c < 4; c++) refh[c][src8[i * 4 + c]]++;
                    hist_bad = 0;
                    for (int c = 0; c < 4; c++) for (int i = 0; i < 256; i++) if (devh[c * 256 + i] != refh[c][i]) hist_bad++;
                    // Equalization: transform from that histogram then apply to texture
                    MPSImageHistogramEqualization *eq = [[MPSImageHistogramEqualization alloc] initWithDevice:dev histogramInfo:&info];
                    id<MTLTexture> teq = mktex(dev, MTLPixelFormatRGBA8Unorm, W, H);
                    cb = [q commandBuffer];
                    [eq encodeTransformToCommandBuffer:cb sourceTexture:srcRGBA histogram:hbuf histogramOffset:0];
                    [cb commit]; [cb waitUntilCompleted];
                    if (cb.status == MTLCommandBufferStatusCompleted && teq) {
                        if (run_unary(q, eq, srcRGBA, teq, NULL)) {
                            unsigned char *out = malloc(npix);
                            [teq getBytes:out bytesPerRow:W * nch fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                            // Verify the result is a monotone per-channel function of the input value and has contrast.
                            int map_ok = 1, nonmono = 0, spread = 0;
                            for (int c = 0; c < nch; c++) {
                                int lut[256]; for (int i = 0; i < 256; i++) lut[i] = -1;
                                for (int i = 0; i < W * H; i++) {
                                    int sv = src8[i * nch + c], dv = out[i * nch + c];
                                    if (lut[sv] < 0) lut[sv] = dv; else if (lut[sv] != dv) map_ok = 0;
                                }
                                int last = -1;
                                for (int i = 0; i < 256; i++) if (lut[i] >= 0) { if (lut[i] < last) nonmono++; last = lut[i]; }
                                int mn = 255, mx = 0;
                                for (int i = 0; i < 256; i++) if (lut[i] >= 0) { if (lut[i] < mn) mn = lut[i]; if (lut[i] > mx) mx = lut[i]; }
                                if (mx - mn >= 32) spread++;
                            }
                            eq_ok = (map_ok && nonmono == 0 && spread == nch);
                            printf("  hist eq map_ok=%d nonmono=%d spread=%d/4\n", map_ok, nonmono, spread);
                            free(out);
                        }
                    }
                    ok = (hist_bad == 0 && eq_ok);
                }
                report("histogram", ok, "hist_bad=%d eq_ok=%d ms=%.1f", hist_bad, eq_ok, ms);
            } else report("histogram", 0, "histogram buffer alloc failed");
        }

        // ---- 14. MPSImageIntegral RGBA32Float ----
        {
            double ms = 0; int ok = 0; int bad = -1; float md = -1;
            const int FW = 24, FH = 16;
            id<MTLTexture> fs = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> fd = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            float *fi = malloc(FW * FH * 4 * 4), *fo = malloc(FW * FH * 4 * 4), *fr = malloc(FW * FH * 4 * 4);
            if (fs && fd) {
                for (int i = 0; i < FW * FH * 4; i++) fi[i] = (float)(((i * 37 + 5) % 29) - 14) * 0.125f;
                [fs replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:fi bytesPerRow:FW * 4 * 4];
                MPSImageIntegral *k = [[MPSImageIntegral alloc] initWithDevice:dev];
                if (run_unary(q, k, fs, fd, &ms)) {
                    [fd getBytes:fo bytesPerRow:FW * 4 * 4 fromRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0];
                    for (int y = 0; y < FH; y++) for (int x = 0; x < FW; x++) for (int c = 0; c < 4; c++) {
                        float s = 0;
                        for (int j = 0; j <= y; j++) for (int i = 0; i <= x; i++) s += fi[(j * FW + i) * 4 + c];
                        fr[(y * FW + x) * 4 + c] = s;
                    }
                    bad = 0; md = 0;
                    for (int i = 0; i < FW * FH * 4; i++) {
                        float d = fabsf(fo[i] - fr[i]); if (d > md) md = d;
                        if (d > 0.05f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("integral_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            free(fi); free(fo); free(fr);
        }

        // ---- 15. MPSImageAdd / MPSImageMultiply on RGBA32Float ----
        {
            double ms = 0; int ok = 0; int bad = -1; float md = -1;
            const int FW = 24, FH = 16;
            id<MTLTexture> ts = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> ts2 = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> td = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            float *a = malloc(FW * FH * 4 * 4), *b = malloc(FW * FH * 4 * 4), *o = malloc(FW * FH * 4 * 4);
            if (ts && ts2 && td) {
                for (int i = 0; i < FW * FH * 4; i++) { a[i] = (float)(((i * 11) % 17) - 8) * 0.25f; b[i] = (float)(((i * 7) % 13) - 6) * 0.25f; }
                [ts replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:a bytesPerRow:FW * 4 * 4];
                [ts2 replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:b bytesPerRow:FW * 4 * 4];
                MPSImageAdd *k = [[MPSImageAdd alloc] initWithDevice:dev];
                k.primaryScale = 2.0f; k.secondaryScale = 0.5f; k.bias = 0.25f;
                double t0 = now_ms();
                id<MTLCommandBuffer> cb = [q commandBuffer];
                [k encodeToCommandBuffer:cb primaryTexture:ts secondaryTexture:ts2 destinationTexture:td];
                [cb commit]; [cb waitUntilCompleted];
                ms = now_ms() - t0;
                if (cb.status == MTLCommandBufferStatusCompleted) {
                    [td getBytes:o bytesPerRow:FW * 4 * 4 fromRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0];
                    bad = 0; md = 0;
                    for (int i = 0; i < FW * FH * 4; i++) {
                        float want = 2.0f * a[i] + 0.5f * b[i] + 0.25f;
                        float d = fabsf(o[i] - want); if (d > md) md = d;
                        if (d > 1e-5f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("image_add_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            free(a); free(b); free(o);
        }

        // ---- 16. MPSImageStatisticsMeanAndVariance ----
        {
            double ms = 0; int ok = 0; int bad = -1; float md = -1;
            const int FW = 24, FH = 16;
            id<MTLTexture> fs = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> fd = mktex(dev, MTLPixelFormatRGBA32Float, 2, 1);
            float *fi = malloc(FW * FH * 4 * 4), *fo = malloc(2 * 4 * 4);
            if (fs && fd) {
                for (int i = 0; i < FW * FH * 4; i++) fi[i] = (float)((i * 13) % 23) * 0.25f;
                [fs replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:fi bytesPerRow:FW * 4 * 4];
                MPSImageStatisticsMeanAndVariance *k = [[MPSImageStatisticsMeanAndVariance alloc] initWithDevice:dev];
                if (run_unary(q, k, fs, fd, &ms)) {
                    [fd getBytes:fo bytesPerRow:2 * 4 * 4 fromRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0];
                    float mean[4] = {0}, var[4] = {0};
                    for (int y = 0; y < FH; y++) for (int x = 0; x < FW; x++) for (int c = 0; c < 4; c++) mean[c] += fi[(y * FW + x) * 4 + c];
                    for (int c = 0; c < 4; c++) mean[c] /= (FW * FH);
                    for (int y = 0; y < FH; y++) for (int x = 0; x < FW; x++) for (int c = 0; c < 4; c++) {
                        float d = fi[(y * FW + x) * 4 + c] - mean[c]; var[c] += d * d;
                    }
                    for (int c = 0; c < 4; c++) var[c] /= (FW * FH);
                    md = 0; bad = 0;
                    for (int c = 0; c < 4; c++) {
                        float dm = fabsf(fo[c] - mean[c]), dv = fabsf(fo[4 + c] - var[c]);
                        if (dm > md) md = dm; if (dv > md) md = dv;
                        if (dm > 0.01f || dv > 0.02f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("statistics_mean_variance", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            free(fi); free(fo);
        }

        // ---- 17. MPSImageReduceRowSum / ColumnSum (RGBA32Float 24x16) ----
        {
            const int FW = 24, FH = 16;
            float *fi = malloc(FW * FH * 4 * 4), *fo = malloc(FW * FH * 4 * 4);
            for (int i = 0; i < FW * FH * 4; i++) fi[i] = (float)(((i * 17 + 3) % 31) - 15) * 0.25f;
            id<MTLTexture> fs = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            [fs replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:fi bytesPerRow:FW * 4 * 4];
            // RowSum: one value per row (dest 1 x FH)
            {
                double ms = 0; int ok = 0, bad = -1; float md = -1;
                id<MTLTexture> fd = mktex(dev, MTLPixelFormatRGBA32Float, 1, FH);
                MPSImageReduceRowSum *k = [[MPSImageReduceRowSum alloc] initWithDevice:dev];
                if (fd && run_unary(q, k, fs, fd, &ms)) {
                    [fd getBytes:fo bytesPerRow:1 * 4 * 4 fromRegion:MTLRegionMake2D(0, 0, 1, FH) mipmapLevel:0];
                    md = 0; bad = 0;
                    for (int y = 0; y < FH; y++) for (int c = 0; c < 4; c++) {
                        float s = 0; for (int x = 0; x < FW; x++) s += fi[(y * FW + x) * 4 + c];
                        float d = fabsf(fo[y * 4 + c] - s); if (d > md) md = d; if (d > 0.05f) bad++;
                    }
                    ok = (bad == 0);
                }
                report("reduce_row_sum", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            }
            // ColumnSum: one value per column (dest FW x 1)
            {
                double ms = 0; int ok = 0, bad = -1; float md = -1;
                id<MTLTexture> fd = mktex(dev, MTLPixelFormatRGBA32Float, FW, 1);
                MPSImageReduceColumnSum *k = [[MPSImageReduceColumnSum alloc] initWithDevice:dev];
                if (fd && run_unary(q, k, fs, fd, &ms)) {
                    [fd getBytes:fo bytesPerRow:FW * 4 * 4 fromRegion:MTLRegionMake2D(0, 0, FW, 1) mipmapLevel:0];
                    md = 0; bad = 0;
                    for (int x = 0; x < FW; x++) for (int c = 0; c < 4; c++) {
                        float s = 0; for (int y = 0; y < FH; y++) s += fi[(y * FW + x) * 4 + c];
                        float d = fabsf(fo[x * 4 + c] - s); if (d > md) md = d; if (d > 0.05f) bad++;
                    }
                    ok = (bad == 0);
                }
                report("reduce_column_sum", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            }
            free(fi); free(fo);
        }

        // ---- 18. MPSMatrixMultiplication float32: NN and TN (transpose left) ----
        {
            const int M = 32, K = 24, N = 16;
            id<MTLBuffer> lb = [dev newBufferWithLength:M * K * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> rb = [dev newBufferWithLength:K * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> ob = [dev newBufferWithLength:M * N * 4 options:MTLResourceStorageModeShared];
            float *lm = (float *)lb.contents, *rm = (float *)rb.contents, *om = (float *)ob.contents;
            for (int i = 0; i < M * K; i++) lm[i] = (float)(((i * 13) % 17) - 8) * 0.25f;
            for (int i = 0; i < K * N; i++) rm[i] = (float)(((i * 7) % 13) - 6) * 0.25f;
            MPSMatrixDescriptor *ld = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:K rowBytes:K * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *rd = [MPSMatrixDescriptor matrixDescriptorWithRows:K columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *od = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrix *L = [[MPSMatrix alloc] initWithBuffer:lb descriptor:ld];
            MPSMatrix *R = [[MPSMatrix alloc] initWithBuffer:rb descriptor:rd];
            MPSMatrix *O = [[MPSMatrix alloc] initWithBuffer:ob descriptor:od];
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            MPSMatrixMultiplication *mm = [[MPSMatrixMultiplication alloc] initWithDevice:dev resultRows:M resultColumns:N interiorColumns:K];
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [mm encodeToCommandBuffer:cb leftMatrix:L rightMatrix:R resultMatrix:O];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                md = 0; bad = 0;
                for (int i = 0; i < M; i++) for (int j = 0; j < N; j++) {
                    float s = 0; for (int k = 0; k < K; k++) s += lm[i * K + k] * rm[k * N + j];
                    float d = fabsf(s - om[i * N + j]); if (d > md) md = d; if (d > 1e-4f) bad++;
                }
                ok = (bad == 0);
            }
            report("matmul_f32_nn", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            // TN: left stored K x M (transposed), result = left^T * right (M x N)
            {
                float *lm0 = malloc(M * K * 4);
                memcpy(lm0, lm, M * K * 4);
                float *lt = malloc(K * M * 4);
                for (int r = 0; r < M; r++) for (int k = 0; k < K; k++) lt[k * M + r] = lm0[r * K + k];
                memcpy(lb.contents, lt, K * M * 4);
                free(lt);
                MPSMatrixDescriptor *ltd = [MPSMatrixDescriptor matrixDescriptorWithRows:K columns:M rowBytes:M * 4 dataType:MPSDataTypeFloat32];
                MPSMatrix *LT = [[MPSMatrix alloc] initWithBuffer:lb descriptor:ltd];
                MPSMatrixMultiplication *mmt = [[MPSMatrixMultiplication alloc] initWithDevice:dev transposeLeft:YES transposeRight:NO
                                                                                   resultRows:M resultColumns:N interiorColumns:K alpha:1.0 beta:0.0];
                double ms2 = 0; int ok2 = 0, bad2 = -1; float md2 = -1;
                t0 = now_ms();
                cb = [q commandBuffer];
                memset(ob.contents, 0, M * N * 4);
                [mmt encodeToCommandBuffer:cb leftMatrix:LT rightMatrix:R resultMatrix:O];
                [cb commit]; [cb waitUntilCompleted];
                ms2 = now_ms() - t0;
                if (cb.status == MTLCommandBufferStatusCompleted) {
                    md2 = 0; bad2 = 0;
                    for (int i = 0; i < M; i++) for (int j = 0; j < N; j++) {
                        float s = 0; for (int k = 0; k < K; k++) s += lm0[i * K + k] * rm[k * N + j];
                        float d = fabsf(s - om[i * N + j]); if (d > md2) md2 = d; if (d > 1e-4f) bad2++;
                    }
                    ok2 = (bad2 == 0);
                }
                report("matmul_f32_tn", ok2, "maxdiff=%g bad=%d ms=%.1f", md2, bad2, ms2);
                free(lm0);
            }
        }

        // ---- 19. MPSMatrixMultiplication float16 ----
        {
            const int M = 32, K = 24, N = 16;
            id<MTLBuffer> lb = [dev newBufferWithLength:M * K * 2 options:MTLResourceStorageModeShared];
            id<MTLBuffer> rb = [dev newBufferWithLength:K * N * 2 options:MTLResourceStorageModeShared];
            id<MTLBuffer> ob = [dev newBufferWithLength:M * N * 2 options:MTLResourceStorageModeShared];
            uint16_t *lm = (uint16_t *)lb.contents, *rm = (uint16_t *)rb.contents, *om = (uint16_t *)ob.contents;
            for (int i = 0; i < M * K; i++) lm[i] = float_to_half((float)(((i * 13) % 17) - 8) * 0.25f);
            for (int i = 0; i < K * N; i++) rm[i] = float_to_half((float)(((i * 7) % 13) - 6) * 0.25f);
            MPSMatrixDescriptor *ld = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:K rowBytes:K * 2 dataType:MPSDataTypeFloat16];
            MPSMatrixDescriptor *rd = [MPSMatrixDescriptor matrixDescriptorWithRows:K columns:N rowBytes:N * 2 dataType:MPSDataTypeFloat16];
            MPSMatrixDescriptor *od = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:N rowBytes:N * 2 dataType:MPSDataTypeFloat16];
            MPSMatrix *L = [[MPSMatrix alloc] initWithBuffer:lb descriptor:ld];
            MPSMatrix *R = [[MPSMatrix alloc] initWithBuffer:rb descriptor:rd];
            MPSMatrix *O = [[MPSMatrix alloc] initWithBuffer:ob descriptor:od];
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            MPSMatrixMultiplication *mm = [[MPSMatrixMultiplication alloc] initWithDevice:dev resultRows:M resultColumns:N interiorColumns:K];
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [mm encodeToCommandBuffer:cb leftMatrix:L rightMatrix:R resultMatrix:O];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                md = 0; bad = 0;
                for (int i = 0; i < M; i++) for (int j = 0; j < N; j++) {
                    float s = 0;
                    for (int k = 0; k < K; k++) s += half_to_float(lm[i * K + k]) * half_to_float(rm[k * N + j]);
                    float got = half_to_float(om[i * N + j]);
                    float d = fabsf(s - got); if (d > md) md = d; if (d > 0.05f) bad++;
                }
                ok = (bad == 0);
            }
            report("matmul_f16_nn", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 20. MPSMatrixVectorMultiplication float32 ----
        {
            const int R = 32, C = 24;
            id<MTLBuffer> ab = [dev newBufferWithLength:R * C * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> xb = [dev newBufferWithLength:C * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> yb = [dev newBufferWithLength:R * 4 options:MTLResourceStorageModeShared];
            float *A = (float *)ab.contents, *X = (float *)xb.contents, *Y = (float *)yb.contents;
            for (int i = 0; i < R * C; i++) A[i] = (float)(((i * 19 + 7) % 23) - 11) * 0.25f;
            for (int i = 0; i < C; i++) X[i] = (float)(((i * 5 + 1) % 13) - 6) * 0.5f;
            MPSMatrixDescriptor *ad = [MPSMatrixDescriptor matrixDescriptorWithRows:R columns:C rowBytes:C * 4 dataType:MPSDataTypeFloat32];
            MPSVectorDescriptor *xd = [MPSVectorDescriptor vectorDescriptorWithLength:C dataType:MPSDataTypeFloat32];
            MPSVectorDescriptor *yd = [MPSVectorDescriptor vectorDescriptorWithLength:R dataType:MPSDataTypeFloat32];
            MPSMatrix *MA = [[MPSMatrix alloc] initWithBuffer:ab descriptor:ad];
            MPSVector *vx = [[MPSVector alloc] initWithBuffer:xb descriptor:xd];
            MPSVector *vy = [[MPSVector alloc] initWithBuffer:yb descriptor:yd];
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            MPSMatrixVectorMultiplication *mv = [[MPSMatrixVectorMultiplication alloc] initWithDevice:dev rows:R columns:C];
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [mv encodeToCommandBuffer:cb inputMatrix:MA inputVector:vx resultVector:vy];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                md = 0; bad = 0;
                for (int r = 0; r < R; r++) {
                    float s = 0; for (int c = 0; c < C; c++) s += A[r * C + c] * X[c];
                    float d = fabsf(s - Y[r]); if (d > md) md = d; if (d > 1e-4f) bad++;
                }
                ok = (bad == 0);
            }
            report("matrix_vector_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 21. MPSMatrixSoftMax / LogSoftMax float32 ----
        {
            const int R = 16, C = 32;
            id<MTLBuffer> ib = [dev newBufferWithLength:R * C * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> ob = [dev newBufferWithLength:R * C * 4 options:MTLResourceStorageModeShared];
            float *in = (float *)ib.contents, *out = (float *)ob.contents;
            for (int i = 0; i < R * C; i++) in[i] = (float)(((i * 11 + 3) % 19) - 9) * 0.5f;
            MPSMatrixDescriptor *idsc = [MPSMatrixDescriptor matrixDescriptorWithRows:R columns:C rowBytes:C * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *odsc = [MPSMatrixDescriptor matrixDescriptorWithRows:R columns:C rowBytes:C * 4 dataType:MPSDataTypeFloat32];
            MPSMatrix *MI = [[MPSMatrix alloc] initWithBuffer:ib descriptor:idsc];
            MPSMatrix *MO = [[MPSMatrix alloc] initWithBuffer:ob descriptor:odsc];
            {
                double ms = 0; int ok = 0, bad = -1; float md = -1;
                MPSMatrixSoftMax *sm = [[MPSMatrixSoftMax alloc] initWithDevice:dev];
                sm.sourceRows = R; sm.sourceColumns = C;
                double t0 = now_ms();
                id<MTLCommandBuffer> cb = [q commandBuffer];
                [sm encodeToCommandBuffer:cb inputMatrix:MI resultMatrix:MO];
                [cb commit]; [cb waitUntilCompleted];
                ms = now_ms() - t0;
                if (cb.status == MTLCommandBufferStatusCompleted) {
                    md = 0; bad = 0;
                    for (int r = 0; r < R; r++) {
                        float mx = -1e30f; for (int c = 0; c < C; c++) if (in[r * C + c] > mx) mx = in[r * C + c];
                        float s = 0; for (int c = 0; c < C; c++) s += expf(in[r * C + c] - mx);
                        for (int c = 0; c < C; c++) {
                            float want = expf(in[r * C + c] - mx) / s;
                            float d = fabsf(want - out[r * C + c]); if (d > md) md = d; if (d > 1e-4f) bad++;
                        }
                    }
                    ok = (bad == 0);
                }
                report("matrix_softmax_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            }
            {
                double ms = 0; int ok = 0, bad = -1; float md = -1;
                MPSMatrixLogSoftMax *sm = [[MPSMatrixLogSoftMax alloc] initWithDevice:dev];
                sm.sourceRows = R; sm.sourceColumns = C;
                double t0 = now_ms();
                id<MTLCommandBuffer> cb = [q commandBuffer];
                [sm encodeToCommandBuffer:cb inputMatrix:MI resultMatrix:MO];
                [cb commit]; [cb waitUntilCompleted];
                ms = now_ms() - t0;
                if (cb.status == MTLCommandBufferStatusCompleted) {
                    md = 0; bad = 0;
                    for (int r = 0; r < R; r++) {
                        float mx = -1e30f; for (int c = 0; c < C; c++) if (in[r * C + c] > mx) mx = in[r * C + c];
                        float s = 0; for (int c = 0; c < C; c++) s += expf(in[r * C + c] - mx);
                        for (int c = 0; c < C; c++) {
                            float want = in[r * C + c] - mx - logf(s);
                            float d = fabsf(want - out[r * C + c]); if (d > md) md = d; if (d > 1e-4f) bad++;
                        }
                    }
                    ok = (bad == 0);
                }
                report("matrix_log_softmax_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            }
        }

        // ---- 22. MPSImageLaplacian RGBA32Float (3x3 [0 1 0; 1 -4 1; 0 1 0] + bias, clamp edges) ----
        {
            const int FW = 24, FH = 16;
            id<MTLTexture> fs = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> fd = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            float *fi = malloc(FW * FH * 16), *fo = malloc(FW * FH * 16);
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            if (fs && fd && fi && fo) {
                for (int i = 0; i < FW * FH * 4; i++) fi[i] = (float)(((i * 37 + 5) % 29) - 14) * 0.125f;
                [fs replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:fi bytesPerRow:FW * 16];
                MPSImageLaplacian *k = [[MPSImageLaplacian alloc] initWithDevice:dev];
                k.edgeMode = MPSImageEdgeModeClamp;
                k.bias = 0.5f;
                if (run_unary(q, k, fs, fd, &ms)) {
                    [fd getBytes:fo bytesPerRow:FW * 16 fromRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0];
                    md = 0; bad = 0;
                    for (int y = 0; y < FH; y++) for (int x = 0; x < FW; x++) for (int c = 0; c < 4; c++) {
                        int xm = x > 0 ? x - 1 : 0, xp = x < FW - 1 ? x + 1 : FW - 1;
                        int ym = y > 0 ? y - 1 : 0, yp = y < FH - 1 ? y + 1 : FH - 1;
                        float v = fi[(ym * FW + x) * 4 + c] + fi[(yp * FW + x) * 4 + c] + fi[(y * FW + xm) * 4 + c]
                                  + fi[(y * FW + xp) * 4 + c] - 4.0f * fi[(y * FW + x) * 4 + c] + 0.5f;
                        float d = fabsf(fo[(y * FW + x) * 4 + c] - v); if (d > md) md = d; if (d > 1e-3f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("image_laplacian_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            free(fi); free(fo);
        }

        // ---- 23. MPSImageStatisticsMinAndMax RGBA32Float (min at pixel (0,0), max at (1,0)) ----
        {
            const int FW = 24, FH = 16;
            id<MTLTexture> fs = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> sd = mktex(dev, MTLPixelFormatRGBA32Float, 2, 1);
            float *fi = malloc(FW * FH * 16);
            double ms = 0; int ok = 0, bad = -1;
            if (fs && sd && fi) {
                for (int i = 0; i < FW * FH * 4; i++) fi[i] = (float)(((i * 37 + 5) % 29) - 14) * 0.125f;
                [fs replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:fi bytesPerRow:FW * 16];
                MPSImageStatisticsMinAndMax *k = [[MPSImageStatisticsMinAndMax alloc] initWithDevice:dev];
                if (run_unary(q, k, fs, sd, &ms)) {
                    float o[8]; [sd getBytes:o bytesPerRow:2 * 16 fromRegion:MTLRegionMake2D(0, 0, 2, 1) mipmapLevel:0];
                    float mn[4], mx[4];
                    for (int c = 0; c < 4; c++) { mn[c] = fi[c]; mx[c] = fi[c]; }
                    for (int i = 0; i < FW * FH; i++) for (int c = 0; c < 4; c++) {
                        float v = fi[i * 4 + c]; if (v < mn[c]) mn[c] = v; if (v > mx[c]) mx[c] = v;
                    }
                    bad = 0;
                    for (int c = 0; c < 4; c++) {
                        if (fabsf(o[c] - mn[c]) > 1e-5f) bad++;
                        if (fabsf(o[4 + c] - mx[c]) > 1e-5f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("image_stats_minmax_f32", ok, "bad=%d ms=%.1f", bad, ms);
            free(fi);
        }

        // ---- 24. MPSImageReduceRowMax / ColumnMax / RowMin RGBA32Float ----
        {
            const int FW = 24, FH = 16;
            id<MTLTexture> fs = mktex(dev, MTLPixelFormatRGBA32Float, FW, FH);
            id<MTLTexture> rm = mktex(dev, MTLPixelFormatRGBA32Float, 1, FH);
            id<MTLTexture> cm = mktex(dev, MTLPixelFormatRGBA32Float, FW, 1);
            float *fi = malloc(FW * FH * 16), *fo = malloc(FW * FH * 16);
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            if (fs && rm && cm && fi && fo) {
                for (int i = 0; i < FW * FH * 4; i++) fi[i] = (float)(((i * 37 + 5) % 29) - 14) * 0.125f;
                [fs replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:fi bytesPerRow:FW * 16];
                md = 0; bad = 0; int all = 1;
                MPSImageReduceRowMax *k0 = [[MPSImageReduceRowMax alloc] initWithDevice:dev];
                MPSImageReduceColumnMax *k1 = [[MPSImageReduceColumnMax alloc] initWithDevice:dev];
                MPSImageReduceRowMin *k2 = [[MPSImageReduceRowMin alloc] initWithDevice:dev];
                if (run_unary(q, k0, fs, rm, &ms)) {
                    [rm getBytes:fo bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 1, FH) mipmapLevel:0];
                    for (int y = 0; y < FH; y++) for (int c = 0; c < 4; c++) {
                        float m = fi[(y * FW) * 4 + c]; for (int x = 1; x < FW; x++) { float v = fi[(y * FW + x) * 4 + c]; if (v > m) m = v; }
                        float d = fabsf(fo[y * 4 + c] - m); if (d > md) md = d; if (d > 1e-5f) bad++;
                    }
                } else all = 0;
                if (run_unary(q, k1, fs, cm, &ms)) {
                    [cm getBytes:fo bytesPerRow:FW * 16 fromRegion:MTLRegionMake2D(0, 0, FW, 1) mipmapLevel:0];
                    for (int x = 0; x < FW; x++) for (int c = 0; c < 4; c++) {
                        float m = fi[x * 4 + c]; for (int y = 1; y < FH; y++) { float v = fi[(y * FW + x) * 4 + c]; if (v > m) m = v; }
                        float d = fabsf(fo[x * 4 + c] - m); if (d > md) md = d; if (d > 1e-5f) bad++;
                    }
                } else all = 0;
                if (run_unary(q, k2, fs, rm, &ms)) {
                    [rm getBytes:fo bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 1, FH) mipmapLevel:0];
                    for (int y = 0; y < FH; y++) for (int c = 0; c < 4; c++) {
                        float m = fi[(y * FW) * 4 + c]; for (int x = 1; x < FW; x++) { float v = fi[(y * FW + x) * 4 + c]; if (v < m) m = v; }
                        float d = fabsf(fo[y * 4 + c] - m); if (d > md) md = d; if (d > 1e-5f) bad++;
                    }
                } else all = 0;
                ok = all && bad == 0;
            }
            report("image_reduce_ext_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
            free(fi); free(fo);
        }

        // ---- 25. MPSImageConversion RGBA16Unorm -> RGBA8Unorm (no colour space conversion) ----
        {
            const int CW = 16, CH = 8;
            id<MTLTexture> s16 = mktex(dev, MTLPixelFormatRGBA16Unorm, CW, CH);
            id<MTLTexture> d8 = mktex(dev, MTLPixelFormatRGBA8Unorm, CW, CH);
            uint16_t *h16 = malloc(CW * CH * 8); unsigned char *h8 = malloc(CW * CH * 4);
            double ms = 0; int ok = 0, bad = -1;
            if (s16 && d8 && h16 && h8) {
                for (int i = 0; i < CW * CH * 4; i++) h16[i] = (uint16_t)((i * 4099 + 123) & 65535);
                [s16 replaceRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0 withBytes:h16 bytesPerRow:CW * 8];
                MPSImageConversion *k = [[MPSImageConversion alloc] initWithDevice:dev srcAlpha:MPSAlphaTypeNonPremultiplied
                                                                          destAlpha:MPSAlphaTypeNonPremultiplied
                                                                    backgroundColor:NULL conversionInfo:NULL];
                if (run_unary(q, k, s16, d8, &ms)) {
                    [d8 getBytes:h8 bytesPerRow:CW * 4 fromRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0];
                    bad = 0;
                    for (int i = 0; i < CW * CH * 4; i++) {
                        int want = (int)lrintf(h16[i] * 255.0f / 65535.0f);
                        if (abs((int)h8[i] - want) > 1) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("image_conversion_f16_to_u8", ok, "bad=%d ms=%.1f", bad, ms);
            free(h16); free(h8);
        }

        // ---- 26. MPSMatrixFullyConnected float32: y = x * W + b ----
        {
            const int M = 4, K = 8, N = 5;
            id<MTLBuffer> xb = [dev newBufferWithLength:M * K * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> wb = [dev newBufferWithLength:K * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> bb = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> ob = [dev newBufferWithLength:M * N * 4 options:MTLResourceStorageModeShared];
            float *x = (float *)xb.contents, *w = (float *)wb.contents, *b = (float *)bb.contents, *o = (float *)ob.contents;
            for (int i = 0; i < M * K; i++) x[i] = (float)(((i * 7) % 11) - 5) * 0.25f;
            for (int i = 0; i < K * N; i++) w[i] = (float)(((i * 5) % 9) - 4) * 0.25f;
            for (int i = 0; i < N; i++) b[i] = (float)(i - 2) * 0.125f;
            MPSMatrixDescriptor *xd = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:K rowBytes:K * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *wd = [MPSMatrixDescriptor matrixDescriptorWithRows:K columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *od = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSVectorDescriptor *bd = [MPSVectorDescriptor vectorDescriptorWithLength:N dataType:MPSDataTypeFloat32];
            MPSMatrix *X = [[MPSMatrix alloc] initWithBuffer:xb descriptor:xd];
            MPSMatrix *Wm = [[MPSMatrix alloc] initWithBuffer:wb descriptor:wd];
            MPSMatrix *O = [[MPSMatrix alloc] initWithBuffer:ob descriptor:od];
            MPSVector *B = [[MPSVector alloc] initWithBuffer:bb descriptor:bd];
            MPSMatrixFullyConnected *fc = [[MPSMatrixFullyConnected alloc] initWithDevice:dev];
            fc.sourceNumberOfFeatureVectors = M; fc.sourceInputFeatureChannels = K; fc.sourceOutputFeatureChannels = N;
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [fc encodeToCommandBuffer:cb inputMatrix:X weightMatrix:Wm biasVector:B resultMatrix:O];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                md = 0; bad = 0;
                for (int i = 0; i < M; i++) for (int j = 0; j < N; j++) {
                    float s = b[j]; for (int k = 0; k < K; k++) s += x[i * K + k] * w[k * N + j];
                    float d = fabsf(s - o[i * N + j]); if (d > md) md = d; if (d > 1e-4f) bad++;
                }
                ok = (bad == 0);
            }
            report("matrix_fc_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 27. MPSMatrixNeuron float32: y = ReLU(alpha * x + bias) ----
        {
            const int M = 6, N = 16;
            id<MTLBuffer> xb = [dev newBufferWithLength:M * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> bb = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> ob = [dev newBufferWithLength:M * N * 4 options:MTLResourceStorageModeShared];
            float *x = (float *)xb.contents, *b = (float *)bb.contents, *o = (float *)ob.contents;
            for (int i = 0; i < M * N; i++) x[i] = (float)(((i * 13) % 21) - 10) * 0.25f;
            for (int i = 0; i < N; i++) b[i] = (float)(((i * 3) % 7) - 3) * 0.125f;
            MPSMatrixDescriptor *xd = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *od = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSVectorDescriptor *bd = [MPSVectorDescriptor vectorDescriptorWithLength:N dataType:MPSDataTypeFloat32];
            MPSMatrix *X = [[MPSMatrix alloc] initWithBuffer:xb descriptor:xd];
            MPSMatrix *O = [[MPSMatrix alloc] initWithBuffer:ob descriptor:od];
            MPSVector *B = [[MPSVector alloc] initWithBuffer:bb descriptor:bd];
            MPSMatrixNeuron *ne = [[MPSMatrixNeuron alloc] initWithDevice:dev];
            ne.sourceNumberOfFeatureVectors = M; ne.sourceInputFeatureChannels = N; ne.alpha = 2.0;
            [ne setNeuronType:MPSCNNNeuronTypeReLU parameterA:0.0f parameterB:0.0f parameterC:0.0f];
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [ne encodeToCommandBuffer:cb inputMatrix:X biasVector:B resultMatrix:O];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                md = 0; bad = 0;
                for (int i = 0; i < M * N; i++) {
                    float v = 2.0f * x[i] + b[i % N]; if (v < 0) v = 0;
                    float d = fabsf(v - o[i]); if (d > md) md = d; if (d > 1e-4f) bad++;
                }
                ok = (bad == 0);
            }
            report("matrix_neuron_relu_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 28. MPSMatrixSolveTriangular float32: L X = alpha * B ----
        {
            const int N = 6, NRHS = 3;
            float L[36], Xwant[18], B[18];
            memset(L, 0, sizeof L);
            for (int i = 0; i < N; i++) for (int j = 0; j <= i; j++)
                L[i * N + j] = (i == j) ? (2.0f + i * 0.25f) : (float)(((i * 3 + j) % 5) - 2) * 0.25f;
            for (int j = 0; j < NRHS; j++) for (int i = 0; i < N; i++) Xwant[j * N + i] = (float)(((i + j * 2) % 5) - 2) * 0.5f;
            for (int i = 0; i < N; i++) for (int j = 0; j < NRHS; j++) {
                float s = 0; for (int k = 0; k <= i; k++) s += L[i * N + k] * Xwant[j * N + k];
                B[i * NRHS + j] = 2.0f * s;
            }
            id<MTLBuffer> lb = [dev newBufferWithLength:N * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> bb = [dev newBufferWithLength:N * NRHS * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> ob = [dev newBufferWithLength:N * NRHS * 4 options:MTLResourceStorageModeShared];
            memcpy(lb.contents, L, sizeof L); memcpy(bb.contents, B, N * NRHS * 4);
            MPSMatrixDescriptor *ld = [MPSMatrixDescriptor matrixDescriptorWithRows:N columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *bdsc = [MPSMatrixDescriptor matrixDescriptorWithRows:N columns:NRHS rowBytes:NRHS * 4 dataType:MPSDataTypeFloat32];
            MPSMatrix *ML = [[MPSMatrix alloc] initWithBuffer:lb descriptor:ld];
            MPSMatrix *MB = [[MPSMatrix alloc] initWithBuffer:bb descriptor:bdsc];
            MPSMatrix *MO = [[MPSMatrix alloc] initWithBuffer:ob descriptor:bdsc];
            MPSMatrixSolveTriangular *st = [[MPSMatrixSolveTriangular alloc] initWithDevice:dev right:NO upper:NO transpose:NO unit:NO order:N numberOfRightHandSides:NRHS alpha:0.5];
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [st encodeToCommandBuffer:cb sourceMatrix:ML rightHandSideMatrix:MB solutionMatrix:MO];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                float *o = (float *)ob.contents; md = 0; bad = 0;
                for (int i = 0; i < N; i++) for (int j = 0; j < NRHS; j++) {
                    float want = Xwant[j * N + i];
                    float d = fabsf(want - o[i * NRHS + j]); if (d > md) md = d; if (d > 1e-3f) bad++;
                }
                ok = (bad == 0);
            }
            report("matrix_solve_triangular_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 29. MPSMatrixDecompositionLU + MPSMatrixSolveLU float32 (pivot index sub-buffers at +4) ----
        {
            const int N = 8, NRHS = 2;
            float A[64], Xwant[16], B[16];
            for (int i = 0; i < N; i++) for (int j = 0; j < N; j++)
                A[i * N + j] = (i == j) ? 4.0f + i * 0.5f : (float)(((i * 7 + j * 3) % 5) - 2) * 0.25f;
            for (int j = 0; j < NRHS; j++) for (int i = 0; i < N; i++) Xwant[j * N + i] = (float)(((i + j * 3) % 7) - 3) * 0.5f;
            for (int i = 0; i < N; i++) for (int j = 0; j < NRHS; j++) {
                float s = 0; for (int k = 0; k < N; k++) s += A[i * N + k] * Xwant[j * N + k];
                B[i * NRHS + j] = s;
            }
            id<MTLBuffer> ab = [dev newBufferWithLength:N * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> rb = [dev newBufferWithLength:N * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> pb = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> sb = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> bbuf = [dev newBufferWithLength:N * NRHS * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> obuf = [dev newBufferWithLength:N * NRHS * 4 options:MTLResourceStorageModeShared];
            memcpy(ab.contents, A, sizeof A); memcpy(bbuf.contents, B, N * NRHS * 4);
            memset(sb.contents, 0xff, 4);
            MPSMatrixDescriptor *ad = [MPSMatrixDescriptor matrixDescriptorWithRows:N columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *pd = [MPSMatrixDescriptor matrixDescriptorWithRows:1 columns:N rowBytes:N * 4 dataType:MPSDataTypeUInt32];
            MPSMatrixDescriptor *bdsc = [MPSMatrixDescriptor matrixDescriptorWithRows:N columns:NRHS rowBytes:NRHS * 4 dataType:MPSDataTypeFloat32];
            MPSMatrix *MA = [[MPSMatrix alloc] initWithBuffer:ab descriptor:ad];
            MPSMatrix *MR = [[MPSMatrix alloc] initWithBuffer:rb descriptor:ad];
            MPSMatrix *MP = [[MPSMatrix alloc] initWithBuffer:pb descriptor:pd];
            MPSMatrix *MB = [[MPSMatrix alloc] initWithBuffer:bbuf descriptor:bdsc];
            MPSMatrix *MO = [[MPSMatrix alloc] initWithBuffer:obuf descriptor:bdsc];
            MPSMatrixDecompositionLU *lu = [[MPSMatrixDecompositionLU alloc] initWithDevice:dev rows:N columns:N];
            MPSMatrixSolveLU *slv = [[MPSMatrixSolveLU alloc] initWithDevice:dev transpose:NO order:N numberOfRightHandSides:NRHS];
            double ms = 0; int ok = 0; int stat = -1; float md = -1; int bad = -1;
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [lu encodeToCommandBuffer:cb sourceMatrix:MA resultMatrix:MR pivotIndices:MP status:sb];
            [slv encodeToCommandBuffer:cb sourceMatrix:MR rightHandSideMatrix:MB pivotIndices:MP solutionMatrix:MO];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                stat = *(int *)sb.contents;
                float *o = (float *)obuf.contents; md = 0; bad = 0;
                for (int i = 0; i < N; i++) for (int j = 0; j < NRHS; j++) {
                    float want = Xwant[j * N + i];
                    float d = fabsf(want - o[i * NRHS + j]); if (d > md) md = d; if (d > 1e-3f) bad++;
                }
                ok = (stat == 0 && bad == 0);
            }
            report("matrix_lu_solve_f32", ok, "status=%d maxdiff=%g bad=%d ms=%.1f", stat, md, bad, ms);
        }

        // ---- 30. MPSMatrixDecompositionCholesky + MPSMatrixSolveCholesky float32 ----
        {
            const int N = 6, NRHS = 2;
            float A[36], L[36], Xwant[12], B[12];
            memset(L, 0, sizeof L);
            for (int i = 0; i < N; i++) for (int j = 0; j <= i; j++) L[i * N + j] = (float)(((i * 5 + j * 3 + 1) % 7) - 3) * 0.25f;
            for (int i = 0; i < N; i++) L[i * N + i] = 1.5f + i * 0.5f;
            for (int i = 0; i < N; i++) for (int j = 0; j < N; j++) {
                float s = 0; for (int k = 0; k < N; k++) s += L[i * N + k] * L[j * N + k];
                A[i * N + j] = s;
            }
            for (int j = 0; j < NRHS; j++) for (int i = 0; i < N; i++) Xwant[j * N + i] = (float)(((i + j * 2) % 5) - 2) * 0.5f;
            for (int i = 0; i < N; i++) for (int j = 0; j < NRHS; j++) {
                float s = 0; for (int k = 0; k < N; k++) s += A[i * N + k] * Xwant[j * N + k];
                B[i * NRHS + j] = s;
            }
            id<MTLBuffer> ab = [dev newBufferWithLength:N * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> rb = [dev newBufferWithLength:N * N * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> sb = [dev newBufferWithLength:4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> bbuf = [dev newBufferWithLength:N * NRHS * 4 options:MTLResourceStorageModeShared];
            id<MTLBuffer> obuf = [dev newBufferWithLength:N * NRHS * 4 options:MTLResourceStorageModeShared];
            memcpy(ab.contents, A, sizeof A); memcpy(bbuf.contents, B, N * NRHS * 4);
            memset(sb.contents, 0xff, 4);
            MPSMatrixDescriptor *ad = [MPSMatrixDescriptor matrixDescriptorWithRows:N columns:N rowBytes:N * 4 dataType:MPSDataTypeFloat32];
            MPSMatrixDescriptor *bdsc = [MPSMatrixDescriptor matrixDescriptorWithRows:N columns:NRHS rowBytes:NRHS * 4 dataType:MPSDataTypeFloat32];
            MPSMatrix *MA = [[MPSMatrix alloc] initWithBuffer:ab descriptor:ad];
            MPSMatrix *MR = [[MPSMatrix alloc] initWithBuffer:rb descriptor:ad];
            MPSMatrix *MB = [[MPSMatrix alloc] initWithBuffer:bbuf descriptor:bdsc];
            MPSMatrix *MO = [[MPSMatrix alloc] initWithBuffer:obuf descriptor:bdsc];
            MPSMatrixDecompositionCholesky *ch = [[MPSMatrixDecompositionCholesky alloc] initWithDevice:dev lower:YES order:N];
            MPSMatrixSolveCholesky *slv = [[MPSMatrixSolveCholesky alloc] initWithDevice:dev upper:NO order:N numberOfRightHandSides:NRHS];
            double ms = 0; int ok = 0; int stat = -1; float md = -1; int bad = -1;
            double t0 = now_ms();
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [ch encodeToCommandBuffer:cb sourceMatrix:MA resultMatrix:MR status:sb];
            [slv encodeToCommandBuffer:cb sourceMatrix:MR rightHandSideMatrix:MB solutionMatrix:MO];
            [cb commit]; [cb waitUntilCompleted];
            ms = now_ms() - t0;
            if (cb.status == MTLCommandBufferStatusCompleted) {
                stat = *(int *)sb.contents;
                float *o = (float *)obuf.contents; md = 0; bad = 0;
                for (int i = 0; i < N; i++) for (int j = 0; j < NRHS; j++) {
                    float want = Xwant[j * N + i];
                    float d = fabsf(want - o[i * NRHS + j]); if (d > md) md = d; if (d > 1e-3f) bad++;
                }
                ok = (stat == 0 && bad == 0);
            }
            report("matrix_cholesky_solve_f32", ok, "status=%d maxdiff=%g bad=%d ms=%.1f", stat, md, bad, ms);
        }

        // ---- 31. MPSNDArrayMatrixMultiplication float32 (shape slowest->fastest, caller MTLBuffers) ----
        // The arrays are backed by caller-owned Shared MTLBuffers (MPSNDArray initWithBuffer:offset:descriptor:,
        // macOS 15) with packed rows, so the result is read straight from the MTLBuffer. The default internal
        // MPSNDArray storage on this device copies through copyNDArrayData, whose translated kernel is separate.
        {
            const int M = 8, K = 6, N = 5;
            float a[M * K], b[K * N], c[M * N];
            for (int i = 0; i < M * K; i++) a[i] = (float)(((i * 7) % 13) - 6) * 0.25f;
            for (int i = 0; i < K * N; i++) b[i] = (float)(((i * 5) % 11) - 5) * 0.25f;
            memset(c, 0, sizeof c);
            // MPSNDArray requires at least 256 bytes of backing storage.
            unsigned char ba[1024] = {0}, bb[1024] = {0}, bc[1024] = {0};
            memcpy(ba, a, sizeof a); memcpy(bb, b, sizeof b);
            id<MTLBuffer> bufA = [dev newBufferWithBytes:ba length:sizeof ba options:MTLResourceStorageModeShared];
            id<MTLBuffer> bufB = [dev newBufferWithBytes:bb length:sizeof bb options:MTLResourceStorageModeShared];
            id<MTLBuffer> bufC = [dev newBufferWithBytes:bc length:sizeof bc options:MTLResourceStorageModeShared];
            MPSNDArrayDescriptor *adA = [MPSNDArrayDescriptor descriptorWithDataType:MPSDataTypeFloat32 shape:@[@(M), @(K)]];
            MPSNDArrayDescriptor *adB = [MPSNDArrayDescriptor descriptorWithDataType:MPSDataTypeFloat32 shape:@[@(K), @(N)]];
            MPSNDArrayDescriptor *adC = [MPSNDArrayDescriptor descriptorWithDataType:MPSDataTypeFloat32 shape:@[@(M), @(N)]];
            adA.preferPackedRows = YES; adB.preferPackedRows = YES; adC.preferPackedRows = YES;
            MPSNDArray *A = [[MPSNDArray alloc] initWithBuffer:bufA offset:0 descriptor:adA];
            MPSNDArray *B = [[MPSNDArray alloc] initWithBuffer:bufB offset:0 descriptor:adB];
            MPSNDArray *C = [[MPSNDArray alloc] initWithBuffer:bufC offset:0 descriptor:adC];
            MPSNDArrayMatrixMultiplication *mm = [[MPSNDArrayMatrixMultiplication alloc] initWithDevice:dev sourceCount:2];
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            double t0 = now_ms();
            if (A && B && C && bufA && bufB && bufC) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                [mm encodeToCommandBuffer:cb sourceArrays:@[A, B] destinationArray:C];
                [cb commit]; [cb waitUntilCompleted];
                ms = now_ms() - t0;
                if (cb.status == MTLCommandBufferStatusCompleted) {
                    memcpy(c, bufC.contents, sizeof c);
                    md = 0; bad = 0;
                    for (int i = 0; i < M; i++) for (int j = 0; j < N; j++) {
                        float s = 0; for (int k = 0; k < K; k++) s += a[i * K + k] * b[k * N + j];
                        float d = fabsf(c[i * N + j] - s); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("ndarray_matmul_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 32. MPSGraph matrix multiplication float32 (graph compile + MPSNDArray matmul kernel) ----
        // MPSGraph is Apple's newer graph API over the same MPS kernels; the graph is run on an explicit command
        // queue (runWithMTLCommandQueue:...) and the result is read from its MPSNDArray.
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                const int M = 8, K = 6, N = 5;
                float a[M * K], b[K * N];
                for (int i = 0; i < M * K; i++) a[i] = (float)(((i * 7) % 13) - 6) * 0.25f;
                for (int i = 0; i < K * N; i++) b[i] = (float)(((i * 5) % 11) - 5) * 0.25f;
                MPSGraph *g = [[MPSGraph alloc] init];
                NSArray<NSNumber *> *sa = @[@(M), @(K)], *sb = @[@(K), @(N)];
                MPSGraphTensor *ta = [g placeholderWithShape:sa dataType:MPSDataTypeFloat32 name:@"a"];
                MPSGraphTensor *tb = [g placeholderWithShape:sb dataType:MPSDataTypeFloat32 name:@"b"];
                MPSGraphTensor *tc = [g matrixMultiplicationWithPrimaryTensor:ta secondaryTensor:tb name:@"mm"];
                id<MTLBuffer> ba = [dev newBufferWithBytes:a length:sizeof a options:MTLResourceStorageModeShared];
                id<MTLBuffer> bb = [dev newBufferWithBytes:b length:sizeof b options:MTLResourceStorageModeShared];
                MPSGraphTensorData *gda = [[MPSGraphTensorData alloc] initWithMTLBuffer:ba shape:sa dataType:MPSDataTypeFloat32];
                MPSGraphTensorData *gdb = [[MPSGraphTensorData alloc] initWithMTLBuffer:bb shape:sb dataType:MPSDataTypeFloat32];
                double t0 = now_ms();
                NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *res = [g runWithMTLCommandQueue:q feeds:@{ta: gda, tb: gdb} targetTensors:@[tc] targetOperations:nil];
                ms = now_ms() - t0;
                MPSGraphTensorData *rd = res[tc];
                if (g && rd) {
                    float c[M * N]; memset(c, 0, sizeof c);
                    [rd.mpsndarray readBytes:c strideBytes:NULL];
                    md = 0; bad = 0;
                    for (int i = 0; i < M; i++) for (int j = 0; j < N; j++) {
                        float s = 0; for (int k = 0; k < K; k++) s += a[i * K + k] * b[k * N + j];
                        float d = fabsf(c[i * N + j] - s); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("mpsgraph_matmul_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 33. MPSGraph fast Fourier transform float32 (real input, len 16, axis 0) ----
        // Exercises MPSGraph's MPSNDArrayFFT template (ndArrayFFTRadix16, linked visible functions and the
        // array_ref<void> buffer table). The complex result is stored as interleaved (re, im) float pairs.
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                if (@available(macOS 14.0, *)) {
                    const int L = 16;
                    float sig[L], re_ref[L], im_ref[L];
                    for (int n = 0; n < L; n++) sig[n] = sinf(2.0f * (float)M_PI * 3.0f * n / L) + 0.5f * cosf(2.0f * (float)M_PI * 7.0f * n / L);
                    for (int k = 0; k < L; k++) {
                        double sr = 0, si = 0;
                        for (int n = 0; n < L; n++) { double ang = -2.0 * M_PI * (double)k * n / L; sr += sig[n] * cos(ang); si += sig[n] * sin(ang); }
                        re_ref[k] = (float)sr; im_ref[k] = (float)si;
                    }
                    MPSGraph *g = [[MPSGraph alloc] init];
                    NSArray<NSNumber *> *sfft = @[@(L)];
                    MPSGraphTensor *tf = [g placeholderWithShape:sfft dataType:MPSDataTypeFloat32 name:@"sig"];
                    MPSGraphFFTDescriptor *fd = [MPSGraphFFTDescriptor descriptor];
                    fd.scalingMode = MPSGraphFFTScalingModeNone;
                    MPSGraphTensor *tfout = [g fastFourierTransformWithTensor:tf axes:@[@(0)] descriptor:fd name:@"fft"];
                    id<MTLBuffer> bsig = [dev newBufferWithBytes:sig length:sizeof sig options:MTLResourceStorageModeShared];
                    MPSGraphTensorData *gd = [[MPSGraphTensorData alloc] initWithMTLBuffer:bsig shape:sfft dataType:MPSDataTypeFloat32];
                    double t0 = now_ms();
                    NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *rr = [g runWithMTLCommandQueue:q feeds:@{tf: gd} targetTensors:@[tfout] targetOperations:nil];
                    ms = now_ms() - t0;
                    MPSGraphTensorData *ro = rr[tfout];
                    if (g && tfout && ro) {
                        float fout[2 * L]; memset(fout, 0, sizeof fout);
                        [ro.mpsndarray readBytes:fout strideBytes:NULL];
                        md = 0; bad = 0;
                        for (int k = 0; k < L; k++) {
                            float d1 = fabsf(fout[2 * k] - re_ref[k]), d2 = fabsf(fout[2 * k + 1] - im_ref[k]);
                            if (d1 > md) md = d1; if (d2 > md) md = d2;
                            if (d1 > 1e-3f || d2 > 1e-3f) bad++;
                        }
                        ok = (bad == 0);
                    }
                }
            }
            report("mpsgraph_fft_f32", ok, "bad=%d maxdiff=%g ms=%.1f", bad, md, ms);
        }

        // ---- 34. MPSGraph 2D convolution float32 (NHWC source, HWIO weights) ----
        // Exercises ndArrayConvolution2D plus the plugin's nvconv candidate probe on the first convolution of a
        // process (on a device without cooperative matrix the tensor-core candidates must be skipped cleanly).
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                const int N = 1, Hh = 4, Ww = 5, Cc = 2, Kk = 3, COo = 2;
                const int OH = Hh - Kk + 1, OW = Ww - Kk + 1;
                float in[N * Hh * Ww * Cc], wt[Kk * Kk * Cc * COo], ref[OH * OW * COo];
                for (int i = 0; i < N * Hh * Ww * Cc; i++) in[i] = (float)(((i * 5) % 9) - 4) * 0.5f;
                for (int i = 0; i < Kk * Kk * Cc * COo; i++) wt[i] = (float)(((i * 7) % 5) - 2) * 0.5f;
                for (int oh = 0; oh < OH; oh++) for (int ow = 0; ow < OW; ow++) for (int co = 0; co < COo; co++) {
                    float s = 0;
                    for (int kh = 0; kh < Kk; kh++) for (int kw = 0; kw < Kk; kw++) for (int ci = 0; ci < Cc; ci++)
                        s += in[((oh + kh) * Ww + (ow + kw)) * Cc + ci] * wt[((kh * Kk + kw) * Cc + ci) * COo + co];
                    ref[(oh * OW + ow) * COo + co] = s;
                }
                MPSGraph *g = [[MPSGraph alloc] init];
                NSArray<NSNumber *> *sin = @[@(N), @(Hh), @(Ww), @(Cc)], *sw = @[@(Kk), @(Kk), @(Cc), @(COo)];
                MPSGraphTensor *tin = [g placeholderWithShape:sin dataType:MPSDataTypeFloat32 name:@"in"];
                MPSGraphTensor *tw = [g placeholderWithShape:sw dataType:MPSDataTypeFloat32 name:@"w"];
                MPSGraphConvolution2DOpDescriptor *cd = [MPSGraphConvolution2DOpDescriptor
                    descriptorWithStrideInX:1 strideInY:1 dilationRateInX:1 dilationRateInY:1 groups:1
                    paddingLeft:0 paddingRight:0 paddingTop:0 paddingBottom:0 paddingStyle:MPSGraphPaddingStyleExplicit
                    dataLayout:MPSGraphTensorNamedDataLayoutNHWC weightsLayout:MPSGraphTensorNamedDataLayoutHWIO];
                MPSGraphTensor *tout = [g convolution2DWithSourceTensor:tin weightsTensor:tw descriptor:cd name:@"conv"];
                id<MTLBuffer> bi = [dev newBufferWithBytes:in length:sizeof in options:MTLResourceStorageModeShared];
                id<MTLBuffer> bw = [dev newBufferWithBytes:wt length:sizeof wt options:MTLResourceStorageModeShared];
                MPSGraphTensorData *gdi = [[MPSGraphTensorData alloc] initWithMTLBuffer:bi shape:sin dataType:MPSDataTypeFloat32];
                MPSGraphTensorData *gdw = [[MPSGraphTensorData alloc] initWithMTLBuffer:bw shape:sw dataType:MPSDataTypeFloat32];
                double t0 = now_ms();
                NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *rr = [g runWithMTLCommandQueue:q feeds:@{tin: gdi, tw: gdw} targetTensors:@[tout] targetOperations:nil];
                ms = now_ms() - t0;
                MPSGraphTensorData *ro = rr[tout];
                if (g && tout && ro) {
                    float out[OH * OW * COo]; memset(out, 0, sizeof out);
                    [ro.mpsndarray readBytes:out strideBytes:NULL];
                    md = 0; bad = 0;
                    for (int i = 0; i < OH * OW * COo; i++) {
                        float d = fabsf(out[i] - ref[i]); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("mpsgraph_conv2d_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 35. MPSGraph 2D max pooling float32 (NHWC, 2x2 stride 2) ----
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                const int N = 1, Hh = 4, Ww = 4, Cc = 2;
                float in[N * Hh * Ww * Cc], ref[(Hh / 2) * (Ww / 2) * Cc];
                for (int i = 0; i < N * Hh * Ww * Cc; i++) in[i] = (float)(((i * 11) % 23) - 11) * 0.25f;
                for (int oh = 0; oh < Hh / 2; oh++) for (int ow = 0; ow < Ww / 2; ow++) for (int c = 0; c < Cc; c++) {
                    float m = -1e30f;
                    for (int kh = 0; kh < 2; kh++) for (int kw = 0; kw < 2; kw++) {
                        float v = in[((oh * 2 + kh) * Ww + (ow * 2 + kw)) * Cc + c]; if (v > m) m = v;
                    }
                    ref[(oh * (Ww / 2) + ow) * Cc + c] = m;
                }
                MPSGraph *g = [[MPSGraph alloc] init];
                NSArray<NSNumber *> *sin = @[@(N), @(Hh), @(Ww), @(Cc)];
                MPSGraphTensor *tin = [g placeholderWithShape:sin dataType:MPSDataTypeFloat32 name:@"in"];
                MPSGraphPooling2DOpDescriptor *pd = [MPSGraphPooling2DOpDescriptor
                    descriptorWithKernelWidth:2 kernelHeight:2 strideInX:2 strideInY:2 dilationRateInX:1 dilationRateInY:1
                    paddingLeft:0 paddingRight:0 paddingTop:0 paddingBottom:0 paddingStyle:MPSGraphPaddingStyleExplicit
                    dataLayout:MPSGraphTensorNamedDataLayoutNHWC];
                MPSGraphTensor *tout = [g maxPooling2DWithSourceTensor:tin descriptor:pd name:@"mp"];
                id<MTLBuffer> bi = [dev newBufferWithBytes:in length:sizeof in options:MTLResourceStorageModeShared];
                MPSGraphTensorData *gdi = [[MPSGraphTensorData alloc] initWithMTLBuffer:bi shape:sin dataType:MPSDataTypeFloat32];
                double t0 = now_ms();
                NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *rr = [g runWithMTLCommandQueue:q feeds:@{tin: gdi} targetTensors:@[tout] targetOperations:nil];
                ms = now_ms() - t0;
                MPSGraphTensorData *ro = rr[tout];
                if (g && tout && ro) {
                    float out[(Hh / 2) * (Ww / 2) * Cc]; memset(out, 0, sizeof out);
                    [ro.mpsndarray readBytes:out strideBytes:NULL];
                    md = 0; bad = 0;
                    for (int i = 0; i < (Hh / 2) * (Ww / 2) * Cc; i++) {
                        float d = fabsf(out[i] - ref[i]); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("mpsgraph_maxpool_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 36. MPSGraph reduction sum float32 (axis 1 of 4x5 -> 4) ----
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                const int R = 4, Cc = 5;
                float in[R * Cc], ref[R];
                for (int i = 0; i < R * Cc; i++) in[i] = (float)(((i * 3) % 11) - 5) * 0.5f;
                for (int r = 0; r < R; r++) { float s = 0; for (int c = 0; c < Cc; c++) s += in[r * Cc + c]; ref[r] = s; }
                MPSGraph *g = [[MPSGraph alloc] init];
                NSArray<NSNumber *> *sin = @[@(R), @(Cc)];
                MPSGraphTensor *tin = [g placeholderWithShape:sin dataType:MPSDataTypeFloat32 name:@"in"];
                MPSGraphTensor *tout = [g reductionSumWithTensor:tin axis:1 name:@"rs"];
                id<MTLBuffer> bi = [dev newBufferWithBytes:in length:sizeof in options:MTLResourceStorageModeShared];
                MPSGraphTensorData *gdi = [[MPSGraphTensorData alloc] initWithMTLBuffer:bi shape:sin dataType:MPSDataTypeFloat32];
                double t0 = now_ms();
                NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *rr = [g runWithMTLCommandQueue:q feeds:@{tin: gdi} targetTensors:@[tout] targetOperations:nil];
                ms = now_ms() - t0;
                MPSGraphTensorData *ro = rr[tout];
                if (g && tout && ro) {
                    float out[64]; memset(out, 0, sizeof out);
                    [ro.mpsndarray readBytes:out strideBytes:NULL];
                    NSUInteger cnt = 1; for (NSNumber *x in ro.shape) cnt *= x.unsignedIntegerValue;
                    md = 0; bad = 0;
                    if (cnt != R) bad = 1;
                    else for (int r = 0; r < R; r++) {
                        float d = fabsf(out[r] - ref[r]); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("mpsgraph_reduce_sum_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 37. MPSGraph softmax float32 (axis 1 of 3x6) ----
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                const int R = 3, Cc = 6;
                float in[R * Cc], ref[R * Cc];
                for (int i = 0; i < R * Cc; i++) in[i] = (float)(((i * 7) % 13) - 6) * 0.25f;
                for (int r = 0; r < R; r++) {
                    float m = -1e30f; for (int c = 0; c < Cc; c++) if (in[r * Cc + c] > m) m = in[r * Cc + c];
                    double s = 0; for (int c = 0; c < Cc; c++) s += exp(in[r * Cc + c] - m);
                    for (int c = 0; c < Cc; c++) ref[r * Cc + c] = (float)(exp(in[r * Cc + c] - m) / s);
                }
                MPSGraph *g = [[MPSGraph alloc] init];
                NSArray<NSNumber *> *sin = @[@(R), @(Cc)];
                MPSGraphTensor *tin = [g placeholderWithShape:sin dataType:MPSDataTypeFloat32 name:@"in"];
                MPSGraphTensor *tout = [g softMaxWithTensor:tin axis:1 name:@"sm"];
                id<MTLBuffer> bi = [dev newBufferWithBytes:in length:sizeof in options:MTLResourceStorageModeShared];
                MPSGraphTensorData *gdi = [[MPSGraphTensorData alloc] initWithMTLBuffer:bi shape:sin dataType:MPSDataTypeFloat32];
                double t0 = now_ms();
                NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *rr = [g runWithMTLCommandQueue:q feeds:@{tin: gdi} targetTensors:@[tout] targetOperations:nil];
                ms = now_ms() - t0;
                MPSGraphTensorData *ro = rr[tout];
                if (g && tout && ro) {
                    float out[R * Cc]; memset(out, 0, sizeof out);
                    [ro.mpsndarray readBytes:out strideBytes:NULL];
                    md = 0; bad = 0;
                    for (int i = 0; i < R * Cc; i++) {
                        float d = fabsf(out[i] - ref[i]); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("mpsgraph_softmax_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        // ---- 38. MPSGraph ReLU + transpose float32 (3x4 -> relu -> transpose -> 4x3) ----
        {
            double ms = 0; int ok = 0, bad = -1; float md = -1;
            @autoreleasepool {
                const int R = 3, Cc = 4;
                float in[R * Cc], ref[R * Cc];
                for (int i = 0; i < R * Cc; i++) {
                    in[i] = (float)(((i * 5) % 9) - 4) * 0.5f;
                    ref[i] = in[i] > 0 ? in[i] : 0;
                }
                MPSGraph *g = [[MPSGraph alloc] init];
                NSArray<NSNumber *> *sin = @[@(R), @(Cc)];
                MPSGraphTensor *tin = [g placeholderWithShape:sin dataType:MPSDataTypeFloat32 name:@"in"];
                MPSGraphTensor *tr = [g reLUWithTensor:tin name:@"relu"];
                MPSGraphTensor *tt = [g transposeTensor:tr dimension:0 withDimension:1 name:@"tr"];
                id<MTLBuffer> bi = [dev newBufferWithBytes:in length:sizeof in options:MTLResourceStorageModeShared];
                MPSGraphTensorData *gdi = [[MPSGraphTensorData alloc] initWithMTLBuffer:bi shape:sin dataType:MPSDataTypeFloat32];
                double t0 = now_ms();
                NSDictionary<MPSGraphTensor *, MPSGraphTensorData *> *rr = [g runWithMTLCommandQueue:q feeds:@{tin: gdi} targetTensors:@[tt] targetOperations:nil];
                ms = now_ms() - t0;
                MPSGraphTensorData *ro = rr[tt];
                if (g && tt && ro) {
                    float out[R * Cc]; memset(out, 0, sizeof out);
                    [ro.mpsndarray readBytes:out strideBytes:NULL];
                    md = 0; bad = 0;
                    for (int r = 0; r < R; r++) for (int c = 0; c < Cc; c++) {
                        float d = fabsf(out[c * R + r] - ref[r * Cc + c]); if (d > md) md = d; if (d > 1e-4f) bad++;
                    }
                    ok = (bad == 0);
                }
            }
            report("mpsgraph_relu_transpose_f32", ok, "maxdiff=%g bad=%d ms=%.1f", md, bad, ms);
        }

        printf("SUMMARY pass=%d fail=%d\n", g_pass, g_fail);
        printf("RESULT %s\n", g_fail == 0 ? "OK" : "FAIL");
        return g_fail == 0 ? 0 : 3;
    }
}
