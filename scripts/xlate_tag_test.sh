#!/bin/bash
# Translator build-tag digest cache regression (normal Metal API only, no root):
# The plugin tags its SPIR-V/AIR cache with SHA-256(libnvmtl_translate.dylib) (16.8 MB, ~120 ms of CPU per process).
# The first process computes the digest and stores it beside the AIR cache keyed by the translator file's identity
# (dev, ino, size, mtime, ctime, flags) plus a SHA-256 edge of its first/last 64 KiB; later processes answer from the
# cached digest in <1 ms. NVMTL_NO_XLATE_TAG_CACHE=1 restores hashing every process (control).
# Checks:
#   1) cold (fresh NVMTL_AIRCACHE): marker "build tag computed ... digest cached", cache tag == real translator sha256,
#      one xt1-*.bin record written, newLibraryWithData takes the hash cost
#   2) warm (new process, same cache): marker "build tag from cached digest (stat+edge match)", same cache tag,
#      newLibraryWithData is much faster than cold
#   3) control (fresh cache, NVMTL_NO_XLATE_TAG_CACHE=1): marker "digest not cached: NVMTL_NO_XLATE_TAG_CACHE",
#      no record written, newLibraryWithData still pays the hash cost (not faster than cold by half)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/xlate_tag_test"
PROBE="$WORK/xlate_tag_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
num() { python3 - "$1" "$2" <<'PY'
import re, sys
try: t = open(sys.argv[1], errors="replace").read()
except OSError: print("0"); raise SystemExit
m = re.search(sys.argv[2], t)
print(m.group(1) if m else "0")
PY
}
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$PROBE" "$ROOT/scripts/xlate_tag_probe.m" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
cat > "$WORK/tagk.metal" <<'MTL'
#include <metal_stdlib>
using namespace metal;
kernel void tagk(device uint *a [[buffer(0)]], uint tid [[thread_position_in_grid]]) { a[tid] = a[tid] * 3u + 1u; }
MTL
xcrun -sdk macosx metal -c "$WORK/tagk.metal" -o "$WORK/tagk.air" 2>"$WORK/metal.err" || { echo "FAIL: metal compile"; cat "$WORK/metal.err"; exit 1; }
xcrun -sdk macosx metallib "$WORK/tagk.air" -o "$WORK/tagk.metallib" 2>>"$WORK/metal.err" || { echo "FAIL: metallib link"; cat "$WORK/metal.err"; exit 1; }
XLATE="/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvmtl_translate.dylib"
[ -f "$XLATE" ] || { echo "FAIL: translator dylib missing at $XLATE"; exit 1; }
EXPECT_SHA="$(shasum -a 256 "$XLATE" | cut -d' ' -f1)"
echo "translator sha256 $EXPECT_SHA"
run_probe() { # tag aircache extra_env
    local tag=$1 ac=$2 extra=$3
    local log="$WORK/$tag.log" out="$WORK/$tag.out"
    rm -f "$log" "$out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" NVMTL_AIRCACHE="$ac" $extra "$PROBE" "$WORK/tagk.metallib" > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q "^device " "$out" || bad "$tag probe printed no device"
    grep -q "^newLibraryWithData .* (ok)$" "$out" || bad "$tag newLibraryWithData failed"
    grep -q "translate: opened .*cache tag sha256-$EXPECT_SHA" "$log" || bad "$tag translator cache tag is not the translator's real sha256"
    if grep -aqE 'content read failed|private-[0-9]+-' "$log"; then bad "$tag used a process-private tag"; fi
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|fault context' "$log" "$WORK/$tag.err"; then bad "$tag driver failure in log"; fi
    echo "== $tag =="; cat "$out"
}
rm -rf "$WORK/aircache_cold" "$WORK/aircache_warm" "$WORK/aircache_ctrl"
mkdir -p "$WORK/aircache_cold" "$WORK/aircache_ctrl"

