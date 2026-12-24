#!/bin/bash
# test104 regression: NVRMLegacy must reject unvalidated NVA06F BIND engine types/param sizes locally instead of
# passing them to the 387 RM (test103 bindprobe caused a kernel panic in NvRmFree/clientClose).
# Uses an inflight marker so a panic on this probe stops a retry loop.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
MARK="$ROOT/auto/state/bind_guard_inflight"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
mkdir -p "$RES"
fail=0
echo "== installed NVRMLegacy guard markers =="
K=/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy
shasum -a 256 "$K" || fail=1
if codesign --verify --strict /Library/Extensions/NVRMLegacy.kext >/dev/null 2>&1; then echo "PASS: codesign"; else echo "FAIL: codesign"; fail=1; fi
strings -a "$K" > "$RES/nvrmlegacy-strings.txt" 2>/dev/null || true
if grep -F "control BIND rejected engineType" "$RES/nvrmlegacy-strings.txt" >/dev/null; then
  echo "PASS: installed NVRMLegacy has BIND engine guard marker"
else
  echo "FAIL: installed NVRMLegacy lacks BIND engine guard marker"; fail=1
fi
if [ -f "$MARK" ]; then
  echo "FAIL: previous bind_engine_guard_probe attempt did not complete (kernel panic?); skipping to avoid a panic loop"
  cat "$MARK" 2>/dev/null || true
  fail=1
else
  echo "attempt $(date '+%F %T')" > "$MARK"
  xcrun clang -arch x86_64 -I "$ROOT/src/ogkm-610.57.04/src/common/sdk/nvidia/inc" \
      -framework IOKit -framework CoreFoundation \
      -o "$ROOT/tmp/bind_engine_guard_probe" "$ROOT/scripts/bind_engine_guard_probe.c" > "$RES/bind_guard_build.txt" 2>&1 || { echo "FAIL: probe build"; cat "$RES/bind_guard_build.txt"; fail=1; }
  if [ "$fail" = 0 ]; then
    "$RUN_TIMEOUT" 30 "$ROOT/tmp/bind_engine_guard_probe" > "$RES/bind_guard_probe.txt" 2>&1
    rc=$?
    cat "$RES/bind_guard_probe.txt"
    if [ "$rc" = 0 ] && grep -q "^RESULT OK" "$RES/bind_guard_probe.txt" && grep -q "invalid BIND engineType 0x49 -> status 0x1f" "$RES/bind_guard_probe.txt" && grep -q "oversized BIND -> status 0x3a" "$RES/bind_guard_probe.txt"; then
      echo "PASS: invalid BIND engineType rejected locally (0x1f) and oversized params rejected (0x3a)"
      rm -f "$MARK"
    else
      echo "FAIL: bind guard probe rc=$rc"; fail=1
    fi
  else
    rm -f "$MARK"
  fi
fi
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
