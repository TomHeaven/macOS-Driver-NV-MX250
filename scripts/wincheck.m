// wincheck.m — print on-screen WindowServer windows owned by a given PID (for GUI tests).
// Build: xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework CoreGraphics -o tmp/wincheck scripts/wincheck.m
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: wincheck PID\n"); return 2; }
        pid_t want = (pid_t)atoi(argv[1]);
        CGRect sb = CGDisplayBounds(CGMainDisplayID());
        printf("screen id=%u w=%.0f h=%.0f pxw=%lu pxh=%lu\n", (unsigned)CGMainDisplayID(),
               (double)sb.size.width, (double)sb.size.height,
               (unsigned long)CGDisplayPixelsWide(CGMainDisplayID()),
               (unsigned long)CGDisplayPixelsHigh(CGMainDisplayID()));
        NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
        for (NSDictionary *w in list) {
            NSNumber *owner = w[(id)kCGWindowOwnerPID];
            if (!owner || [owner intValue] != want) continue;
            NSDictionary *b = w[(id)kCGWindowBounds];
            NSNumber *num = w[(id)kCGWindowNumber];
            NSNumber *layer = w[(id)kCGWindowLayer];
            NSNumber *onscreen = w[(id)kCGWindowIsOnscreen];
            NSString *name = w[(id)kCGWindowName];
            NSString *ownerName = w[(id)kCGWindowOwnerName];
            printf("window id=%s onscreen=%d layer=%s owner=%s name=%s x=%s y=%s w=%s h=%s\n",
                   [[num description] UTF8String], [onscreen boolValue] ? 1 : 0,
                   [[layer description] UTF8String], [ownerName ?: @"" UTF8String],
                   [name ?: @"" UTF8String],
                   [[b[@"X"] description] UTF8String], [[b[@"Y"] description] UTF8String],
                   [[b[@"Width"] description] UTF8String], [[b[@"Height"] description] UTF8String]);
        }
    }
    return 0;
}