# Warm the AIR text cache and the library index in each folder first (a run without pruning the tag record), then drop
# only the xt1-*.bin digest record so the timed runs differ only in whether the 16.8 MB translator is hashed.
run_probe prep_cold "$WORK/aircache_cold" ""
run_probe prep_ctrl "$WORK/aircache_ctrl" ""
rm -f "$WORK"/aircache_cold/xt1-*.bin "$WORK"/aircache_ctrl/xt1-*.bin
[ "$(find "$WORK/aircache_cold" -maxdepth 1 -name 'xt1-*.bin' 2>/dev/null | wc -l | tr -d ' ')" = "0" ] || bad "prep: could not clear the xt1 record"

run_probe cold "$WORK/aircache_cold" ""
grep -q "translator cache: build tag computed (.* B hashed in .* ms) - digest cached" "$WORK/cold.log" || bad "cold: no 'build tag computed ... digest cached' marker"
grep -q "translator cache: build tag from cached digest" "$WORK/cold.log" && bad "cold: unexpectedly served a cached digest"
COLD_MS=$(num "$WORK/cold.out" 'newLibraryWithData ([0-9.]+) ms')
N_REC=$(find "$WORK/aircache_cold" -maxdepth 1 -name 'xt1-*.bin' 2>/dev/null | wc -l | tr -d ' ')
[ "$N_REC" = "1" ] || bad "cold: expected 1 xt1-*.bin digest record, found $N_REC"
echo "cold newLibraryWithData ${COLD_MS} ms (records $N_REC)"

run_probe warm "$WORK/aircache_cold" ""
grep -q "translator cache: build tag from cached digest (stat+edge match, [0-9]* B translator not re-hashed" "$WORK/warm.log" || bad "warm: no 'build tag from cached digest (stat+edge match' marker"
grep -q "translator cache: build tag computed" "$WORK/warm.log" && bad "warm: re-hashed the translator instead of using the cached digest"
WARM_MS=$(num "$WORK/warm.out" 'newLibraryWithData ([0-9.]+) ms')
echo "warm newLibraryWithData ${WARM_MS} ms"
python3 - "$COLD_MS" "$WARM_MS" <<'PY' || bad "warm: cached digest does not speed up newLibraryWithData (cold $COLD_MS ms vs warm $WARM_MS ms)"
import sys
cold, warm = float(sys.argv[1]), float(sys.argv[2])
ok = warm < 75.0 and (cold - warm) >= 35.0
print("warm check: cold %.2f ms, warm %.2f ms, saved %.2f ms -> %s" % (cold, warm, cold - warm, "OK" if ok else "FAIL"))
sys.exit(0 if ok else 1)
PY

run_probe ctrl "$WORK/aircache_ctrl" "NVMTL_NO_XLATE_TAG_CACHE=1"
grep -q "translator cache: build tag computed (.* B hashed in .* ms) - digest not cached: NVMTL_NO_XLATE_TAG_CACHE" "$WORK/ctrl.log" || bad "ctrl: no 'digest not cached: NVMTL_NO_XLATE_TAG_CACHE' marker"
N_CTRL=$(find "$WORK/aircache_ctrl" -maxdepth 1 -name 'xt1-*.bin' 2>/dev/null | wc -l | tr -d ' ')
[ "$N_CTRL" = "0" ] || bad "ctrl: NVMTL_NO_XLATE_TAG_CACHE wrote a digest record ($N_CTRL)"
CTRL_MS=$(num "$WORK/ctrl.out" 'newLibraryWithData ([0-9.]+) ms')
echo "control newLibraryWithData ${CTRL_MS} ms (records $N_CTRL)"
python3 - "$CTRL_MS" "$WARM_MS" <<'PY' || bad "ctrl: cached warm run should be much faster than hashing control ($WARM_MS vs $CTRL_MS ms)"
import sys
ctrl, warm = float(sys.argv[1]), float(sys.argv[2])
ok = ctrl > warm + 35.0
print("control check: ctrl %.2f ms, warm %.2f ms -> %s" % (ctrl, warm, "OK" if ok else "FAIL"))
sys.exit(0 if ok else 1)
PY

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; else echo "RESULT FAIL"; fi
exit $FAIL
