// Fresh-process dlopen timing for the installed NVK dylib (regression for the Mach-O weak-import cost).
#include <dlfcn.h>
#include <stdio.h>
#include <time.h>
static double ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000.0 + t.tv_nsec / 1e6; }
int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s <lib>\n", argv[0]); return 2; }
    double a = ms();
    void *h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    double b = ms();
    if (!h) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    printf("dlopen_ms=%.2f\n", b - a);
    return 0;
}
