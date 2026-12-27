#!/bin/bash
# test174: layered regression runner for the installed legacy-RM NVIDIA stack (s6 test/build efficiency).
#
# Routine rounds used to repeat the same hand-written JOB_TEST_CMD list. The suite is split into tiers
# with clear cost/coverage so routine rounds can run the fast tier while milestone rounds run full:
#   fast   (~1 min):   status/docs consistency, session-safe core probes + leak check, Geekbench Face
#                      Detection (valid=1), MSAA system-memory fault regression.
#   compat (~1 min):   Metal 3 features (binary archive / dynamic library / visible function table),
#                      indirect compute (ICB concurrentDispatchThreads), MPS/AIR 42-case corpus.
#   stress (~2-3 min): pool idle reaper, local + cross-process VRAM pressure reclaim, core long-soak
#                      stress, concurrent lifecycle + abnormal-exit cleanup (SIGKILL/SIGTERM).
#   power  (~45 s):    read-only idle GPU temperature (NVAccel TSENS, no root), post-mtlprobe
#                      temperature, PreventSystemSleep / PM-hook / kernel-fault snapshot via
#                      scripts/powercheck.py (never triggers S3).
#   perf   (~3-6 min): repeat3 median benchmark (`--devices` default 1, `--repeat 3 --settle 10`)
#                      with schema/validity/median-score/elapsed/GPU-temperature/fault assertions.
#   full = power + fast + compat + stress + perf (power runs first to capture the idle temperature
#          before the load tests; one RESULT OK for all tiers).
#
# usage: regression_tiers_test.sh [--tier fast|compat|stress|power|perf|full] [--tag NAME]
#                                 [--devices 1|1,0] [--repeat N] [--settle SECONDS] [--list]
# Env:   RES=<result dir> (the step summary tsv is copied there when writable),
#        PERF_MIN_SCORE (default 27000 for device 1),
#        PERF_MAX_ELAPSED_MEDIAN (default 80 s).
# Each step runs under auto/bin/run_timeout.py with a per-step timeout; a failing step marks the tier
# FAIL and the runner continues so one pass captures every failure. Release-safe, test-only: no build,
# install, reboot, sudo, network, TCC or GUI automation.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
WORK="$ROOT/tmp/regression_tiers"
mkdir -p "$WORK"

TIER="fast"
TAG="tiers_$(date +%Y%m%d_%H%M%S)"
DEVICES="1"
REPEAT=3
SETTLE=10
LIST_ONLY=0

usage() {
    echo "usage: regression_tiers_test.sh [--tier fast|compat|stress|power|perf|full] [--tag NAME]" \
         "[--devices 1|1,0] [--repeat N] [--settle SEC] [--list]" >&2
    exit 2
}
while [ $# -gt 0 ]; do
    case "$1" in
        --tier) TIER="${2:?}"; shift 2 ;;
        --tag) TAG="${2:?}"; shift 2 ;;
        --devices) DEVICES="${2:?}"; shift 2 ;;
        --repeat) REPEAT="${2:?}"; shift 2 ;;
        --settle) SETTLE="${2:?}"; shift 2 ;;
        --list) LIST_ONLY=1; shift 1 ;;
        *) usage ;;
    esac
done
case "$TIER" in fast|compat|stress|power|perf|full) ;; *) usage ;; esac
case "$DEVICES" in
    1|0|1,0|0,1) ;;
    *) echo "FAIL: --devices must be 0, 1, 0,1 or 1,0"; exit 2 ;;
esac
case "$REPEAT" in ''|*[!0-9]*) echo "FAIL: --repeat must be an integer 1..10"; exit 2 ;; esac
[ "$REPEAT" -ge 1 ] && [ "$REPEAT" -le 10 ] || { echo "FAIL: --repeat out of range 1..10"; exit 2; }
case "$SETTLE" in ''|*[!0-9]*) echo "FAIL: --settle must be a non-negative integer"; exit 2 ;; esac
[ -x "$ROOT/auto/bin/run_timeout.py" ] || { echo "FAIL: missing auto/bin/run_timeout.py"; exit 1; }
[ -d "$ROOT/scripts" ] || { echo "FAIL: missing scripts dir"; exit 1; }

# Forward declaration for --list (does not touch the system).
list_plan() {
    echo "tier fast:   status_docs_test.sh core_regression_test.sh face_detection_test.sh msaa_sysmem_fault_test.sh"
    echo "tier compat: metal3_features_test.sh indirect_compute_test.sh mps_corpus_test.sh"
    echo "tier stress: pool_idle_test.sh pressure_reclaim_test.sh xproc_reclaim_test.sh core_stress_test.sh lifecycle_stress_test.sh"
    echo "tier power:  powercheck.py (read-only idle/post-load temperature + power/sleep-readiness snapshot)"
    echo "tier perf:   metal_perf_bench.sh --devices $DEVICES --repeat $REPEAT --settle $SETTLE --tag ${TAG}_perf + assertions"
    echo "tier full:   power -> fast -> compat -> stress -> perf"
}
if [ "$LIST_ONLY" = 1 ]; then
    list_plan
    exit 0
