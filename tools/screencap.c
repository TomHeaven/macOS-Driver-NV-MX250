// screencap - stable Screen Recording (TCC) capture helper for the Nvidia driver test harness.
//
// Why this exists: TCC binds a Screen Recording grant to the executable's code identity (path + code hash for
// unsigned/ad-hoc CLI tools). Rebuilding tmp/vidcap, tmp/vidpace, tmp/framepace/* on every source change made the
// old grant stop matching and the macOS prompt reappeared each run. This helper lives at a fixed path, is built
// once, and exposes a generic capture interface so future analyzers do not need to be rebuilt or re-authorized.
//
// Usage:
//   tools/screencap --preflight                 print permission state (exit 0 allowed, 3 TCC_DENIED, no prompt)
//   tools/screencap --request-permission       call CGRequestScreenCaptureAccess() to show the system prompt
//   tools/screencap --list                     list displays (id, bounds in points, pixels, main flag)
//   tools/screencap --seconds S [options]      capture at --fps (default 10) for S seconds
//   tools/screencap --count N [options]        capture exactly N samples (overrides --seconds)
//
// Capture options:
//   --fps F              target samples per second (default 10; 0 = as fast as possible)
//   --rect X,Y,W,H       capture a region in display points (CGDisplayCreateImageForRect); default full display
//   --display ID         CGDirectDisplayID (default CGMainDisplayID())
//   --out FILE           write a raw "SCAP1" stream (see below). Optional if --ppm-dir is given.
//   --ppm-dir DIR        write each frame as DIR/frame_000001.ppm plus DIR/frames.tsv
//   --tsv FILE           write per-frame timing TSV: t_ms frame cap_ms w h bpr
//   --allow-prompt       if not yet granted, proceed and let macOS show its Screen Recording prompt
//                        (default: check CGPreflightScreenCaptureAccess and exit TCC_DENIED without prompting)
//   --quiet              suppress summary line
//
// SCAP1 raw stream (little-endian):
//   File header (24 bytes): char magic[8]="SCAP1\0\0\0"; u32 version=1; u32 pixel_format=0 (BGRA8);
//                           u32 header_size=24; u32 reserved=0.
//   Repeat: u64 t_ns (capture-end timestamp, ns from capture start);
//           u64 cap_ns (capture duration, ns);
//           u32 width, u32 height, u32 bytes_per_row, u32 data_len;
//           then data_len bytes (BGRA8 rows, bytes_per_row stride).
//
// Exit codes: 0 ok, 1 usage/io error, 2 capture failed, 3 TCC permission not granted (no prompt), 4 no frames.
#include <CoreGraphics/CoreGraphics.h>
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void usage(FILE *f) {
    fprintf(f,
        "usage: screencap --preflight | --request-permission | --list\n"
        "       screencap --seconds S [--fps F] [--count N] [--rect X,Y,W,H] [--display ID]\n"
        "                 [--out FILE] [--ppm-dir DIR] [--tsv FILE] [--allow-prompt] [--quiet]\n");
}

static int write_ppm(const char *dir, unsigned long frame, double t_ms, double cap_ms,
                     const unsigned char *b, size_t W, size_t H, size_t bpr) {
    char path[1024];
    snprintf(path, sizeof path, "%s/frame_%06lu.ppm", dir, frame);
    FILE *o = fopen(path, "wb");
    if (!o) { fprintf(stderr, "screencap: %s: %s\n", path, strerror(errno)); return 0; }
    fprintf(o, "P6\n%zu %zu\n255\n", W, H);
    unsigned char *row = malloc(W * 3);
    if (!row) { fclose(o); return 0; }
    for (size_t y = 0; y < H; y++) {
        const unsigned char *src = b + y * bpr;
        for (size_t x = 0; x < W; x++) {
            row[x * 3 + 0] = src[x * 4 + 2];
            row[x * 3 + 1] = src[x * 4 + 1];
            row[x * 3 + 2] = src[x * 4 + 0];
        }
        fwrite(row, 1, W * 3, o);
    }
    free(row);
    fclose(o);
    char tpath[1024];
    snprintf(tpath, sizeof tpath, "%s/frames.tsv", dir);
    FILE *t = fopen(tpath, frame == 0 ? "w" : "a");
    if (t) {
        if (frame == 0) fprintf(t, "frame\tt_ms\tcap_ms\tw\th\tbpr\tfile\n");
        fprintf(t, "%lu\t%.2f\t%.2f\t%zu\t%zu\t%zu\tframe_%06lu.ppm\n", frame, t_ms, cap_ms, W, H, bpr, frame);
        fclose(t);
    }
    return 1;
}

