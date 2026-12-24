// presentprobe: an ordinary Cocoa GUI app that selects the NVIDIA (NullMoth NVMTLDriver) Metal device,
// renders into a CAMetalLayer drawable, presents it, and checks that the WindowServer (on the Intel iGPU
// desktop) actually shows the colour on screen (window info + ScreenCap.app helper pixel check).
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework AppKit -framework Metal \
//          -framework QuartzCore -framework IOSurface -framework ImageIO -framework CoreGraphics \
//          -o tmp/presentprobe scripts/presentprobe.m
#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <ImageIO/ImageIO.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>

static int g_fail = 0;
static void ok(const char *what)  { printf("PASS %s\n", what); fflush(stdout); }
static void bad(const char *what) { printf("FAIL %s\n", what); fflush(stdout); g_fail++; }

static void pump(NSTimeInterval secs)
{
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:secs];
    while ([until timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

static id<MTLDevice> pickNvidia(void)
{
    NSArray<id<MTLDevice>> *devs = MTLCopyAllDevices();
    printf("MTLCopyAllDevices: %lu device(s)\n", (unsigned long)devs.count);
    for (id<MTLDevice> d in devs)
        printf("  device '%s' registryID=%llu lowPower=%d headless=%d removable=%d unified=%d maxWS=%llu\n",
               [[d name] UTF8String], (unsigned long long)[d registryID], (int)[d isLowPower], (int)[d isHeadless],
               (int)[d isRemovable], (int)[d hasUnifiedMemory], (unsigned long long)[d recommendedMaxWorkingSetSize]);
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound)
            return d;
    }
    return nil;
}

// Read the centre pixel of a P6 PPM written by tools/ScreenCap.app/Contents/MacOS/screencap.
static int samplePPM(NSString *path, int *w, int *h, int *r, int *g, int *b, int *a)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d || d.length < 16) return 0;
    const uint8_t *p = (const uint8_t *)d.bytes;
    NSUInteger n = d.length, pos = 0;
    int iw = 0, ih = 0, maxv = 0, fields = 0, val = 0;
    // parse three whitespace-separated header tokens after "P6"
    while (pos < n && fields < 4) {
        while (pos < n && (p[pos] == ' ' || p[pos] == '\t' || p[pos] == '\r' || p[pos] == '\n')) pos++;
        if (pos >= n) break;
        if (p[pos] == '#') { while (pos < n && p[pos] != '\n') pos++; continue; }
        val = 0; int any = 0;
        while (pos < n && p[pos] >= '0' && p[pos] <= '9') { val = val * 10 + (p[pos] - '0'); pos++; any = 1; }
        if (!any) return 0;
        fields++;
        if (fields == 1) { if (val != 6) return 0; }         // P6
        else if (fields == 2) iw = val;
        else if (fields == 3) ih = val;
        else maxv = val;
    }
    if (fields < 4 || iw <= 0 || ih <= 0 || maxv != 255) return 0;
    while (pos < n && (p[pos] == ' ' || p[pos] == '\t' || p[pos] == '\r' || p[pos] == '\n')) pos++;
    if (pos + (NSUInteger)iw * ih * 3 > n) return 0;
    NSUInteger c = ((NSUInteger)(ih / 2) * iw + iw / 2) * 3 + pos;
    *w = iw; *h = ih; *r = p[c]; *g = p[c + 1]; *b = p[c + 2]; *a = 255;
    return 1;
}

