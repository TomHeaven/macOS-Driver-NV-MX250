#!/bin/bash
# Regression for the 2026-12-23 hostmem_probe kernel panic (NVOS02 OS descriptor path).
# Verifies the installed NVRMLegacy has the hostmem fix, host import alloc/free succeeds without panic,
# then runs mtlprobe sanity.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
echo "== installed NVRMLegacy =="
shasum -a 256 /Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy || fail=1
if codesign --verify --strict /Library/Extensions/NVRMLegacy.kext; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi
echo "== hostmem_probe (NVOS02 OS descriptor) =="
MARK="$ROOT/auto/state/hostmem_probe_inflight"
if [ -f "$MARK" ]; then
  echo "FAIL: previous hostmem_probe attempt did not complete (kernel panic?); skipping this time to avoid a panic loop"
  cat "$MARK" 2>/dev/null || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1
else
  echo "attempt $(date '+%F %T')" > "$MARK"
  "$RUN_TIMEOUT" 60 "$ROOT/tmp/hostmem_probe" > "$RES/hostmem_probe.txt" 2>&1 || { echo "FAIL: hostmem_probe rc=$?"; fail=1; }
  mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || true
  cat "$RES/hostmem_probe.txt"
  if grep -q "^RESULT OK" "$RES/hostmem_probe.txt"; then echo "hostmem_probe: RESULT OK"; else echo "FAIL: hostmem_probe did not pass"; fail=1; fi
fi
echo "== mtlprobe sanity =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
  rm -f "$RES/nvmtl-probe.log"
  NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
    "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
  if grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
else
  echo "FAIL: tmp/mtlprobe missing"; fail=1
fi
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