fi

RECORD_FILE="$WORK/${TAG}_tiers.tsv"
: > "$RECORD_FILE"
PASS_N=0
FAIL_N=0
FAILED=""

record() {  # tier name rc seconds
    local tier=$1 name=$2 rc=$3 dt=$4
    printf '%s\t%s\t%s\t%s\n' "$tier" "$name" "$rc" "$dt" >> "$RECORD_FILE"
    if [ "$rc" = 0 ]; then
        PASS_N=$((PASS_N + 1))
        echo "[$tier] STEP PASS $name ${dt}s"
    else
        FAIL_N=$((FAIL_N + 1))
        FAILED="${FAILED:+$FAILED }$tier/$name(rc=$rc)"
        echo "[$tier] STEP FAIL $name rc=$rc ${dt}s"
    fi
}

run_step() {  # tier name timeout command...
    local tier=$1 name=$2 to=$3
    shift 3
    local t0 t1 rc dt
    echo "== [$tier] $name =="
    t0=$(date +%s)
    /usr/bin/python3 "$RUN_TIMEOUT" "$to" "$@"
    rc=$?
    t1=$(date +%s)
    dt=$((t1 - t0))
    record "$tier" "$name" "$rc" "$dt"
}

tier_fast() {
    run_step fast status_docs_test.sh 180 bash "$ROOT/scripts/status_docs_test.sh"
    run_step fast core_regression_test.sh 300 bash "$ROOT/scripts/core_regression_test.sh"
    run_step fast face_detection_test.sh 300 bash "$ROOT/scripts/face_detection_test.sh"
    run_step fast msaa_sysmem_fault_test.sh 300 bash "$ROOT/scripts/msaa_sysmem_fault_test.sh"
}

tier_compat() {
    run_step compat metal3_features_test.sh 300 bash "$ROOT/scripts/metal3_features_test.sh"
    run_step compat indirect_compute_test.sh 300 bash "$ROOT/scripts/indirect_compute_test.sh"
    run_step compat mps_corpus_test.sh 420 bash "$ROOT/scripts/mps_corpus_test.sh"
}

tier_stress() {
    run_step stress pool_idle_test.sh 300 bash "$ROOT/scripts/pool_idle_test.sh"
    run_step stress pressure_reclaim_test.sh 300 bash "$ROOT/scripts/pressure_reclaim_test.sh"
    run_step stress xproc_reclaim_test.sh 360 bash "$ROOT/scripts/xproc_reclaim_test.sh"
    run_step stress core_stress_test.sh 360 bash "$ROOT/scripts/core_stress_test.sh"
    run_step stress lifecycle_stress_test.sh 360 bash "$ROOT/scripts/lifecycle_stress_test.sh"
}

tier_power() {
    local pdir="${RES:-$WORK/powercheck_${TAG}}/powercheck"
    mkdir -p "$pdir"
    if [ ! -x "$ROOT/tmp/mtlprobe" ]; then
        echo "== [power] building tmp/mtlprobe =="
        if xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
                -framework IOSurface -o "$ROOT/tmp/mtlprobe" "$ROOT/scripts/mtlprobe.m"; then
            :
        else
            record power mtlprobe_build 1 0
            return
        fi
    fi
    run_step power powercheck.py 200 /usr/bin/python3 "$ROOT/scripts/powercheck.py" \
        "$pdir" "$ROOT/tmp/mtlprobe" "$RUN_TIMEOUT"
}