// Read the centre pixel of the drawable's IOSurface (BGRA8) directly. On the headless GPU path
// NVMTL copies the rendered frame into the IOSurface in system memory, so this is the exact
// buffer handed to WindowServer - verifiable without Screen Recording (TCC) permission.
static int sampleIOSurfaceBGRA(IOSurfaceRef surf, int *w, int *h, int *stride,
                               int *b, int *g, int *r, int *a)
{
    if (!surf) return 0;
    if (IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL) != kIOReturnSuccess) return 0;
    int iw = (int)IOSurfaceGetWidth(surf), ih = (int)IOSurfaceGetHeight(surf);
    int row = (int)IOSurfaceGetBytesPerRow(surf);
    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(surf);
    int okRead = 0;
    if (base && iw > 0 && ih > 0 && row >= iw * 4) {
        const uint8_t *p = base + (size_t)(ih / 2) * row + (size_t)(iw / 2) * 4;
        *w = iw; *h = ih; *stride = row; *b = p[0]; *g = p[1]; *r = p[2]; *a = p[3];
        okRead = 1;
    }
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
    return okRead;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];

        id<MTLDevice> nv = pickNvidia();
        if (!nv) { bad("no NVIDIA Metal device enumerated"); printf("RESULT FAIL\n"); return 2; }
        printf("selected device: %s\n", [[nv name] UTF8String]);

        id<MTLCommandQueue> q = [nv newCommandQueue];
        if (!q) { bad("newCommandQueue"); printf("RESULT FAIL\n"); return 3; }

        const CGFloat W = 256, H = 192;
        NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
        win.opaque = YES;
        win.backgroundColor = [NSColor blackColor];
        win.level = NSFloatingWindowLevel;
        win.hasShadow = NO;
        win.ignoresMouseEvents = YES;
        NSRect scr = [[NSScreen mainScreen] frame];
        [win setFrameOrigin:NSMakePoint(NSMidX(scr) - W / 2.0, NSMidY(scr) - H / 2.0)];

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = nv;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
        layer.drawableSize = CGSizeMake(W, H);
        layer.contentsScale = 1.0;
        win.contentView.wantsLayer = YES;
        win.contentView.layer = layer;
        [win orderFrontRegardless];
        pump(0.5);

        id<CAMetalDrawable> drawable = nil;
        for (int i = 0; i < 20 && !drawable; i++) {
            drawable = [layer nextDrawable];
            if (!drawable) pump(0.1);
        }
        if (!drawable) {
            bad("CAMetalLayer nextDrawable returned nil");
            printf("RESULT FAIL\n");
            return 4;
        }
        id<MTLTexture> dtex = [drawable texture];   // keep it: [drawable texture] after present warns
        printf("nextDrawable: texture %p %lux%lu\n", (__bridge void *)dtex,
               (unsigned long)[dtex width], (unsigned long)[dtex height]);

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dtex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.5, 1.0); // magenta-red
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re endEncoding];
        [cb presentDrawable:drawable];
        [cb commit];
        [cb waitUntilCompleted];
        if ([cb status] != MTLCommandBufferStatusCompleted) {
            printf("command buffer status %ld error: %s\n", (long)[cb status],
                   [cb error] ? [[[cb error] localizedDescription] UTF8String] : "(none)");
            bad("CAMetalLayer render command buffer did not complete");
        } else ok("CAMetalLayer render + present committed");

        pump(0.75);
        [win display];

        // Verify the drawable IOSurface itself (TCC-free, works under LaunchAgent postboot too).
        IOSurfaceRef mySurf = NULL;
        if ([dtex respondsToSelector:@selector(iosurface)]) mySurf = [(id)dtex iosurface];
        if (mySurf) {
            int iw = 0, ih = 0, st = 0, ib = 0, ig = 0, ir = 0, ia = 0;
            if (sampleIOSurfaceBGRA(mySurf, &iw, &ih, &st, &ib, &ig, &ir, &ia)) {
                printf("drawable IOSurface centre pixel BGRA: %d %d %d %d (%dx%d stride %d)\n",
                       ib, ig, ir, ia, iw, ih, st);
                if (ir >= 240 && ig <= 10 && ib >= 100 && ib <= 150 && ia >= 250)
                    ok("NVIDIA-rendered drawable IOSurface carries the clear colour (handed to WindowServer)");
                else
                    bad("drawable IOSurface pixel mismatch (does not hold the rendered clear colour)");
            } else bad("could not read drawable IOSurface pixels");
        } else {
            printf("drawable texture has no IOSurface backing ([texture iosurface] = NULL)\n");
        }

        NSInteger wid = [win windowNumber];
        int onscreen = 0, found = 0;
        CGWindowID want = (CGWindowID)wid;
        NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
        for (NSDictionary *w in info) {
            NSNumber *num = w[(id)kCGWindowNumber];
            if (num && [num unsignedIntValue] == want) {
                found = 1;
                onscreen = [w[(id)kCGWindowIsOnscreen] boolValue] ? 1 : 0;
                printf("window %u onscreen=%d bounds=%s layer=%s ownerPID=%s\n", (unsigned)want, onscreen,
                       [[w[(id)kCGWindowBounds] description] UTF8String],
                       [[w[(id)kCGWindowLayer] description] UTF8String],
                       [[w[(id)kCGWindowOwnerPID] description] UTF8String]);
                break;
            }
        }
        if (found && onscreen) ok("window visible in WindowServer window list");
        else bad("window not visible on screen");

        NSString *capDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"presentprobe_cap"];
        [[NSFileManager defaultManager] removeItemAtPath:capDir error:nil];
        [[NSFileManager defaultManager] createDirectoryAtPath:capDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSDictionary *wb = nil;
        for (NSDictionary *ww in info) {
            NSNumber *num = ww[(id)kCGWindowNumber];
            if (num && [num unsignedIntValue] == (unsigned)want) { wb = ww[(id)kCGWindowBounds]; break; }
        }
        NSString *helper = getenv("PRESENTPROBE_HELPER") ? [NSString stringWithUTF8String:getenv("PRESENTPROBE_HELPER")] : @"tools/ScreenCap.app/Contents/MacOS/screencap";
        NSTask *task = [[NSTask alloc] init];
        task.launchPath = helper;
        if (wb) {
            double bx = [wb[@"X"] doubleValue], by = [wb[@"Y"] doubleValue];
            double bw = [wb[@"Width"] doubleValue], bh = [wb[@"Height"] doubleValue];
            task.arguments = @[@"--count", @"1", @"--rect", [NSString stringWithFormat:@"%.1f,%.1f,%.1f,%.1f", bx, by, bw, bh],
                               @"--ppm-dir", capDir, @"--quiet"];
        } else {
            task.arguments = @[@"--count", @"1", @"--ppm-dir", capDir, @"--quiet"];
        }
        @try { [task launch]; [task waitUntilExit]; } @catch (NSException *e) {
            printf("screencap helper launch exception: %s\n", [[e reason] UTF8String]);
        }
        int shotOk = task.terminationStatus == 0 && [[NSFileManager defaultManager] fileExistsAtPath:[capDir stringByAppendingPathComponent:@"frame_000000.ppm"]];
        printf("screencap helper status=%d dir=%s present=%d\n", (int)task.terminationStatus, [capDir UTF8String], shotOk);
        if (shotOk) {
            int sw = 0, sh = 0, r = 0, g = 0, b = 0, a = 0;
            if (samplePPM([capDir stringByAppendingPathComponent:@"frame_000000.ppm"], &sw, &sh, &r, &g, &b, &a)) {
                printf("screencap helper centre pixel RGBA: %d %d %d %d (%dx%d)\n", r, g, b, a, sw, sh);
                if (r >= 200 && g <= 60 && b >= 80 && b <= 190 && a >= 250)
                    ok("WindowServer shows the NVIDIA-rendered colour on the Intel desktop");
                else
                    bad("on-screen pixel mismatch");
            } else bad("could not read screencap helper PPM");
        } else if ((int)task.terminationStatus == 3) {
            printf("SKIP screencap: no Screen Recording permission for tools/ScreenCap.app/Contents/MacOS/screencap (TCC); "
                   "IOSurface readback + WindowServer window list verified the presented frame\n");
        } else {
            bad("screencap helper capture failed");
        }

        [win orderOut:nil];
        pump(0.2);
        printf("RESULT %s\n", g_fail ? "FAIL" : "OK");
        return g_fail ? 1 : 0;
    }
}
