// Translator-build-tag probe: measures the first newLibraryWithData of a fresh process on the NVMTL device.
// The plugin identifies libnvmtl_translate.dylib by its SHA-256; the first process computes and caches the digest,
// later processes read it back from the AIR cache folder (stat + first/last 64 KiB edge match) without hashing 16.8 MB.
// Usage: xlate_tag_probe <metallib>
// Prints: device <name>, newLibraryWithData <ms> ms (ok|error)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <time.h>
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC_RAW, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
static id<MTLDevice> pick_nv(void) {
    for (id<MTLDevice> d in MTLCopyAllDevices()) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"NVMTL"].location != NSNotFound || [n rangeOfString:@"NVK"].location != NSNotFound ||
            [n rangeOfString:@"GP108"].location != NSNotFound || [n rangeOfString:@"NVIDIA"].location != NSNotFound) return d;
    }
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IONBF, 0);
        if (argc < 2) { printf("usage: xlate_tag_probe <metallib>\n"); return 2; }
        id<MTLDevice> dev = pick_nv();
        if (!dev) { printf("no NVIDIA/NVMTL device\n"); return 2; }
        printf("device %s\n", [[dev name] UTF8String]);
        NSData *data = [NSData dataWithContentsOfFile:@(argv[1])];
        if (!data.length) { printf("cannot read %s\n", argv[1]); return 2; }
        dispatch_data_t dd = dispatch_data_create(data.bytes, data.length, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *err = nil;
        double t0 = now_ms();
        id<MTLLibrary> lib = [dev newLibraryWithData:dd error:&err];
        double t1 = now_ms();
        printf("newLibraryWithData %.2f ms (%s)\n", t1 - t0, lib ? "ok" : (err ? [[err localizedDescription] UTF8String] : "nil"));
        if (!lib) return 3;
        return 0;
    }
}
