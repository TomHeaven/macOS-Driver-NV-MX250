#!/bin/bash
# NVK weak-import regression: the Mach-O weak entrypoint tables used to leave 2964 undefined weak
# imports in libvulkan_nouveau.dylib; dyld looked each one up across every loaded image at dlopen,
# costing ~0.5 s per process. The build now emits hidden weak stub definitions into __TEXT,__vkstub
# and the dispatch tables skip them (unimplemented entrypoints stay NULL). Asserts: zero weak
# dynamically looked up imports, the __vkstub section, fast fresh-process dlopen, and unchanged
# GetInstanceProcAddr/GetDeviceProcAddr NULL semantics.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/nvk_dlopen_test"
LIB="${NVK_TEST_LIB:-/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib}"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$LIB" ] || { echo "FAIL: missing $LIB"; exit 1; }
strings -a "$LIB" > "$WORK/lib.strings" || true
grep -q "no NVAccel, NVRM or NVRMLegacy service" "$WORK/lib.strings" || bad "dylib lacks the nvk-legacy-rm marker"
grep -q "shader heap VA reservation" "$WORK/lib.strings" || bad "dylib lacks the shader-heap VA marker"
nm -m "$LIB" > "$WORK/lib.nm" 2>/dev/null || bad "nm failed on $LIB"
WEAK=$(grep -c "dynamically looked up" "$WORK/lib.nm" || true)
[ "$WEAK" = 0 ] || bad "weak dynamically looked up imports = $WEAK (want 0)"
STUBS=$(grep -c "__TEXT,__vkstub" "$WORK/lib.nm" || true)
[ "$STUBS" -ge 2900 ] || bad "__vkstub stub definitions = $STUBS (want >= 2900)"
otool -l "$LIB" | grep -q "sectname __vkstub" || bad "dylib has no __TEXT,__vkstub section"
clang -O2 -o "$WORK/dlopen_probe" "$ROOT/scripts/nvk_dlopen_probe.c" || bad "compile dlopen probe"
codesign -f -s - "$WORK/dlopen_probe" >/dev/null 2>&1 || bad "sign dlopen probe"
clang -O2 -o "$WORK/gpa_probe" "$ROOT/scripts/nvk_gpa_probe.c" || bad "compile gpa probe"
codesign -f -s - "$WORK/gpa_probe" >/dev/null 2>&1 || bad "sign gpa probe"
if [ "$FAIL" = 0 ]; then
    for i in 1 2 3; do
        "$WORK/dlopen_probe" "$LIB" > "$WORK/dl_$i.out" 2> "$WORK/dl_$i.err" || bad "dlopen probe run $i exited $?"
    done
    /usr/bin/python3 - "$WORK" <<'PY' || FAIL=1
import re, statistics, sys
vals = []
for i in (1, 2, 3):
    m = re.search(r"dlopen_ms=([0-9.]+)", open("%s/dl_%d.out" % (sys.argv[1], i)).read())
    if not m: print("FAIL: missing dlopen_ms in run %d" % i); sys.exit(1)
    vals.append(float(m.group(1)))
med = statistics.median(vals)
print("dlopen median %.1f ms (runs %s)" % (med, ", ".join("%.1f" % v for v in vals)))
if med >= 100.0:
    print("FAIL: dlopen median %.1f ms >= 100 ms (weak-import regression)" % med)
    sys.exit(1)
PY
    "$WORK/gpa_probe" "$LIB" > "$WORK/gpa.out" 2> "$WORK/gpa.err" || { cat "$WORK/gpa.out"; bad "GetProcAddr semantics probe failed"; }
    grep -q "^GPA OK$" "$WORK/gpa.out" || { cat "$WORK/gpa.out"; bad "GetProcAddr semantics probe did not report GPA OK"; }
fi
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
