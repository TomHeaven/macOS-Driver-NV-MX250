#!/bin/bash
# Shader-heap VA reservation cap regression: NVK on pre-Volta cards reserves a contiguous arena for
# dev->shader_heap; the legacy 387 RM's NV50_MEMORY_VIRTUAL allocator costs time proportional to the
# reserved size, and NVK used to reserve 4 GiB at every VkCreateDevice (and tear it down at
# VkDestroyDevice). The default is now 256 MiB; NVK_SHADER_HEAP_MB=4096 restores the old 4 GiB arena
# for an in-process A/B. Measures create/destroy with the direct-Vulkan devtime probe, interleaved.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/shader_heap_va_test"
VKPERF="$ROOT/tmp/test135_diag/vkperf"
LIB="${NVK_TEST_LIB:-/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib}"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -x "$VKPERF" ] || { echo "FAIL: missing timing probe $VKPERF"; exit 1; }
[ -f "$LIB" ] || { echo "FAIL: missing $LIB"; exit 1; }
strings -a "$LIB" > "$WORK/lib.strings" || true
grep -q "shader heap VA reservation" "$WORK/lib.strings" \
    || bad "installed NVK has no shader-heap VA reservation marker"
for i in 1 2 3; do
    rm -f "$WORK/default_$i.out" "$WORK/default_$i.err" "$WORK/control_$i.out" "$WORK/control_$i.err"
    "$VKPERF" "$LIB" devtime dummy > "$WORK/default_$i.out" 2> "$WORK/default_$i.err"
    rcd=$?
    env NVK_SHADER_HEAP_MB=4096 "$VKPERF" "$LIB" devtime dummy > "$WORK/control_$i.out" 2> "$WORK/control_$i.err"
    rcc=$?
    [ "$rcd" = 0 ] || bad "default run $i exited $rcd"
    [ "$rcc" = 0 ] || bad "control run $i exited $rcc"
    grep -q "shader heap VA reservation 256 MiB" "$WORK/default_$i.err" \
        || bad "default run $i missing 256 MiB marker"
    grep -q "shader heap VA reservation 4096 MiB" "$WORK/control_$i.err" \
        || bad "control run $i missing 4096 MiB marker"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' \
        "$WORK/default_$i.err" "$WORK/default_$i.out" "$WORK/control_$i.err" "$WORK/control_$i.out"; then
        bad "driver failure in A/B run $i"
    fi
done
/usr/bin/python3 - "$WORK" <<'PY' || FAIL=1
import os, re, statistics, sys

work = sys.argv[1]
fail = 0

def parse(tag):
    vals = {"create": [], "destroy": []}
    for i in (1, 2, 3):
        text = open(os.path.join(work, "%s_%d.err" % (tag, i)), errors="replace").read()
        m = re.search(r"createDevice\s+([0-9.]+)", text)
        d = re.search(r"vkDestroyDevice\s+([0-9.]+)", text)
        if not m or not d:
            print("FAIL: %s run %d missing timing lines" % (tag, i))
            fail = 1
            continue
        vals["create"].append(float(m.group(1)))
        vals["destroy"].append(float(d.group(1)))
    return vals

dv = parse("default")
cv = parse("control")
if fail or any(len(dv[k]) < 3 or len(cv[k]) < 3 for k in ("create", "destroy")):
    sys.exit(1)
dc = statistics.median(dv["create"])
dd = statistics.median(dv["destroy"])
cc = statistics.median(cv["create"])
cd = statistics.median(cv["destroy"])
print("shader-heap-VA A/B createDevice median: default256 %.1f ms vs control4096 %.1f ms" % (dc, cc))
print("shader-heap-VA A/B destroyDevice median: default256 %.1f ms vs control4096 %.1f ms" % (dd, cd))
print("shader-heap-VA A/B create+destroy median: default256 %.1f ms vs control4096 %.1f ms (%.3fx)" %
      (dc + dd, cc + cd, (dc + dd) / (cc + cd) if (cc + cd) else 0.0))
if not (dc < 0.5 * cc and dd < 0.5 * cd and (dc + dd) < 0.5 * (cc + cd)):
    print("FAIL: default shader-heap cap did not cut create/destroy by at least 50%")
    fail = 1
sys.exit(1 if fail else 0)
PY
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
