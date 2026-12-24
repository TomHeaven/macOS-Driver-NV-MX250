/* nvmtl_schedule_policy.h - how much of a command buffer's surface writes are published before it reports "scheduled".
   Modes: 3 two-plane surfaces written through private images, 2 every private image, 1 every surface write, 0 none.
   Pure, so tools/test_schedule_policy.c proves it on the host. */
#ifndef NVMTL_SCHEDULE_POLICY_H
#define NVMTL_SCHEDULE_POLICY_H
#include <string.h>

/* The Chromium family and Microsoft PowerPoint hand layers to another process from their scheduled callbacks
   (scheduled handlers / waitUntilScheduled), and that process has no queue dependency on ours, so these processes
   publish every surface write first. PowerPoint renders each slideshow frame into a single-plane IOSurface layer
   through a private image: with mode 3 the scheduled status arrived before the copy-out, so WindowServer briefly
   composited the surface's previous frame (old frames flashing during video playback, 2026-12-23). */
static inline int nvmtl_schedule_publishes_first(const char *process)
{
    if (!process) return 0;
    return strstr(process, "Google Chrome") || strstr(process, "Chromium") || strstr(process, "Microsoft Edge") ||
           strstr(process, "Microsoft PowerPoint");
}
/* `setting` is NVMTL_SCHEDULE_AFTER_SURFACE_WRITES (may be NULL). Only a single digit 0..3 is an override; anything else
   is ignored rather than turned into a mode number that no code path knows. */
static inline int nvmtl_schedule_after_mode(const char *setting, const char *process)
{
    if (setting && setting[0] >= '0' && setting[0] <= '3' && !setting[1]) return setting[0] - '0';
    return nvmtl_schedule_publishes_first(process) ? 1 : 3;
}
#endif
