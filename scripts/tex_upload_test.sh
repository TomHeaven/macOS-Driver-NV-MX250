#!/bin/bash
# Asynchronous texture upload regression (normal Metal API only, no root).
# replaceRegion used to submit a copy and drain the GPU before returning, so an app uploading many textures stalled
# once per upload. The plugin now copies the caller's bytes before returning into a pooled host staging buffer,
# submits the copy without waiting, and lets the reaper thread wait for its fence and return the staging buffer to
# the pool (NVMTL_ASYNC_TEX_UPLOAD=0 restores the old synchronous path as the control; WindowServer keeps it).
# Checks:
#   1) default: log marker "vk: async texture upload ON (NVMTL_ASYNC_TEX_UPLOAD=unset)", staging pool reuse lines
#      reach >=16 (the old async path allocated and freed a ~40 MB staging buffer per upload), 16 alternating 40 MB
#      replaceRegion calls are <=0.85x the control's total time and >=30 ms faster; readback sentinels, a compute
#      dispatch reading the texture right after an upload, a partial-region upload and upload-then-destroy all verify.
#   2) control (NVMTL_ASYNC_TEX_UPLOAD=0): "OFF (NVMTL_ASYNC_TEX_UPLOAD=0)" marker, no staging pool reuse, probe OK.
#   3) quiet: NVMTL_PROCESS_ENV/NVMTL_LOG_PATH unset (what an ordinary app sees): async is still on, functional
#      checks pass and total stays <=0.85x the control.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/tex_upload_test"
SRC="$ROOT/scripts/tex_upload_probe.m"
BIN="$WORK/tex_upload_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
val() { awk -v k="$2" '{ for (i=1;i<=NF;i++) { split($i,a,"="); if (a[1]==k) v=a[2] } } END { print v }' "$1"; }
check_out() { # tag out err rc
    local tag=$1 out=$2 err=$3 rc=$4
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    for p in texalt-sentinels compute-read-after-upload partial-region-upload upload-destroy; do
        grep -q "^PASS $p\$" "$out" || bad "$tag $p did not pass"
    done
    grep -q 'verify_bad=0' "$out" || bad "$tag sentinel verify_bad not 0"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" "$WORK/$tag.log" 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" "$WORK/$tag.log" 2>/dev/null | head -5
    fi
}
run_mode() { # tag extra_env...
    local tag=$1; shift
    local log="$WORK/$tag.log" out="$WORK/$tag.out" err="$WORK/$tag.err"
    rm -f "$log" "$out" "$err"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$@" "$BIN" > "$out" 2> "$err"
    local rc=$?
    check_out "$tag" "$out" "$err" "$rc"
}
run_quiet() {
    local tag=quiet out="$WORK/quiet.out" err="$WORK/quiet.err"
    rm -f "$WORK/quiet.log" "$out" "$err"
    env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH "$BIN" > "$out" 2> "$err"
    local rc=$?
    check_out "$tag" "$out" "$err" "$rc"
}
run_mode default
grep -q "vk: async texture upload ON (NVMTL_ASYNC_TEX_UPLOAD=unset)" "$WORK/default.log" \
    || bad "default log missing async texture upload ON (unset) marker"
reuses=$(grep -ao "([0-9]* reused," "$WORK/default.log" | tr -dc '0-9\n' | sort -n | tail -1)
[ -n "${reuses:-}" ] && [ "${reuses:-0}" -ge 16 ] || bad "default log: staging pool reuse count ${reuses:-none} < 16 (pool not recycling)"
grep -aq "texture upload staging pool: created a" "$WORK/default.log" || bad "default log missing staging pool create line"
run_mode control NVMTL_ASYNC_TEX_UPLOAD=0
grep -q "vk: async texture upload OFF (NVMTL_ASYNC_TEX_UPLOAD=0)" "$WORK/control.log" \
    || bad "control log missing async texture upload OFF marker"
if grep -aq "texture upload staging pool:" "$WORK/control.log"; then
    bad "control log used the async staging pool with the flag off"
fi
run_quiet
[ -f "$WORK/control.out" ] && [ -f "$WORK/default.out" ] && [ -f "$WORK/quiet.out" ] || bad "missing run outputs"
if [ -f "$WORK/control.out" ] && [ -f "$WORK/default.out" ] && [ -f "$WORK/quiet.out" ]; then
python3 - "$WORK/default.out" "$WORK/control.out" "$WORK/quiet.out" <<'PY' || bad "async texture upload timing assertions failed"
import re, sys
def total(p):
    t = open(p, errors="replace").read()
    m = re.search(r"TEXALT total_ms=([0-9.]+) ", t)
    return float(m.group(1)) if m else -1.0
def last8(p):
    t = open(p, errors="replace").read()
    m = re.search(r"last8_avg_ms=([0-9.]+)", t)
    return float(m.group(1)) if m else -1.0
dt, ct, qt = total(sys.argv[1]), total(sys.argv[2]), total(sys.argv[3])
dl, cl, ql = last8(sys.argv[1]), last8(sys.argv[2]), last8(sys.argv[3])
print("TIMING texalt40 total default=%.2f ms control=%.2f ms quiet=%.2f ms (ratio %.2fx, quiet %.2fx); last8 default=%.2f control=%.2f quiet=%.2f"
      % (dt, ct, qt, dt / ct if ct > 0 else 0, qt / ct if ct > 0 else 0, dl, cl, ql))
if not (ct > 0 and dt > 0 and qt > 0):
    print("FAIL: missing TEXALT timings"); raise SystemExit(1)
if not (dt <= 0.85 * ct and (ct - dt) >= 30.0):
    print("FAIL: default async uploads not <=0.85x control or <30 ms faster"); raise SystemExit(1)
if not (qt <= 0.85 * ct):
    print("FAIL: quiet (ordinary app) async uploads not <=0.85x control"); raise SystemExit(1)
if not (dl <= 0.85 * cl and dl <= 19.0):
    print("FAIL: default steady-state upload not faster or still >19 ms"); raise SystemExit(1)
PY
fi
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
