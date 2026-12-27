#!/bin/bash
# Host buffer-pool block sizing regression: the first pooled buffer (the 256-byte descriptor dummy made by the
# first pipeline, or an earlier Managed buffer's pooled shadow) sizes the first system-RAM pool block instead of the
# fixed 32 MiB steady-state block, and later blocks grow progressively (2x the largest block, at least 4x the request)
# instead of jumping to 32 MiB; pooled buffers still round-trip through a compute kernel.
# Modes: default (expects block #1 = 1 MiB), control NVMTL_POOL_FIRST_32M=1 (expects block #1 = 32 MiB),
# prebuf (1 MiB Managed buffer before the first pipeline: expects block #1 = 4 MiB),
# grow (five 256 KiB Managed buffers after the first pipeline: expects a later block of 2 MiB),
# grow_control NVMTL_POOL_GROW=0 (expects that later block to stay 32 MiB).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/pool_block_test"
SRC="$ROOT/scripts/pool_block_probe.m"
BIN="$WORK/pool_block_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
run_mode() { # tag expect_mib extra_env(optional, empty for none) -- args
    local tag=$1 expect_mib=$2 extra_env=$3; shift 3
    [ "${1:-}" = "--" ] && shift
    local log="$WORK/$tag.log"
    rm -f "$log"
    local out="$WORK/$tag.out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" $extra_env "$BIN" "$@" > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^PASS pooled-64KiB$' "$out" || bad "$tag 64KiB round trip did not pass"
    grep -q "buffer pool: block #1 mapped (${expect_mib} MiB" "$log" \
        || { bad "$tag missing 'block #1 mapped (${expect_mib} MiB' marker"; grep -a 'buffer pool: block' "$log" | head -3; }
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err" | head -5
    fi
}
run_mode default 1 ""
if grep -q 'the first buffer-pool block stays 32 MiB' "$WORK/default.log"; then bad "default run reports the fixed 32 MiB first block"; fi
run_mode control 32 NVMTL_POOL_FIRST_32M=1
grep -q 'the first buffer-pool block stays 32 MiB (NVMTL_POOL_FIRST_32M=1)' "$WORK/control.log" \
    || bad "control log missing NVMTL_POOL_FIRST_32M marker"
run_mode prebuf 4 "" -- prebuf
grep -q '^PASS prebuf-1MiB$' "$WORK/prebuf.out" || bad "prebuf 1 MiB buffer did not pass"
run_mode prebuf_control 32 NVMTL_POOL_FIRST_32M=1 -- prebuf
run_grow() { # tag expect_later_mib extra_env(optional)
    local tag=$1 later_mib=$2 extra_env=$3
    local log="$WORK/$tag.log" out="$WORK/$tag.out"
    rm -f "$log" "$out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" $extra_env "$BIN" grow > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^PASS grow-5x256KiB$' "$out" || bad "$tag grow round trip did not pass"
    grep -q 'buffer pool: block #1 mapped (1 MiB' "$log" || bad "$tag first block is not 1 MiB"
    grep -Eq "buffer pool: block #[0-9]+ mapped \(${later_mib} MiB" "$log" \
        || { bad "$tag missing later block (${later_mib} MiB) marker"; grep -a 'buffer pool: block' "$log" | head -4; }
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err" | head -5
    fi
}
run_grow grow 2 ""
grep -q 'later buffer-pool blocks grow from 2x the largest block' "$WORK/grow.log" || bad "grow log missing growth marker"
if grep -q 'buffer pool: block .* mapped (32 MiB' "$WORK/grow.log"; then bad "grow default mapped a 32 MiB buffer-pool block"; fi
run_grow grow_control 32 NVMTL_POOL_GROW=0
grep -q 'later buffer-pool blocks stay 32 MiB (NVMTL_POOL_GROW=0)' "$WORK/grow_control.log" || bad "grow_control log missing NVMTL_POOL_GROW=0 marker"
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
