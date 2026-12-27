#!/bin/bash
# Compute encoder threadgroup-memory / variant-key regression (normal Metal API only, no root).
# The plugin stores threadgroup lengths in a plain array (nvmtl_tgmem) instead of an NSMutableDictionary keyed by
# @(i).stringValue, and keys threadgroup-only specialization variants by a few bytes instead of NSJSONSerialization
# on the first dispatch of every encoder. Checks:
#   1) default: functional PASS for threadgroup-memory kernels at three distinct lengths (translated variants), a
#      cached length, clearing the length to 0 (plain kernel) and an out-of-range index 40; the log shows variants
#      were built and the out-of-range index was logged as IGNORED; no driver fault.
#   2) quiet (no NVMTL_PROCESS_ENV/log, what an ordinary app sees): same functional PASS, and the Geekbench-like
#      encoder loop's host cost is down to the array level: mean setThreadgroupMemoryLength <= 3 us (was ~12 us)
#      and mean dispatchThreadgroups (which includes the per-encoder variant lookup) <= 26 us (was ~38 us).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/cenc_tgmem_test"
SRC="$ROOT/scripts/cenc_tgmem_probe.m"
BIN="$WORK/cenc_tgmem_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
check_out() { # tag out err rc
    local tag=$1 out=$2 err=$3 rc=$4
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    for p in "threadgroup-memory results" tgmem-clear-plain tgmem-oob-index loop-result; do
        grep -q "^PASS $p\$" "$out" || bad "$tag $p did not pass"
    done
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" "$WORK/$tag.log" 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" "$WORK/$tag.log" 2>/dev/null | head -5
    fi
}

# default (logged): functional + variant build + out-of-range ignore marker
rm -f "$WORK/default.log" "$WORK/default.out" "$WORK/default.err"
env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$WORK/default.log" "$BIN" 300 > "$WORK/default.out" 2> "$WORK/default.err"
rc=$?
check_out default "$WORK/default.out" "$WORK/default.err" "$rc"
nvar=$(grep -ac "compute pixel sampler variant built: tgprobe" "$WORK/default.log" || true)
[ "$nvar" -ge 2 ] || bad "default log: expected >=2 translated tgprobe variants (distinct threadgroup lengths), got $nvar"
grep -aq "compute setThreadgroupMemoryLength: index 40 is outside 0..31 — IGNORED" "$WORK/default.log" \
    || bad "default log missing out-of-range threadgroup index IGNORED line"

# quiet (ordinary app): the host-cost assertions
rm -f "$WORK/quiet.log" "$WORK/quiet.out" "$WORK/quiet.err"
env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH "$BIN" 1200 > "$WORK/quiet.out" 2> "$WORK/quiet.err"
rc=$?
check_out quiet "$WORK/quiet.out" "$WORK/quiet.err" "$rc"
python3 - "$WORK/quiet.out" <<'PY' || bad "threadgroup-memory host-cost assertions failed"
import re, sys
t = open(sys.argv[1], errors="replace").read()
m = re.search(r"LOOP n=\d+ .*tgmem_mean_us=([0-9.]+) dispatch_mean_us=([0-9.]+)", t)
assert m, "LOOP line missing"
tg, dp = float(m.group(1)), float(m.group(2))
print("quiet loop: tgmem_mean_us=%.2f dispatch_mean_us=%.2f" % (tg, dp))
assert tg <= 3.0, "setThreadgroupMemoryLength mean %.2f us > 3.0 us (dictionary path?)" % tg
assert dp <= 26.0, "dispatchThreadgroups mean %.2f us > 26.0 us (JSON variant key path?)" % dp
PY

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; else echo "RESULT FAIL"; fi
exit $FAIL