int main(int argc, char **argv) {
    int do_preflight = 0, do_request = 0, do_list = 0, allow_prompt = 0, quiet = 0;
    double seconds = 0, fps = 10.0;
    unsigned long count = 0;
    int have_rect = 0; CGRect rect = CGRectZero;
    CGDirectDisplayID display = CGMainDisplayID();
    int have_display = 0;
    const char *out = NULL, *ppm_dir = NULL, *tsv = NULL;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "--preflight")) do_preflight = 1;
        else if (!strcmp(a, "--request-permission")) do_request = 1;
        else if (!strcmp(a, "--list")) do_list = 1;
        else if (!strcmp(a, "--allow-prompt")) allow_prompt = 1;
        else if (!strcmp(a, "--quiet")) quiet = 1;
        else if (!strcmp(a, "--help") || !strcmp(a, "-h")) { usage(stdout); return 0; }
        else if (!strcmp(a, "--seconds") && i + 1 < argc) seconds = atof(argv[++i]);
        else if (!strcmp(a, "--fps") && i + 1 < argc) fps = atof(argv[++i]);
        else if (!strcmp(a, "--count") && i + 1 < argc) count = strtoul(argv[++i], NULL, 10);
        else if (!strcmp(a, "--display") && i + 1 < argc) { display = (CGDirectDisplayID)strtoul(argv[++i], NULL, 10); have_display = 1; }
        else if (!strcmp(a, "--rect") && i + 1 < argc) {
            double x, y, w, h;
            if (sscanf(argv[++i], "%lf,%lf,%lf,%lf", &x, &y, &w, &h) != 4 || w <= 0 || h <= 0) {
                fprintf(stderr, "screencap: bad --rect (want X,Y,W,H)\n"); return 1;
            }
            rect = CGRectMake(x, y, w, h); have_rect = 1;
        }
        else if (!strcmp(a, "--out") && i + 1 < argc) out = argv[++i];
        else if (!strcmp(a, "--ppm-dir") && i + 1 < argc) ppm_dir = argv[++i];
        else if (!strcmp(a, "--tsv") && i + 1 < argc) tsv = argv[++i];
        else { fprintf(stderr, "screencap: unknown/incomplete argument: %s\n", a); usage(stderr); return 1; }
    }

    if (do_preflight) {
        int ok = CGPreflightScreenCaptureAccess() ? 1 : 0;
        printf("SCREENCAP_PERMISSION=%d\n", ok);
        if (!ok) fprintf(stderr, "TCC_DENIED: Screen Recording permission not granted for %s\n", argv[0]);
        return ok ? 0 : 3;
    }
    if (do_request) {
        int before = CGPreflightScreenCaptureAccess() ? 1 : 0;
        if (!before) CGRequestScreenCaptureAccess();
        usleep(300000);
        int after = CGPreflightScreenCaptureAccess() ? 1 : 0;
        printf("SCREENCAP_PERMISSION_BEFORE=%d\nSCREENCAP_PERMISSION_AFTER=%d\n", before, after);
        if (!after) {
            fprintf(stderr, "screencap: enable Screen Recording for this exact binary in System Settings -> "
                            "Privacy & Security -> Screen Recording: %s\n", argv[0]);
            return 3;
        }
        return 0;
    }
    if (do_list) {
        uint32_t n = 0;
        CGGetActiveDisplayList(0, NULL, &n);
        CGDirectDisplayID *ids = calloc(n ? n : 1, sizeof(*ids));
        if (!ids) return 1;
        CGGetActiveDisplayList(n, ids, &n);
        for (uint32_t i = 0; i < n; i++) {
            CGRect b = CGDisplayBounds(ids[i]);
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(ids[i]);
            size_t pw = mode ? CGDisplayModeGetPixelWidth(mode) : 0;
            size_t ph = mode ? CGDisplayModeGetPixelHeight(mode) : 0;
            size_t mw = mode ? CGDisplayModeGetWidth(mode) : 0;
            size_t mh = mode ? CGDisplayModeGetHeight(mode) : 0;
            printf("display %u: bounds_pts=%.0f,%.0f %.0fx%.0f pixels=%zux%zu mode_pts=%zux%zu mode_px=%zux%zu main=%d\n",
                   (unsigned)ids[i], b.origin.x, b.origin.y, b.size.width, b.size.height,
                   CGDisplayPixelsWide(ids[i]), CGDisplayPixelsHigh(ids[i]), mw, mh, pw, ph,
                   ids[i] == CGMainDisplayID());
            if (mode) CFRelease(mode);
        }
        free(ids);
        return 0;
    }

    if (!have_display) display = CGMainDisplayID();
    if (count == 0 && seconds <= 0) { usage(stderr); return 1; }
    if (!out && !ppm_dir) { fprintf(stderr, "screencap: give --out FILE and/or --ppm-dir DIR\n"); return 1; }

    if (!CGPreflightScreenCaptureAccess()) {
        if (!allow_prompt) {
            fprintf(stderr, "TCC_DENIED: Screen Recording permission not granted for %s (no prompt sent; "
                            "run --request-permission or grant it in System Settings)\n", argv[0]);
            return 3;
        }
        fprintf(stderr, "screencap: permission missing; proceeding will trigger the macOS prompt\n");
    }

    if (ppm_dir) {
        if (mkdir(ppm_dir, 0755) != 0 && errno != EEXIST) {
            fprintf(stderr, "screencap: mkdir %s: %s\n", ppm_dir, strerror(errno)); return 1;
        }
        char tp[1024]; snprintf(tp, sizeof tp, "%s/frames.tsv", ppm_dir);
        FILE *t = fopen(tp, "w");
        if (t) { fprintf(t, "frame\tt_ms\tcap_ms\tw\th\tbpr\tfile\n"); fclose(t); }
    }

    FILE *rf = NULL;
    if (out) {
        rf = fopen(out, "wb");
        if (!rf) { fprintf(stderr, "screencap: %s: %s\n", out, strerror(errno)); return 1; }
        const unsigned char hdr[24] = { 'S','C','A','P','1',0,0,0, 1,0,0,0, 0,0,0,0, 24,0,0,0, 0,0,0,0 };
        fwrite(hdr, 1, sizeof hdr, rf);
    }
    FILE *tf = NULL;
    if (tsv) {
        tf = fopen(tsv, "w");
        if (!tf) { fprintf(stderr, "screencap: %s: %s\n", tsv, strerror(errno)); if (rf) fclose(rf); return 1; }
        fprintf(tf, "t_ms\tframe\tcap_ms\tw\th\tbpr\n");
    }

    uint64_t t0 = now_ns();
    unsigned long frames = 0, failed = 0;
    double sumcap = 0, maxcap = 0;
    while (1) {
        if (count > 0) { if (frames >= count) break; }
        else if ((double)(now_ns() - t0) / 1e9 >= seconds) break;

        uint64_t c0 = now_ns();
        CGImageRef img = have_rect ? CGDisplayCreateImageForRect(display, rect) : CGDisplayCreateImage(display);
        if (!img) {
            failed++;
            if (frames == 0 && failed >= 3) {
                fprintf(stderr, "screencap: capture failed (no image; permission or display unavailable)\n");
                break;
            }
            usleep(2000);
            continue;
        }
        size_t W = CGImageGetWidth(img), H = CGImageGetHeight(img);
        size_t bpp = CGImageGetBitsPerPixel(img);
        CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(img));
        const unsigned char *b = data ? CFDataGetBytePtr(data) : NULL;
        size_t bpr = data ? CGImageGetBytesPerRow(img) : 0;
        size_t got = data ? CFDataGetLength(data) : 0;
        uint64_t c1 = now_ns();
        double cap_ms = (c1 - c0) / 1e6;
        double t_ms = (c1 - t0) / 1e6;
        if (!b || bpp != 32 || got < bpr * H) {
            failed++;
            if (data) CFRelease(data);
            CGImageRelease(img);
            continue;
        }
        if (rf) {
            uint64_t trel = c1 - t0;
            uint64_t capns = c1 - c0;
            uint32_t w32 = (uint32_t)W, h32 = (uint32_t)H, bpr32 = (uint32_t)bpr, len32 = (uint32_t)(bpr * H);
            fwrite(&trel, sizeof trel, 1, rf);
            fwrite(&capns, sizeof capns, 1, rf);
            fwrite(&w32, sizeof w32, 1, rf);
            fwrite(&h32, sizeof h32, 1, rf);
            fwrite(&bpr32, sizeof bpr32, 1, rf);
            fwrite(&len32, sizeof len32, 1, rf);
            fwrite(b, 1, bpr * H, rf);
        }
        if (ppm_dir) write_ppm(ppm_dir, frames, t_ms, cap_ms, b, W, H, bpr);
        if (tf) fprintf(tf, "%.3f\t%lu\t%.3f\t%zu\t%zu\t%zu\n", t_ms, frames, cap_ms, W, H, bpr);
        sumcap += cap_ms; if (cap_ms > maxcap) maxcap = cap_ms;
        if (data) CFRelease(data);
        CGImageRelease(img);
        frames++;

        if (fps > 0) {
            double next = (double)(now_ns() - t0) / 1e9;
            double want = (double)frames / fps;
            if (next < want) {
                double d = want - next;
                struct timespec ts = { (time_t)d, (long)((d - (time_t)d) * 1e9) };
                nanosleep(&ts, NULL);
            }
        }
    }

    if (rf) fclose(rf);
    if (tf) fclose(tf);
    if (frames == 0) {
        fprintf(stderr, "screencap: no frames captured (failed=%lu)\n", failed);
        return 4;
    }
    if (!quiet) {
        printf("frames=%lu failed=%lu avg_cap_ms=%.2f max_cap_ms=%.2f\n",
               frames, failed, sumcap / frames, maxcap);
    }
    return 0;
}
