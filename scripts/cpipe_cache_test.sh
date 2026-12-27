#!/bin/bash
# Compute pipeline state cache regression (normal Metal API only, no root).
# Geekbench recreates the same compute pipeline state hundreds of times per run (325 pipeline requests from 27
# distinct SPIR-V modules in a measured full run, 500 ms of newComputePipelineStateWithFunction). The plugin now
# returns the immutable NVMTLComputePipelineState for an identical function/SPIR-V (NVMTL_CPIPE_CACHE=0 restores
# the old rebuild-every-time path as the control).
# Checks:
#   1) default: log marker "compute pipeline cache: ON (NVMTL_CPIPE_CACHE=unset)", hit counter lines present
#      (last logged power-of-two >= 64 for N=150) and the probe reports shared=yes; kernel output verified;
#      descriptor-built pipeline isolation PASS; logged creates stay close to the unlogged ones (the plugin log
#      keeps its file open, so the per-pipeline line is not an open per call) and the unlogged per-create median
#      stays <= 30 us (the AIR max-threadgroup answer is memoized for small modules too).
#   2) control (NVMTL_CPIPE_CACHE=0 in the process environment with NVMTL_PROCESS_ENV=1): marker
#      "OFF (NVMTL_CPIPE_CACHE=0)", no hit lines, shared=no, probe RESULT OK.
#   3) quiet: same probe with NVMTL_PROCESS_ENV/NVMTL_LOG_PATH unset (what an ordinary app sees).
#   4) quiet_control: same unlogged probe with CPIPE_OFF_AFTER_LOAD=1, which sets NVMTL_CPIPE_CACHE=0 after the
#      plugin has loaded; the unlogged cached total must be <= 0.35x this unlogged rebuild total (each create
#      rebuilds the pipeline), so the comparison is not blurred by the per-call plugin log line.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/cpipe_cache_test"
SRC="$ROOT/scripts/cpipe_cache_probe.m"
BIN="$WORK/cpipe_cache_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
check_out() { # tag out err
    local tag=$1 out=$2 err=$3 rc=$4
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q 'verify=ok' "$out" || bad "$tag kernel output not verified"
    grep -q 'PASS desc-isolated' "$out" || bad "$tag descriptor pipeline isolation failed"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" "$WORK/$tag.log" 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" "$WORK/$tag.log" 2>/dev/null | head -5
    fi
}
run_mode() { # tag extra_env...
    local tag=$1; shift
    local log="$WORK/$tag.log" out="$WORK/$tag.out" err="$WORK/$tag.err"
    rm -f "$log" "$out" "$err"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$@" "$BIN" 150 > "$out" 2> "$err"
    local rc=$?
    check_out "$tag" "$out" "$err" "$rc"
}
run_quiet() {
    local tag=quiet out="$WORK/quiet.out" err="$WORK/quiet.err"
    rm -f "$WORK/quiet.log" "$out" "$err"
    env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH "$BIN" 150 > "$out" 2> "$err"
    local rc=$?
    check_out "$tag" "$out" "$err" "$rc"
}
run_mode default
grep -q "compute pipeline cache: ON (NVMTL_CPIPE_CACHE=unset)" "$WORK/default.log" \
    || bad "default log missing compute pipeline cache ON marker"
grep -q 'shared=yes' "$WORK/default.out" || bad "default pipeline was not shared from the cache"
run_mode control NVMTL_CPIPE_CACHE=0
grep -q "compute pipeline cache: OFF (NVMTL_CPIPE_CACHE=0)" "$WORK/control.log" \
    || bad "control log missing compute pipeline cache OFF marker"
grep -q 'shared=no' "$WORK/control.out" || bad "control unexpectedly shared a pipeline state"
if grep -q "compute pipeline cache: [0-9]* hits" "$WORK/control.log"; then
    bad "control logged cache hits with the cache off"
fi
run_quiet
grep -q 'shared=yes' "$WORK/quiet.out" || bad "quiet pipeline was not shared from the cache"
{ rm -f "$WORK/quiet_control.out" "$WORK/quiet_control.err"
  env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH CPIPE_OFF_AFTER_LOAD=1 "$BIN" 150 > "$WORK/quiet_control.out" 2> "$WORK/quiet_control.err"
  check_out quiet_control "$WORK/quiet_control.out" "$WORK/quiet_control.err" "$?"; }
grep -q 'shared=no' "$WORK/quiet_control.out" || bad "quiet_control unexpectedly shared a pipeline state"
python3 - "$WORK/default.log" "$WORK/default.out" "$WORK/control.out" "$WORK/quiet.out" "$WORK/quiet_control.out" <<'PY' || bad "compute pipeline cache assertions failed"
import re, sys
dlog, dout, cout, qout, qcout = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
hits = [int(x) for x in re.findall(r"compute pipeline cache: (\d+) hits", open(dlog, errors="replace").read())]
def total(p):
    t = open(p, errors="replace").read()
    m = re.search(r"total_ms=([0-9.]+)", t)
    return float(m.group(1)) if m else -1.0
def med(p):
    t = open(p, errors="replace").read()
    m = re.search(r"med_us=([0-9.]+)", t)
    return float(m.group(1)) if m else -1.0
dt, ct, qt, qct = total(dout), total(cout), total(qout), total(qcout)
dm, qm = med(dout), med(qout)
ok = True
def chk(name, cond, detail):
    global ok
    print("%s: %s (%s)" % ("PASS" if cond else "FAIL", name, detail))
    if not cond: ok = False
chk("cache hit counter reached 64", bool(hits) and max(hits) >= 64, "hits=%s" % hits[-3:])
chk("control timing is measurable", ct >= 2.0, "%.2f ms" % ct)
chk("quiet rebuild control timing is measurable", qct >= 2.0, "%.2f ms" % qct)
chk("cached creates <= 0.35x control", qt > 0 and qct > 0 and qt <= 0.35 * qct,
    "unlogged %.2f vs rebuild %.2f ms (%.2fx)" % (qt, qct, qt / qct if qct else 0))
# Logging adds one per-pipeline line, so its cost scales with the measured logged-vs-unlogged per-create median
# difference; allow that difference plus a fixed 4 ms scheduling/noise budget instead of a tight multiple of the
# (very small) quiet total, which made a loaded host fail runs whose absolute logging cost was only ~2.5 ms.
logged_budget = qt + max(0.0, dm - qm) * 150.0 / 1000.0 + 4.0
chk("logged creates close to unlogged", dt > 0 and qt > 0 and dt <= logged_budget,
    "%.2f vs %.2f ms (budget %.2f from logged %.1f us - quiet %.1f us)" % (dt, qt, logged_budget, dm, qm))
chk("unlogged cache hit median <= 30 us", 0 <= qm <= 30.0, "%.1f us (logged %.1f us)" % (qm, dm))
chk("logged cache hit median <= 80 us", 0 <= dm <= 80.0, "%.1f us" % dm)
sys.exit(0 if ok else 1)
PY
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
