#!/bin/bash
# Managed-buffer shadow regression: a 32 MiB (> 4 MiB, driver-owned imported host pages) and a 64 KiB (pooled)
# Managed buffer round trip through a compute kernel, with an A/B control that forces the old system-memory shadow
# path (NVMTL_NO_HOST_SHADOW=1). Verifies correctness in both modes, that the default path uses the imported pages,
# and that the old path is still available as a fallback.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/managed_shadow_test"
SRC="$ROOT/scripts/managed_shadow_probe.m"
BIN="$WORK/managed_shadow_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
run_mode() { # tag extra_env...
    local tag=$1; shift
    local log="$WORK/$tag.log"
    rm -f "$log"
    local out="$WORK/$tag.out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$@" "$BIN" > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^PASS managed-32MiB$' "$out" || bad "$tag 32MiB round trip did not pass"
    grep -q '^PASS managed-64KiB$' "$out" || bad "$tag 64KiB round trip did not pass"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err" | head -5
    fi
}
run_mode default
grep -q 'driver-owned host pages imported for a 33554432-byte buffer' "$WORK/default.log" \
    || { bad "default log missing imported-shadow marker"; grep -a 'driver-owned host pages' "$WORK/default.log" | head -3; }
run_mode control NVMTL_NO_HOST_SHADOW=1
grep -q 'managed buffer shadows use the system-memory allocation' "$WORK/control.log" \
    || bad "control log missing NVMTL_NO_HOST_SHADOW marker"
if grep -q 'driver-owned host pages imported' "$WORK/control.log"; then
    bad "control run still used imported shadows"
fi
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
