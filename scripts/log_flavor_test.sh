#!/bin/bash
# Verify deployed NVMTLDriver plugin flavour markers and release log gate behaviour.
# Usage: bash scripts/log_flavor_test.sh [plugin-binary]
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
PLUGIN="${1:-/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver}"
TMPD="$ROOT/tmp/log_flavor_test"
mkdir -p "$RES" "$TMPD"
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }

[ -f "$PLUGIN" ] || { bad "plugin binary missing: $PLUGIN"; echo "RESULT FAIL"; exit 1; }
STR="$TMPD/strings.txt"
strings -a "$PLUGIN" > "$STR"
if grep -q 'NVMTL_FLAVOR=release' "$STR"; then ok "flavour marker release"; else bad "missing NVMTL_FLAVOR=release"; fi
if ! grep -q 'NVMTL_FLAVOR=dev' "$STR"; then ok "no dev flavour marker"; else bad "dev flavour marker present"; fi
if ! grep -q 'NVMTL_DEBUG=1' "$STR"; then ok "no NVMTL_DEBUG marker"; else bad "NVMTL_DEBUG marker present in release plugin"; fi
for pat in nvmtl-dump-request nvmtl-trace-request nvmtl-noseed nvmtl-passtime-request; do
    if ! grep -q -- "$pat" "$STR"; then ok "dev request absent: $pat"; else bad "dev request present: $pat"; fi
done
nm -gU "$PLUGIN" > "$TMPD/symbols.txt" 2>/dev/null || : > "$TMPD/symbols.txt"
if grep -q '_g_nvmtl_log_runtime$' "$TMPD/symbols.txt" || grep -q 'g_nvmtl_log_runtime' "$STR"; then
    ok "layered log gate symbol present"
else
    bad "layered log gate symbol missing"
fi

PROBE="$ROOT/tmp/mtlprobe"
if [ -x "$PROBE" ]; then
    rm -f "$TMPD/noenv.log" "$TMPD/env.log" "$TMPD/noenv.txt" "$TMPD/env.txt"
    env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH NVMTL_LOG_PATH="$TMPD/noenv.log" "$PROBE" > "$TMPD/noenv.txt" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && grep -q 'RESULT OK' "$TMPD/noenv.txt"; then ok "release probe without opt-in runs OK"; else bad "release probe without opt-in failed rc=$rc"; fi
    if [ ! -e "$TMPD/noenv.log" ]; then ok "no diagnostic log file without NVMTL_PROCESS_ENV=1"; else bad "release wrote diagnostic log without opt-in ($(wc -c < "$TMPD/noenv.log") bytes)"; fi
    NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$TMPD/env.log" "$PROBE" > "$TMPD/env.txt" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && grep -q 'RESULT OK' "$TMPD/env.txt"; then ok "release probe with opt-in runs OK"; else bad "release probe with opt-in failed rc=$rc"; fi
    if [ -s "$TMPD/env.log" ] && grep -q 'NVMTL:' "$TMPD/env.log"; then ok "diagnostic log works with NVMTL_PROCESS_ENV=1 ($(wc -l < "$TMPD/env.log") lines)"; else bad "opt-in diagnostic log empty/missing"; fi
else
    bad "probe missing: $PROBE"
fi
echo "SUMMARY pass=$PASS fail=$FAIL"
if [ "$FAIL" -eq 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
