#!/bin/bash
# Indirect compute regression (normal Metal API only, no root).
# Covers the compute indirect surface the plugin carries:
#   1) dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup: with the grid on the CPU
#      (offset 0 and 4), written by a GPU kernel in the same encoder, and a zero grid (nothing runs)
#   2) direct dispatchThreads:threadsPerThreadgroup: with a non-multiple grid (reference for the ICB path)
#   3) MTLIndirectCommandBuffer CPU-recorded compute commands through executeCommandsInBuffer:withRange:
#      - per-command kernel buffers (inheritBuffers=NO) and resetWithRange
#      - buffers bound on the encoder with inheritBuffers=YES
#      - concurrentDispatchThreads: non-multiple grid must not run threads outside the grid
#      - per-command setThreadgroupMemoryLength:atIndex: for a [[threadgroup(0)]] kernel (two lengths)
#   4) executeCommandsInBuffer:indirectBuffer:indirectBufferOffset: with the execution range on the CPU (offset 8)
#      and written by a GPU kernel (offset 8): only commands inside the range run
# Checks:
#   1) logged run: probe RESULT OK with all 11 cases PASS, no "dynamic threadgroup memory is not wired" ignore
#      marker, at least two tgprobe variants built from the ICB threadgroup lengths, replay/range log lines,
#      no translation failure, no NVK error, no driver fault.
#   2) quiet run (ordinary app env): probe RESULT OK with all 11 cases PASS, no driver fault.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/indirect_compute_test"
SRC="$ROOT/scripts/indirect_compute_probe.m"
BIN="$WORK/indirect_compute_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc \
    -framework Foundation -framework Metal -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
[ -s "$WORK/build.err" ] && { echo "FAIL: probe build warnings"; cat "$WORK/build.err"; FAIL=1; }

CASES="indirect_grid_cpu_off0 indirect_grid_cpu_off4 indirect_grid_gpu indirect_grid_zero direct_threads icb_threadgroups icb_inherit_buffers icb_threads icb_tgmem icb_range_cpu icb_range_gpu"

check_probe() { # tag out err rc log
    local tag=$1 out=$2 err=$3 rc=$4 log=$5
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^SUMMARY pass=11 fail=0$' "$out" || bad "$tag SUMMARY not pass=11 fail=0"
    for c in $CASES; do
        grep -q "^CASE $c status=PASS " "$out" || bad "$tag case $c did not pass"
    done
    if grep -q '^CASE .* status=FAIL' "$out"; then bad "$tag reported a FAIL case"; fi
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|panicked at' "$err" "$log" 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|panicked at' "$err" "$log" 2>/dev/null | head -5
    fi
}

# 1) logged run: functional + variant / replay evidence
LOG="$WORK/default.log" OUT="$WORK/default.out" ERR="$WORK/default.err"
rm -f "$LOG" "$OUT" "$ERR"
env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$LOG" \
    "$ROOT/auto/bin/run_timeout.py" 180 "$BIN" > "$OUT" 2> "$ERR"
check_probe default "$OUT" "$ERR" "$?" "$LOG"
if grep -aq "dynamic threadgroup memory is not wired" "$LOG"; then
    bad "default log still has the ignored setThreadgroupMemoryLength marker"; grep -a "dynamic threadgroup memory is not wired" "$LOG" | head -3
fi
nvar=$(grep -ac "compute pixel sampler variant built: tgprobe" "$LOG" || true)
[ "$nvar" -ge 2 ] || bad "default log: expected >=2 tgprobe variants from the ICB threadgroup lengths, got $nvar"
grep -aq "compute executeCommandsInBuffer: replayed " "$LOG" || bad "default log missing ICB replay line"
grep -aq "compute executeCommandsInBuffer:indirectBuffer: " "$LOG" || bad "default log missing ICB indirectBuffer range line"
if grep -aq "FAILED" "$LOG"; then bad "default log has a translation failure"; grep -a "FAILED" "$LOG" | head -5; fi
if grep -aqE "nvk-reason: [EW] |Internal compiler error in NAK|device lost" "$LOG"; then
    bad "default log has an NVK error or device loss"; grep -aE "nvk-reason: [EW] |Internal compiler error in NAK|device lost" "$LOG" | head -5
fi

# 2) quiet run: ordinary app path
rm -f "$WORK/quiet.log" "$WORK/quiet.out" "$WORK/quiet.err"
env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH \
    "$ROOT/auto/bin/run_timeout.py" 180 "$BIN" > "$WORK/quiet.out" 2> "$WORK/quiet.err"
check_probe quiet "$WORK/quiet.out" "$WORK/quiet.err" "$?" "$WORK/quiet.log"

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
