#!/bin/bash
# Driver dummy-image pool bypass regression: the six 1x1 dummy images created by ensure_descriptors on the first
# compute pipeline of every process bypass the optimal/large image pools by default, so a process that creates no small
# texture never opens the 32 MiB optimal-image tiled block (their own per-image VRAM allocations take ~5 ms and no
# 32 MiB block); NVMTL_DUMMY_IMAGE_POOL=1 restores the pooled behaviour as an A/B control.
# Modes:
#   dummyonly_default  no small app texture: PASS data; log has the bypass marker and NO tiled pool block at all
#   dummyonly_control  NVMTL_DUMMY_IMAGE_POOL=1: PASS data; log has the control marker + a 32 MiB optimal-image block
#   full_default       plus a real 256x256 render-target texture sampled by compute: PASS data; the optimal-image
#                      32 MiB block opens only AFTER the dummies are zeroed (the real texture triggers it)
#   full_control       NVMTL_DUMMY_IMAGE_POOL=1: PASS data; the 32 MiB optimal-image block opens BEFORE dummy zeroing
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/dummy_image_test"
SRC="$ROOT/scripts/dummy_image_probe.m"
BIN="$WORK/dummy_image_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
run_mode() { # tag mode extra_env
    local tag=$1 mode=$2 extra_env=$3
    local log="$WORK/$tag.log" out="$WORK/$tag.out"
    rm -f "$log" "$out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" $extra_env "$BIN" $mode > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^PASS unbound-sampled-zero$' "$out" || bad "$tag unbound sampled dummy did not read zero"
    grep -q '^PASS unbound-storage-write$' "$out" || bad "$tag unbound storage dummy write did not complete"
    grep -q "dummy images ZEROED and transitioned" "$log" || bad "$tag dummy zero marker missing"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err" | head -5
    fi
}
line_of() { grep -an "$2" "$1" | head -1 | cut -d: -f1; }

run_mode dummyonly_default dummyonly ""
grep -q "driver dummy images bypass the image pools" "$WORK/dummyonly_default.log" || bad "default log missing dummy bypass marker"
grep -q "BINDLESS heap slots 1-5 reserved for typed dummies (2D, 2D array, 3D, cube, cube array)" "$WORK/dummyonly_default.log" \
    || bad "default log missing all typed dummies reserved marker"
grep -q "BINDLESS heap ready - set 2, 16384 sampled images" "$WORK/dummyonly_default.log" \
    || bad "default log missing the 16384-slot bindless heap marker"
if grep -aq "BINDLESS heap FULL\|resid: NO SLOT" "$WORK/dummyonly_default.log"; then bad "default log reports the heap FULL or NO SLOT"; fi
if grep -q "NO .*dummy" "$WORK/dummyonly_default.log"; then bad "default log reports a missing dummy"; fi
if grep -q "tiled pool block" "$WORK/dummyonly_default.log"; then
    bad "default dummy-only process opened a tiled pool block"; grep -a "tiled pool block" "$WORK/dummyonly_default.log" | head -3
fi
if grep -q "optimal image pool: 32 MiB block" "$WORK/dummyonly_default.log"; then bad "default dummy-only process opened an optimal image pool block"; fi
if grep -q "large image pool: 8 MiB block" "$WORK/dummyonly_default.log"; then bad "default dummy-only process opened a large image pool block"; fi

run_mode dummyonly_control dummyonly "NVMTL_DUMMY_IMAGE_POOL=1"
grep -q "driver dummy images use the image pools (NVMTL_DUMMY_IMAGE_POOL=1)" "$WORK/dummyonly_control.log" || bad "control log missing NVMTL_DUMMY_IMAGE_POOL marker"
grep -q "tiled pool block 1: 32 MiB" "$WORK/dummyonly_control.log" || bad "control log missing 32 MiB tiled pool block"
grep -q "optimal image pool: 32 MiB block" "$WORK/dummyonly_control.log" || bad "control log missing optimal image pool block"

run_mode full_default full ""
grep -q "driver dummy images bypass the image pools" "$WORK/full_default.log" || bad "full default log missing dummy bypass marker"
grep -q "BINDLESS heap ready - set 2, 16384 sampled images" "$WORK/full_default.log" || bad "full default log missing the 16384-slot bindless heap marker"
grep -q '^PASS small-texture-pooled-sample$' "$WORK/full_default.out" || bad "full default small texture sample did not pass"
grep -q "optimal image pool: 32 MiB block" "$WORK/full_default.log" || bad "full default log missing optimal image pool block for the real small texture"
ld=$(line_of "$WORK/full_default.log" "dummy images ZEROED and transitioned")
lt=$(line_of "$WORK/full_default.log" "tiled pool block")
if [ -n "$ld" ] && [ -n "$lt" ]; then
    [ "$lt" -gt "$ld" ] || bad "full default: tiled pool block (line $lt) opened before dummy zeroing (line $ld)"
else
    bad "full default: missing dummy-zero or tiled-pool line"
fi

run_mode full_control full "NVMTL_DUMMY_IMAGE_POOL=1"
grep -q "driver dummy images use the image pools (NVMTL_DUMMY_IMAGE_POOL=1)" "$WORK/full_control.log" || bad "full control log missing NVMTL_DUMMY_IMAGE_POOL marker"
grep -q '^PASS small-texture-pooled-sample$' "$WORK/full_control.out" || bad "full control small texture sample did not pass"
ld=$(line_of "$WORK/full_control.log" "dummy images ZEROED and transitioned")
lt=$(line_of "$WORK/full_control.log" "tiled pool block")
if [ -n "$ld" ] && [ -n "$lt" ]; then
    [ "$lt" -lt "$ld" ] || bad "full control: tiled pool block (line $lt) did not open before dummy zeroing (line $ld)"
else
    bad "full control: missing dummy-zero or tiled-pool line"
fi

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
