#!/bin/bash
# Regression for the 2026-12-24 PowerPoint crash2 (EXC_GUARD after NVMTL device loss):
# rendering to an 8x multisample target that NVMTL placed in SYSTEM MEMORY faults the GPU channel
# (nvrm: channel FAULTED info32 0xd / MMU fault), which makes CoreImage return nil and PowerPoint crash.
# The fix keeps every optimal/tiled image in VRAM (no per-image spill, no private/shared placement heap in
# system memory, no res1/res2 page-off to system memory), reclaims parked empty pool blocks under pressure,
# and retries a tighter exact-size block before giving up. NVK maps block-linear pte_kind 0xfe over 4 KiB
# sysmem pages, so any GPU use of a tiled image in system memory faults the channel.
# Test: with VRAM filled so the next 256 MB block is refused, creating+rendering an 8x or 1x 3000x1689 target
# must NEVER fault the channel or spill: it either renders in VRAM (rc 0) or returns nil cleanly (rc 3).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/test100_diag"
mkdir -p "$WORK"
DYLIB="$ROOT/tmp/nvmtl-force/libnvmtl_force.dylib"
[ -f "$DYLIB" ] || { echo "FAIL: missing $DYLIB"; exit 1; }
xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -o "$WORK/msaa_sysmem_probe" "$ROOT/scripts/msaa_sysmem_probe.m" || exit 1
xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -o "$WORK/rt_sysmem_probe" "$ROOT/scripts/rt_sysmem_probe.m" || exit 1
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
run_probe() {  # name binary args...
    local name=$1 bin=$2; shift 2
    local log="$WORK/$name.nvmtl.log" out="$WORK/$name.out" err="$WORK/$name.err"
    rm -f "$log" "$out" "$err"
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$HOME" TMPDIR="$WORK" \
        DYLD_INSERT_LIBRARIES="$DYLIB" NVMTL_FORCE=only NVMTL_NO_NVDEC=1 \
        NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" NVMTL_FORCE_LOG="$WORK/$name.nvforce.log" \
        "$bin" "$@" >"$out" 2>"$err"
    local rc=$?
    echo "$rc"
}
no_fault() {  # name
    local name=$1 log="$WORK/$1.nvmtl.log" err="$WORK/$1.err"
    if grep -aqE 'channel FAULTED|MMU fault|VK_ERROR_DEVICE_LOST|device lost' "$err" 2>/dev/null; then
        bad "$name: GPU channel fault/device lost in probe stderr"; grep -aE 'channel FAULTED|MMU fault|device lost' "$err" | head -4
    fi
    if grep -aqE 'device lost|fault context: fence wait failed|nvk-reason:.*DEVICE_LOST' "$log" 2>/dev/null; then
        bad "$name: NVMTL logged device loss"; grep -aE 'device lost|fence wait failed|DEVICE_LOST' "$log" | head -4
    fi
    if grep -aq 'SPILLED to system memory' "$log" 2>/dev/null; then
        bad "$name: an optimal/tiled image spilled to system memory"; grep -a 'SPILLED to system memory' "$log" | head -3
    fi
    if ls "$WORK"/nvmtl-fault-*.txt >/dev/null 2>&1; then
        bad "$name: NVMTL wrote a fault dump"; ls -l "$WORK"/nvmtl-fault-*.txt | tail -2; rm -f "$WORK"/nvmtl-fault-*.txt
    fi
}
rm -f "$WORK"/nvmtl-fault-*.txt
echo "== 1. baseline 8x MSAA in VRAM (no fill) =="
rc=$(run_probe baseline_vram "$WORK/msaa_sysmem_probe" 0 0)
echo "  rc=$rc  $(grep -aE 'msaa |resolve ' "$WORK/baseline_vram.out" | tr '\n' ' ')"
[ "$rc" = 0 ] || bad "baseline MSAA did not complete (rc=$rc)"
no_fault baseline
grep -aq 'multisample image pool ON' "$WORK/baseline_vram.nvmtl.log" || bad "baseline: MSAA pool marker missing"
# test102: a successful tiled block creation must actually be KEPT and used to place the image. The test100 refactor
# read nvmtl_vk_heap_create_tiled()'s "1 = success" as failure, destroyed every fresh tiled block and fell back to
# per-image RM allocations for every pooled image (slideshow ~10x slower: 9-28 s per slide instead of ~2 s).
grep -aq 'multisample image pool: [0-9][0-9]* placed images' "$WORK/baseline_vram.nvmtl.log" || bad "baseline: MSAA image was NOT placed in the multisample pool (tiled block creation was discarded - per-image allocation regression)"
grep -aq 'system-memory spill REFUSED' "$WORK/baseline_vram.nvmtl.log" && bad "baseline: unexpected spill refusal in VRAM"
echo "== 2. single-sample render target under VRAM pressure never spills to system memory =="
rc=$(run_probe single_pressure "$WORK/rt_sysmem_probe")
echo "  rc=$rc  $(grep -aE 'fill|rt-single|cb status' "$WORK/single_pressure.out" | tail -6 | tr '\n' ' ')"
if [ "$rc" = 0 ]; then
    echo "  single-sample target rendered in VRAM - acceptable"
elif [ "$rc" = 3 ]; then
    echo "  single-sample target refused cleanly (nil) instead of spilling - acceptable"
    grep -aqE 'system-memory spill REFUSED|VRAM full' "$WORK/single_pressure.nvmtl.log" || bad "single_pressure: no clean-refusal marker in NVMTL log"
else
    bad "single_pressure: probe exit $rc (expected 0 rendered in VRAM or 3 refused cleanly)"
fi
no_fault single_pressure
echo "== 3. 8x MSAA under VRAM pressure (the crash2 shape) =="
rc=$(run_probe msaa_pressure "$WORK/msaa_sysmem_probe" 3 1)
echo "  rc=$rc  $(grep -aE 'fill|msaa |resolve |cb1 ' "$WORK/msaa_pressure.out" | tail -8 | tr '\n' ' ')"
if [ "$rc" = 0 ]; then
    echo "  MSAA target rendered in VRAM (exact-block/reclaim path won) - acceptable"
elif [ "$rc" = 3 ]; then
    echo "  MSAA target refused cleanly (nil) instead of spilling to system memory - acceptable"
    grep -aqE 'system-memory spill REFUSED|VRAM full' "$WORK/msaa_pressure.nvmtl.log" || bad "pressure: no clean-refusal marker in NVMTL log"
else
    bad "pressure: probe exit $rc (expected 0 rendered in VRAM or 3 refused cleanly)"
fi
no_fault msaa_pressure
echo "== plugin markers =="
PLUGIN=/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver
for marker in 'system-memory spill REFUSED' 'placement in a system-memory heap REFUSED' 'image page-off to system memory REFUSED'; do
    grep -aq "$marker" <(strings -a "$PLUGIN") || bad "installed plugin lacks marker: $marker"
done
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
