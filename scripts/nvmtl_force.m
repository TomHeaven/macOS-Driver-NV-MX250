// nvmtl_force.m — per-process Metal device selector for the NullMoth NVMTL/NVK GPU.
//
// Injected only into a chosen application/process (DYLD_INSERT_LIBRARIES, or Chrome's --gpu-launcher wrapper).
// Env gates:
//   NVMTL_FORCE=1        force MTLCreateSystemDefaultDevice() and MTLCopyAllDevices() to expose only the NVMTL device
//   NVMTL_FORCE=default  return the NVMTL device from MTLCreateSystemDefaultDevice(), and put it first in
//                        MTLCopyAllDevices()/MTLCopyAllDevicesWithObserver() while keeping the Intel device too
//   NVMTL_FORCE unset/0  pass-through (the dylib is harmless if accidentally loaded)
//   NVMTL_FORCE_LOG=path append diagnostic lines (pid/process/name decisions)
//
// Built WITHOUT ARC: the Metal APIs return +1 retained objects (NS_RETURNS_RETAINED), and the interposers must
// preserve that ownership convention. The original function pointers come from the __interpose replacee slots
// (dlsym() would return the interposed function itself and recurse).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

enum { FORCE_OFF = 0, FORCE_ONLY = 1, FORCE_DEFAULT = 2 };

// NVMTLDriver forgets inherited NVMTL_* environment knobs when it loads (unless NVMTL_PROCESS_ENV=1).
// Our constructor runs at process start, before Metal/NVMTLDriver is initialized, so capture the gate and
// log path there; later calls must not re-read getenv() after the plugin has sanitized the environment.
static int g_mode = -1;
static char g_log_path[1024];

static void nvmtl_force_load_config(void) {
    if (g_mode >= 0) return;
    int m = FORCE_OFF;
    const char *e = getenv("NVMTL_FORCE");
    if (e) {
        if (!strcmp(e, "1") || !strcmp(e, "only") || !strcmp(e, "all")) m = FORCE_ONLY;
        else if (!strcmp(e, "default")) m = FORCE_DEFAULT;
    }
    const char *p = getenv("NVMTL_FORCE_LOG");
    if (p && p[0]) {
        strncpy(g_log_path, p, sizeof(g_log_path) - 1);
        g_log_path[sizeof(g_log_path) - 1] = '\0';
    }
    g_mode = m;
}

static int force_mode(void) {
    if (g_mode < 0) nvmtl_force_load_config();
    return g_mode;
}

