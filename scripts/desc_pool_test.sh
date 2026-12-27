#!/bin/bash
# Descriptor-pool sizing regression: the first descriptor pool opens with 256 sets and later pools double up to 4096
# on demand (pool 0 is sized small instead of a fixed 4096 sets, ~20 MB host memory + ~40-50 ms on every process's
# first draw). desc_pool_probe records 1000 dispatches in one command buffer, each with a fresh binding (1000 live
# descriptor sets). NVK sizes pools by bytes (maxSets only pads alignment), so the 256-set pool 0 holds ~600 sets;
# 1000 dispatches reliably exceed it, so the default run must open pool 0 (256 sets) and then pool 1 (512 sets,
# 768 total), and all 64000 words must verify.
# Control: NVMTL_DESC_POOL_GROW=0 restores the fixed 4096-set pool 0 and must open no second pool.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/desc_pool_test"
SRC="$ROOT/scripts/desc_pool_probe.m"
BIN="$WORK/desc_pool_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
run_mode() { # tag extra_env
    local tag=$1 extra_env=$2
    local log="$WORK/$tag.log" out="$WORK/$tag.out"
    rm -f "$log" "$out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" $extra_env "$BIN" > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^PASS dispatches-1000$' "$out" || bad "$tag slice verification did not pass"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err" | head -5
    fi
}
run_mode default ""
grep -q 'descriptor pools start at 256 sets and double up to 4096 on demand (NVMTL_DESC_POOL_GROW=0 restores 4096)' "$WORK/default.log" \
    || bad "default log missing grow marker"
grep -q 'descriptor pool 0 opened with 256 sets' "$WORK/default.log" || bad "default pool 0 is not 256 sets"
grep -q 'descriptor pool 1 opened with 512 sets (768 total)' "$WORK/default.log" || bad "default pool 1 did not double to 512 sets"
run_mode control NVMTL_DESC_POOL_GROW=0
grep -q 'descriptor pools stay 4096 sets (NVMTL_DESC_POOL_GROW=0)' "$WORK/control.log" \
    || bad "control log missing NVMTL_DESC_POOL_GROW=0 marker"
grep -q 'descriptor pool 0 opened with 4096 sets' "$WORK/control.log" || bad "control pool 0 is not 4096 sets"
if grep -q 'descriptor pool 1 opened' "$WORK/control.log"; then bad "control opened a second descriptor pool"; fi
if grep -q 'descriptor pools start at 256 sets' "$WORK/control.log"; then bad "control log reports the adaptive grow marker"; fi
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