check_perf_summary() {  # summary devs_csv repeat bench_dir ptag min_score max_elapsed
    /usr/bin/python3 - "$@" <<'PY'
import json, os, re, statistics, sys
summary, devs_csv, repeat, bench_dir, ptag, min_score, max_elapsed = sys.argv[1:8]
repeat = int(repeat)
min_score = float(min_score)
max_elapsed = float(max_elapsed)
devs = [d for d in devs_csv.split(",") if d]
try:
    d = json.load(open(summary, encoding="utf-8"))
except Exception as e:
    print("PERF ASSERT FAIL: cannot read %s: %s" % (summary, e))
    sys.exit(1)
a = d.get("aggregate") or {}
fails = []
for dev in devs:
    runs = (d.get("runs") or {}).get(dev) or []
    if len(runs) != repeat:
        fails.append("dev%s runs=%d != %d" % (dev, len(runs), repeat))
    agg = a.get(dev) or {}
    if agg.get("valid") != 1:
        fails.append("dev%s aggregate valid=%r" % (dev, agg.get("valid")))
    wl = agg.get("workloads") or []
    if len(wl) != 8 or any(w.get("valid") != 1 for w in wl):
        fails.append("dev%s workloads valid mismatch (%d workloads)" % (dev, len(wl)))
    if dev == "1" and float(agg.get("score") or 0) < min_score:
        fails.append("dev%s median score %s < %.0f" % (dev, agg.get("score"), min_score))
    el = [float(r.get("elapsed_s")) for r in runs]
    if not el or statistics.median(el) > max_elapsed:
        fails.append("dev%s elapsed median %s > %.0f" % (dev, el, max_elapsed))
    temps = []
    for r in runs:
        t = ((r.get("environment") or {}).get("gpu_temp_c"))
        if not isinstance(t, int) or not (15 <= t <= 95):
            fails.append("dev%s run%s gpu_temp_c=%r (expected 15..95 from NVAccel ioreg)" % (dev, r.get("run"), t))
        else:
            temps.append(t)
    ss = agg.get("score_stats") or {}
    print("PERF dev%s: median=%s cv=%s%% range=%s%% noise_ok=%r elapsed=%s factory_sum=%s gpu_temp_c=%s" % (
        dev, agg.get("score"), ss.get("cv_pct"), ss.get("range_pct"), agg.get("noise_ok"),
        el, (agg.get("factory_sum") or {}).get("median"), temps))
fault_pat = re.compile(rb"VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|panicked at")
scanned = 0
if os.path.isdir(bench_dir):
    for fn in sorted(os.listdir(bench_dir)):
        if fn.startswith(ptag + "_") and (fn.endswith(".log") or fn.endswith(".err")):
            scanned += 1
            data = open(os.path.join(bench_dir, fn), "rb").read()
            m = fault_pat.search(data)
            if m:
                fails.append("fault marker %r in %s" % (m.group(0).decode("utf-8", "replace"), fn))
if scanned == 0:
    fails.append("no perf log/err files scanned for tag %s" % ptag)
print("PERF scanned %d log/err files for faults" % scanned)
if fails:
    print("PERF ASSERT FAIL: " + "; ".join(fails))
    sys.exit(1)
print("PERF ASSERT OK")
PY
}

tier_perf() {
    local ptag="${TAG}_perf"
    local bench_dir="$ROOT/tmp/metal_perf_bench"
    local t0 t1 dt rc
    echo "== [perf] metal_perf_bench --devices $DEVICES --repeat $REPEAT --settle $SETTLE --tag $ptag =="
    t0=$(date +%s)
    /usr/bin/python3 "$RUN_TIMEOUT" 1500 bash "$ROOT/scripts/metal_perf_bench.sh" \
        --devices "$DEVICES" --repeat "$REPEAT" --settle "$SETTLE" --tag "$ptag"
    rc=$?
    if [ "$rc" = 0 ]; then
        check_perf_summary "$bench_dir/${ptag}_summary.json" "$DEVICES" "$REPEAT" \
            "$bench_dir" "$ptag" "${PERF_MIN_SCORE:-27000}" "${PERF_MAX_ELAPSED_MEDIAN:-80}"
        rc=$?
    fi
    t1=$(date +%s)
    dt=$((t1 - t0))
    record perf "metal_perf_bench_${ptag}" "$rc" "$dt"
}

echo "== regression tiers: tier=$TIER tag=$TAG devices=$DEVICES repeat=$REPEAT settle=$SETTLE =="
t0=$(date +%s)
case "$TIER" in
    fast) tier_fast ;;
    compat) tier_compat ;;
    stress) tier_stress ;;
    power) tier_power ;;
    perf) tier_perf ;;
    full)
        tier_power
        tier_fast
        tier_compat
        tier_stress
        tier_perf
        ;;
esac
t1=$(date +%s)
TOTAL_DT=$((t1 - t0))

echo "== regression tiers summary (tier=$TIER tag=$TAG) =="
while IFS=$'\t' read -r t n rc dt; do
    printf '  %-7s %-32s rc=%-3s %ss\n' "$t" "$n" "$rc" "$dt"
done < "$RECORD_FILE"
echo "steps: $PASS_N passed, $FAIL_N failed, ${TOTAL_DT}s total"
if [ -n "${RES:-}" ] && [ -d "$RES" ] && [ -w "$RES" ]; then
    cp "$RECORD_FILE" "$RES/regression_tiers_${TAG}.tsv" 2>/dev/null || true
fi
if [ "$FAIL_N" = 0 ]; then
    echo "RESULT OK"
    exit 0
fi
echo "RESULT FAIL: $FAILED"
exit 1