static void force_log(const char *fmt, ...) {
    const char *path = g_log_path;
    if (!path[0]) return;
    FILE *f = fopen(path, "a");
    if (!f) return;
    fprintf(f, "[pid %d %s] ", (int)getpid(), getprogname() ? getprogname() : "?");
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

__attribute__((constructor)) static void nvmtl_force_init(void) {
    nvmtl_force_load_config();
    int m = force_mode();
    if (m) force_log("loaded: mode=%s", m == FORCE_ONLY ? "only" : "default");
}

static id pick_nvidia_from(NSArray<id<MTLDevice>> *devs) {
    for (id<MTLDevice> d in devs) {
        NSString *n = [d name] ?: @"";
        if ([n rangeOfString:@"Intel" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [n rangeOfString:@"Apple" options:NSCaseInsensitiveSearch].location == NSNotFound)
            return d;
    }
    return nil;
}

typedef NSArray<id<MTLDevice>> *(*AllDevicesFn)(void);
typedef id (*DefaultDeviceFn)(void);
typedef NSArray<id<MTLDevice>> *(*AllWithObserverFn)(id<NSObject> __strong *, MTLDeviceNotificationHandler);

static NSArray<id<MTLDevice>> *orig_all_devices(void);
static id orig_default_device(void);
static NSArray<id<MTLDevice>> *orig_all_with_observer(id<NSObject> __strong *observer,
                                                      MTLDeviceNotificationHandler handler);

static NSArray<id<MTLDevice>> *make_only_array(id nv) {
    return [[NSArray alloc] initWithObjects:nv, nil];   // +1 retained for NS_RETURNS_RETAINED
}

static NSArray<id<MTLDevice>> *make_nvidia_first_array(NSArray<id<MTLDevice>> *orig, id nv) {
    NSMutableArray<id<MTLDevice>> *out = [[NSMutableArray alloc] initWithCapacity:[orig count] ?: 1];
    [out addObject:nv];
    for (id<MTLDevice> d in orig) if (d != nv) [out addObject:d];
    return out;   // +1 retained (alloc/init), consumed by the Copy-rule caller
}

static id my_default(void) {
    int m = force_mode();
    if (m == FORCE_OFF) return orig_default_device();
    NSArray<id<MTLDevice>> *devs = orig_all_devices();
    id nv = pick_nvidia_from(devs);
    if (nv) [nv retain];
    [devs release];
    if (nv) {
        force_log("MTLCreateSystemDefaultDevice -> %s", [[nv name] UTF8String]);
        return nv;   // +1 retained, matching MTLCreateSystemDefaultDevice (NS_RETURNS_RETAINED)
    }
    force_log("MTLCreateSystemDefaultDevice: no NVMTL device, falling back");
    return orig_default_device();
}

static NSArray<id<MTLDevice>> *my_all(void) {
    NSArray<id<MTLDevice>> *devs = orig_all_devices();
    int m = force_mode();
    if (m == FORCE_OFF) return devs;
    id nv = pick_nvidia_from(devs);
    if (!nv) {
        force_log("MTLCopyAllDevices: no NVMTL device, passing %lu original device(s)", (unsigned long)[devs count]);
        return devs;
    }
    NSArray<id<MTLDevice>> *out = (m == FORCE_ONLY) ? make_only_array(nv) : make_nvidia_first_array(devs, nv);
    force_log("MTLCopyAllDevices: %lu -> %lu device(s), nv=%s", (unsigned long)[devs count],
              (unsigned long)[out count], [[nv name] UTF8String]);
    [devs release];
    return out;
}

static NSArray<id<MTLDevice>> *my_all_with_observer(id<NSObject> __strong *observer,
                                                     MTLDeviceNotificationHandler handler) {
    NSArray<id<MTLDevice>> *devs = orig_all_with_observer(observer, handler);
    int m = force_mode();
    if (m == FORCE_OFF) return devs;
    id nv = pick_nvidia_from(devs);
    if (!nv) {
        force_log("MTLCopyAllDevicesWithObserver: no NVMTL device, passing %lu original device(s)",
                  (unsigned long)[devs count]);
        return devs;
    }
    NSArray<id<MTLDevice>> *out = (m == FORCE_ONLY) ? make_only_array(nv) : make_nvidia_first_array(devs, nv);
    force_log("MTLCopyAllDevicesWithObserver: %lu -> %lu device(s), nv=%s", (unsigned long)[devs count],
              (unsigned long)[out count], [[nv name] UTF8String]);
    [devs release];
    return out;
}

__attribute__((used)) static struct { const void *replacement; const void *replacee; }
interposers[] __attribute__((section("__DATA, __interpose"))) = {
    { (const void *)my_default,           (const void *)MTLCreateSystemDefaultDevice },
    { (const void *)my_all,               (const void *)MTLCopyAllDevices },
    { (const void *)my_all_with_observer, (const void *)MTLCopyAllDevicesWithObserver },
};

static NSArray<id<MTLDevice>> *orig_all_devices(void) {
    static AllDevicesFn fn;
    if (!fn) fn = (AllDevicesFn)interposers[1].replacee;
    return fn ? fn() : [[NSArray alloc] init];
}

static id orig_default_device(void) {
    static DefaultDeviceFn fn;
    if (!fn) fn = (DefaultDeviceFn)interposers[0].replacee;
    return fn ? fn() : nil;
}

static NSArray<id<MTLDevice>> *orig_all_with_observer(id<NSObject> __strong *observer,
                                                      MTLDeviceNotificationHandler handler) {
    static AllWithObserverFn fn;
    if (!fn) fn = (AllWithObserverFn)interposers[2].replacee;
    return fn ? fn(observer, handler) : [[NSArray alloc] init];
}
