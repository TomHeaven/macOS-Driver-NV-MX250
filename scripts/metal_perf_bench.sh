#!/bin/bash
# Geekbench 4 Metal compute performance benchmark for the Intel iGPU (device 0) and the NVMTL/NVK
# MX250 (device 1). Runs the full Metal Compute suite (or a comma-separated workload subset), parses
# every workload score/runtime, compares MX250 against Intel when both are requested, and writes a
# machine-readable summary for the automation loop.
#
# usage: metal_perf_bench.sh [--devices 0,1] [--workloads all|203,210,...] [--tag NAME]
#                            [--repeat N] [--dispatch-time] [--cache-mode keep|clear]
#                            [--noise-threshold PCT] [--require-noise] [--settle SECONDS]
# Options:
#   --repeat N          run the requested suite N times per device (default 1). Per-run files are
#                       <tag>_r<K>_dev<D>_*; N=1 keeps the historical <tag>_dev<D>_* names.
#   --dispatch-time     device 1 only: set NVMTL_DISPATCH_TIME=1 and capture the plugin's
#                       $TMPDIR/nvmtl-disptime-<pid>.log into <base>_dev1.disptime.log and
#                       <base>_dev1_dispatch.json (per-kernel GPU-time statistics).
#   --cache-mode M      keep (default: normal Mesa shader cache dir) or clear (fresh empty
#                       MESA_SHADER_CACHE_DIR before every run -> cold-cache control).
#   --noise-threshold P total-score spread threshold in percent (default 5.0): range_pct <= P
#                       marks noise_ok=true in the aggregate.
#   --require-noise     exit nonzero when repeat>1 and noise_ok is false (default: report only).
#   --settle SECONDS    sleep between repeated runs (default 0) to let thermal/background load
#                       recover; recorded as settle_s in the summary.
# Output: tmp/metal_perf_bench/<tag>_*.gb4, <tag>_*.nvmtl.log, <tag>_summary.json (schema 2:
#         intel/nvmtl medians + comparison for compatibility, plus runs/aggregate/outliers/env).
#         Each run also records an environment snapshot (loadavg, pmset therm / thermal level,
#         power source, top CPU processes, Mesa cache files/bytes, and GPU temperature read from
#         the NVAccel TSENS Temperature(C) ioreg property, readable without root; null if absent).
# Exit: 0 + "RESULT OK" when all requested runs are valid and free of translation/device-loss errors.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GB="$ROOT/tmp/gb4clitest/geekbench_x86_64"
WORK="$ROOT/tmp/metal_perf_bench"
DEVICES="0,1"
WORKLOADS="all"
TAG="$(date +%Y%m%d_%H%M%S)"
REPEAT=1
DISPATCH_TIME=0
CACHE_MODE="keep"
NOISE_THRESHOLD=5.0
REQUIRE_NOISE=0
SETTLE=0
usage() {
    echo "usage: metal_perf_bench.sh [--devices 0,1] [--workloads all|203,210] [--tag NAME] [--repeat N]" \
         "[--dispatch-time] [--cache-mode keep|clear] [--noise-threshold PCT] [--require-noise] [--settle SEC]" >&2
    exit 2
}
while [ $# -gt 0 ]; do
    case "$1" in
        --devices) DEVICES="${2:?}"; shift 2 ;;
        --workloads) WORKLOADS="${2:?}"; shift 2 ;;
        --tag) TAG="${2:?}"; shift 2 ;;
        --repeat) REPEAT="${2:?}"; shift 2 ;;
        --dispatch-time) DISPATCH_TIME=1; shift 1 ;;
        --cache-mode) CACHE_MODE="${2:?}"; shift 2 ;;
        --noise-threshold) NOISE_THRESHOLD="${2:?}"; shift 2 ;;
        --require-noise) REQUIRE_NOISE=1; shift 1 ;;
        --settle) SETTLE="${2:?}"; shift 2 ;;
        *) usage ;;
    esac
done
case "$REPEAT" in ''|*[!0-9]*) echo "FAIL: --repeat must be an integer 1..10"; exit 2 ;; esac
[ "$REPEAT" -ge 1 ] && [ "$REPEAT" -le 10 ] || { echo "FAIL: --repeat out of range 1..10"; exit 2; }
case "$SETTLE" in ''|*[!0-9]*) echo "FAIL: --settle must be a non-negative integer"; exit 2 ;; esac
case "$CACHE_MODE" in keep|clear) ;; *) echo "FAIL: --cache-mode must be keep or clear"; exit 2 ;; esac
case "$NOISE_THRESHOLD" in ''|*[!0-9.]*) echo "FAIL: --noise-threshold must be a number"; exit 2 ;; esac
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -x "$GB" ] || { echo "FAIL: missing Geekbench CLI $GB"; exit 1; }
[ -x "$ROOT/auto/bin/run_timeout.py" ] || { echo "FAIL: missing run_timeout.py"; exit 1; }
CACHE_CLEAR_DIR="$WORK/${TAG}_cache_clear"
EFFECTIVE_CACHE_DIR="${MESA_SHADER_CACHE_DIR:-$HOME/.cache/mesa_shader_cache}"
[ "$CACHE_MODE" = "clear" ] && EFFECTIVE_CACHE_DIR="$CACHE_CLEAR_DIR"

snapshot_env() {  # outfile
    python3 - "$1" "$CACHE_MODE" "$EFFECTIVE_CACHE_DIR" <<'PY'
import json, os, re, subprocess, sys, time
out, mode, cdir = sys.argv[1], sys.argv[2], sys.argv[3]
def run(cmd):
    try:
        return subprocess.run(cmd, shell=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=6, text=True, errors="replace").stdout.strip()
    except Exception:
        return ""
env = {"ts": time.strftime("%Y-%m-%d %H:%M:%S %z"), "cache_mode": mode}
try:
    env["loadavg"] = [round(x, 2) for x in os.getloadavg()]
except Exception:
    env["loadavg"] = None
tlines = [l.strip() for l in run("pmset -g therm").splitlines() if l.strip()]
env["pmset_therm"] = tlines
def num_after(lines, key):
    for l in lines:
        if key in l:
            try:
                return float(l.split("=")[-1].strip())
            except Exception:
                pass
    return None
env["cpu_speed_limit"] = num_after(tlines, "CPU_Speed_Limit")
env["cpu_scheduler_limit"] = num_after(tlines, "CPU_Scheduler_Limit")
env["thermal_warnings"] = [l for l in tlines if l.lower().startswith("note:")
                           and "no thermal" not in l.lower() and "no performance" not in l.lower()]
tl = run("sysctl -n machdep.xcpm.cpu_thermal_level")
env["cpu_thermal_level"] = int(tl) if tl.lstrip("-").isdigit() else None
env["power_source"] = run("pmset -g ps | head -1")
env["battery_pct"] = run("pmset -g batt | grep -Eo '[0-9]+%' | head -1") or None
top = []
for line in run("ps -A -o %cpu=,comm= | sort -rn | head -5").splitlines():
    parts = line.strip().split(None, 1)
    if len(parts) == 2:
        try:
            top.append({"cpu_pct": float(parts[0]), "comm": parts[1]})
        except Exception:
            pass
env["top_procs"] = top
# GPU temperature: the NVAccel kext publishes the TSENS reading as Temperature(C) in
# PerformanceStatistics (250 ms cadence); ioreg is readable without root. None if absent.
gpu_t = None
try:
    ioreg = subprocess.run(["/usr/sbin/ioreg", "-r", "-c", "NVAccel", "-w", "0"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=6,
                           text=True, errors="replace").stdout
    m = re.search(r'"Temperature\(C\)"=(-?\d+)', ioreg)
    if m:
        gpu_t = int(m.group(1))
except Exception:
    pass
env["gpu_temp_c"] = gpu_t
cs = {"dir": cdir, "exists": False, "files": 0, "bytes": 0}
if cdir and os.path.isdir(cdir):
    n = b = 0
    for r, _, fs in os.walk(cdir):
        for f in fs:
            try:
                b += os.path.getsize(os.path.join(r, f)); n += 1
            except OSError:
                pass
    cs = {"dir": cdir, "exists": True, "files": n, "bytes": b}
env["cache"] = cs
json.dump(env, open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
PY
}

run_one_device() {  # dev run_idx run_base
    local dev=$1 ridx=$2 base=$3
    local log="${base}_dev${dev}.nvmtl.log"
    local out_json="${base}_dev${dev}_results.json"
    local err_file="${base}_dev${dev}.err"
    local env_file="${base}_dev${dev}_env.json"
    rm -f "$log" "$err_file" "$out_json" "$env_file"
    if [ "$CACHE_MODE" = "clear" ]; then rm -rf "$CACHE_CLEAR_DIR"; mkdir -p "$CACHE_CLEAR_DIR"; fi
    snapshot_env "$env_file"
    local dt_dir=""
    if [ "$DISPATCH_TIME" = 1 ] && [ "$dev" = 1 ]; then
        dt_dir="${WORK}/${TAG}_dt_r${ridx}_dev${dev}"
        rm -rf "$dt_dir"; mkdir -p "$dt_dir"
    fi
    local t0; t0=$(date +%s)
    echo "== device $dev run $ridx/$REPEAT (workloads: $WORKLOADS; cache=$CACHE_MODE) =="
    local -a gb_env; gb_env=(env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log")
    [ "$CACHE_MODE" = "clear" ] && gb_env+=(MESA_SHADER_CACHE_DIR="$CACHE_CLEAR_DIR")
    [ -n "$dt_dir" ] && gb_env+=(NVMTL_DISPATCH_TIME=1 TMPDIR="$dt_dir")
    local rc_all=0
    if [ "$WORKLOADS" = "all" ]; then
        local gb4="${base}_dev${dev}_full.gb4"
        rm -f "$gb4"
        "${gb_env[@]}" \
            "$ROOT/auto/bin/run_timeout.py" 300 "$GB" --compute Metal --compute-device-id "$dev" --no-upload --save "$gb4" \
            > "${base}_dev${dev}.out" 2> "$err_file"
        local rc=$?
        [ "$rc" = 0 ] || { bad "device $dev run $ridx geekbench exited $rc"; rc_all=1; }
        if [ -f "$gb4" ]; then
            python3 - "$dev" "$gb4" "$out_json" <<'PY' || { bad "device $dev run $ridx results invalid or unparsed"; rc_all=1; }
import json, math, sys
dev, gb4, out_json = int(sys.argv[1]), sys.argv[2], sys.argv[3]
d = json.load(open(gb4, encoding="utf-8"))
wl = [w for s in d.get("sections", []) for w in s.get("workloads", [])]
rows = []
ok = True
for w in wl:
    score = w.get("score", 0); valid = w.get("valid", 0)
    rows.append({"id": w.get("id"), "name": w.get("name"), "score": score, "valid": valid,
                 "runtime": w.get("runtime"), "rate": w.get("rate_string"),
                 "factory_runtime": w.get("factory_runtime")})
    print(f"  {w.get('id')} {str(w.get('name')):24s} score={score:<8} valid={valid} runtime={w.get('runtime')}")
    if not isinstance(score, (int, float)) or score <= 0 or valid != 1:
        ok = False
score = d.get("score", 0)
print(f"  TOTAL geomean={score} valid={d.get('valid')} device={d.get('compute_device_name')!r}")
if not rows: print("FAIL: no workloads parsed"); sys.exit(1)
summary = {"device_id": dev, "device_name": d.get("compute_device_name"),
           "api": d.get("compute_api"), "score": score, "valid": d.get("valid"), "workloads": rows}
json.dump(summary, open(out_json, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
if not ok or d.get("valid") != 1: sys.exit(1)
PY
        else
            bad "device $dev run $ridx missing result $gb4"; rc_all=1
        fi
    else
        local combined="${base}_dev${dev}_results.json"
        rm -f "$combined"
        for w in ${WORKLOADS//,/ }; do
            local gb4="${base}_dev${dev}_w${w}.gb4"
            rm -f "$gb4"
            "${gb_env[@]}" \
                "$ROOT/auto/bin/run_timeout.py" 90 "$GB" --compute Metal --compute-device-id "$dev" --section 7 --workload "$w" --no-upload --save "$gb4" \
                > "${base}_dev${dev}_w${w}.out" 2>> "$err_file"
            local rc=$?
            [ "$rc" = 0 ] || { bad "device $dev run $ridx workload $w exited $rc"; rc_all=1; }
            [ -f "$gb4" ] || { bad "device $dev run $ridx workload $w missing result"; rc_all=1; continue; }
            python3 - "$dev" "$w" "$gb4" "$combined" <<'PY' || { bad "device $dev run $ridx workload $w results invalid"; rc_all=1; }
import json, math, os, sys
dev, wid, gb4, combined = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
d = json.load(open(gb4, encoding="utf-8"))
w = d.get("workload", {})
row = {"id": w.get("id", int(wid)), "name": w.get("name"), "score": w.get("score", 0),
       "valid": w.get("valid", 0), "runtime": w.get("runtime"), "rate": w.get("rate_string"),
       "factory_runtime": w.get("factory_runtime")}
print(f"  {row['id']} {str(row['name']):24s} score={row['score']:<8} valid={row['valid']} runtime={row['runtime']}")
old = []
if os.path.exists(combined):
    old = json.load(open(combined, encoding="utf-8")).get("workloads", [])
old = [x for x in old if str(x.get("id")) != str(row["id"])] + [row]
old.sort(key=lambda x: str(x.get("id")))
scores = [x["score"] for x in old if isinstance(x.get("score"), (int, float)) and x["score"] > 0]
geo = round(math.exp(sum(math.log(s) for s in scores) / len(scores)), 2) if scores else 0
json.dump({"device_id": dev, "device_name": d.get("compute_device_name"), "score": geo,
           "valid": 1 if all(x.get("valid") == 1 for x in old) else 0, "workloads": old},
          open(combined, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
if not isinstance(row["score"], (int, float)) or row["score"] <= 0 or row["valid"] != 1: sys.exit(1)
PY
        done
        echo "  SUBTOTAL geomean=$(python3 -c "import json;print(json.load(open('$combined')).get('score',0))" 2>/dev/null || echo 0)"
    fi
    local elapsed=$(( $(date +%s) - t0 ))
    if [ -f "$out_json" ]; then
        python3 - "$out_json" "$env_file" "$ridx" "$elapsed" <<'PY'
import json, sys
p, e, r, el = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
d = json.load(open(p, encoding="utf-8"))
d["run"] = r
d["elapsed_s"] = el
try:
    d["environment"] = json.load(open(e, encoding="utf-8"))
except Exception:
    d["environment"] = None
json.dump(d, open(p, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
PY
    fi
    if [ -n "$dt_dir" ]; then
        local dt_log="${base}_dev${dev}.disptime.log"
        local dt_json="${base}_dev${dev}_dispatch.json"
        cat "$dt_dir"/nvmtl-disptime-*.log > "$dt_log" 2>/dev/null || true
        python3 - "$dt_log" "$dt_json" "$out_json" <<'PY'
import json, os, re, statistics, sys
log, out, res = sys.argv[1], sys.argv[2], sys.argv[3]
pat = re.compile(r"^cb (\d+) d (\d+) (.+?) threads (\d+)x(\d+)x(\d+) tg (\d+)x(\d+)x(\d+) gpu_us ([0-9.]+) gap_us ([0-9.]+)$")
kernels = {}; cbs = {}; n = 0; bad_lines = 0
if os.path.exists(log):
    for line in open(log, encoding="utf-8", errors="replace"):
        m = pat.match(line.strip())
        if not m:
            if line.strip(): bad_lines += 1
            continue
        cb = int(m.group(1)); name = m.group(3); gpu = float(m.group(10)); gap = float(m.group(11))
        n += 1
        k = kernels.setdefault(name, {"count": 0, "total_gpu_us": 0.0, "samples": []})
        k["count"] += 1; k["total_gpu_us"] += gpu
        if len(k["samples"]) < 4000: k["samples"].append(gpu)
        c = cbs.setdefault(cb, {"dispatches": 0, "total_gpu_us": 0.0, "total_gap_us": 0.0, "kernels": []})
        c["dispatches"] += 1; c["total_gpu_us"] += gpu; c["total_gap_us"] += gap
        if len(c["kernels"]) < 16 and name not in c["kernels"]: c["kernels"].append(name)
def stats(v):
    if not v: return {}
    return {"count": len(v), "median_us": round(statistics.median(v), 2),
            "mean_us": round(sum(v) / len(v), 2), "min_us": round(min(v), 2), "max_us": round(max(v), 2)}
ks = {}
for name, k in sorted(kernels.items(), key=lambda kv: -kv[1]["total_gpu_us"]):
    st = stats(k["samples"])
    ks[name] = {"count": k["count"], "total_gpu_us": round(k["total_gpu_us"], 2), "per_dispatch": st}
    if len(k["samples"]) < k["count"]: ks[name]["per_dispatch"]["sampled"] = len(k["samples"])
cb_list = []
for cb in sorted(cbs):
    c = cbs[cb]
    cb_list.append({"cb": cb, "dispatches": c["dispatches"], "total_gpu_us": round(c["total_gpu_us"], 2),
                    "total_gap_us": round(c["total_gap_us"], 2), "kernels": c["kernels"]})
doc = {"log": os.path.basename(log), "lines": n, "unparsed_lines": bad_lines,
       "command_buffers": len(cbs), "dispatches": n,
       "total_gpu_us": round(sum(c["total_gpu_us"] for c in cbs.values()), 2),
       "kernels": ks, "cbs": cb_list}
json.dump(doc, open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
if os.path.exists(res):
    d = json.load(open(res, encoding="utf-8"))
    top = [{"name": k, "count": v["count"], "total_gpu_us": v["total_gpu_us"]} for k, v in list(ks.items())[:12]]
    d["dispatch"] = {"summary": os.path.basename(out), "log": os.path.basename(log), "dispatches": n,
                     "command_buffers": len(cbs), "total_gpu_us": doc["total_gpu_us"], "top_kernels": top}
    json.dump(d, open(res, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
PY
        rm -rf "$dt_dir"
        echo "  dispatch-time: $(python3 -c "import json;d=json.load(open('$dt_json'));print(str(d['dispatches'])+' dispatches, '+str(d['command_buffers'])+' cbs, total_gpu_us '+str(d['total_gpu_us'])+', kernels '+str(len(d['kernels'])))" 2>/dev/null || echo 'no dispatch data')"
    fi
    if [ "$dev" = 1 ]; then
        if [ ! -f "$log" ]; then
            bad "device 1 run $ridx NVMTL log missing: $log"
        else
            if grep -aqE 'translate .* FAILED|function has no SPIR-V|dispatch with no valid compute sampler pipeline|VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$log" "$err_file" 2>/dev/null; then
                bad "device 1 run $ridx NVMTL log has translation failure/device fault"
                grep -aE 'translate .* FAILED|function has no SPIR-V|dispatch with no valid compute sampler pipeline|VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$log" "$err_file" 2>/dev/null | head -5
            fi
        fi
        [ -f "$out_json" ] || bad "device 1 run $ridx summary missing"
    fi
    [ "$rc_all" = 0 ] || return 1
    return 0
}

for ridx in $(seq 1 "$REPEAT"); do
    if [ "$ridx" -gt 1 ] && [ "$SETTLE" -gt 0 ]; then
        echo "== settle ${SETTLE}s before run $ridx =="
        sleep "$SETTLE"
    fi
    if [ "$REPEAT" = 1 ]; then base="$WORK/$TAG"; else base="$WORK/${TAG}_r${ridx}"; fi
    for dev in ${DEVICES//,/ }; do
        run_one_device "$dev" "$ridx" "$base"
    done
done

python3 - "$WORK" "$TAG" "$REPEAT" "$DEVICES" "$WORKLOADS" "$CACHE_MODE" "$DISPATCH_TIME" "$NOISE_THRESHOLD" "$SETTLE" "$WORK/${TAG}_summary.json" <<'PY'
import json, os, statistics, sys, time
work, tag, repeat, devices_s, workloads_s, cache_mode, dt_flag, noise_thr, settle_s, outp = (
    sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6],
    sys.argv[7], float(sys.argv[8]), int(sys.argv[9]), sys.argv[10])
devices = [int(x) for x in devices_s.split(",") if x.strip() != ""]
def stats(vals):
    vals = [v for v in vals if isinstance(v, (int, float))]
    if not vals:
        return {"n": 0, "median": None, "mean": None, "stdev": None, "min": None, "max": None,
                "cv_pct": None, "range_pct": None}
    med = statistics.median(vals); mean = sum(vals) / len(vals)
    sd = statistics.stdev(vals) if len(vals) > 1 else 0.0
    return {"n": len(vals), "median": round(med, 6), "mean": round(mean, 6), "stdev": round(sd, 6),
            "min": round(min(vals), 6), "max": round(max(vals), 6),
            "cv_pct": round(100.0 * sd / mean, 2) if mean else None,
            "range_pct": round(100.0 * (max(vals) - min(vals)) / med, 2) if med else None}
def outliers(vals):
    vv = [(i, v) for i, v in enumerate(vals, 1) if isinstance(v, (int, float))]
    if len(vv) < 3: return []
    xs = [v for _, v in vv]; med = statistics.median(xs)
    mad = statistics.median([abs(x - med) for x in xs])
    lim = max(0.05 * abs(med), 3 * 1.4826 * mad)
    return [i for i, x in vv if abs(x - med) > lim]
runs = {}; aggregate = {}; per_dev_summary = {}; fail = False
for dev in devices:
    rs = []
    for i in range(1, repeat + 1):
        base = f"{work}/{tag}" if repeat == 1 else f"{work}/{tag}_r{i}"
        p = f"{base}_dev{dev}_results.json"
        if not os.path.exists(p):
            print(f"FAIL: missing run results {p}"); fail = True; continue
        d = json.load(open(p, encoding="utf-8"))
        d.setdefault("run", i)
        rs.append(d)
    runs[str(dev)] = [{"run": d.get("run"), "score": d.get("score"), "valid": d.get("valid"),
                       "device_name": d.get("device_name"), "api": d.get("api"),
                       "elapsed_s": d.get("elapsed_s"), "environment": d.get("environment"),
                       "dispatch": d.get("dispatch"), "workloads": d.get("workloads", [])} for d in rs]
    if not rs:
        aggregate[str(dev)] = {"runs": 0}
        continue
    ids = [str(w["id"]) for w in rs[0].get("workloads", [])]
    wl_agg = []
    for wid in ids:
        rows = []
        for d in rs:
            m = {str(w["id"]): w for w in d.get("workloads", [])}
            if wid in m: rows.append(m[wid])
        if not rows: continue
        ss = stats([r.get("score") for r in rows]); rs_ = stats([r.get("runtime") for r in rows])
        fs_ = stats([r.get("factory_runtime") for r in rows])
        wl_agg.append({"id": rows[0].get("id"), "name": rows[0].get("name"),
                       "score": ss["median"], "valid": 1 if all(r.get("valid") == 1 for r in rows) else 0,
                       "runtime": rs_["median"], "rate": rows[0].get("rate"),
                       "factory_runtime": fs_["median"],
                       "score_stats": ss, "runtime_stats": rs_, "factory_stats": fs_,
                       "outlier_runs": outliers([r.get("score") for r in rows])})
    ts = stats([d.get("score") for d in rs])
    fsum = stats([sum(w.get("factory_runtime") or 0 for w in d.get("workloads", [])) for d in rs])
    valid_all = all(d.get("valid") == 1 for d in rs)
    noise_ok = True if repeat < 2 else (ts["range_pct"] is not None and ts["range_pct"] <= noise_thr)
    aggregate[str(dev)] = {"runs": len(rs), "device_name": rs[0].get("device_name"), "api": rs[0].get("api"),
                           "score": ts["median"], "valid": 1 if valid_all else 0,
                           "score_stats": ts, "factory_sum": fsum, "workloads": wl_agg,
                           "noise_ok": noise_ok if repeat > 1 else None,
                           "total_outlier_runs": outliers([d.get("score") for d in rs])}
    per_dev_summary[str(dev)] = {"device_id": dev, "device_name": rs[0].get("device_name"),
                                 "api": rs[0].get("api"), "score": ts["median"],
                                 "valid": 1 if valid_all else 0, "runs": len(rs),
                                 "score_stats": ts, "factory_sum": fsum,
                                 "total_outlier_runs": aggregate[str(dev)]["total_outlier_runs"],
                                 "workloads": [dict(w) for w in wl_agg]}
summary = {"schema": 2, "tag": tag, "timestamp": time.strftime("%Y-%m-%d %H:%M:%S %z"),
           "devices": devices, "workloads": workloads_s, "repeat": repeat, "settle_s": settle_s,
           "cache_mode": cache_mode, "dispatch_time": dt_flag == "1",
           "noise_threshold_pct": noise_thr, "runs": runs, "aggregate": aggregate,
           "outliers": {k: {"total": v.get("total_outlier_runs", []),
                            "workloads": {str(w["id"]): w["outlier_runs"]
                                          for w in v.get("workloads", []) if w["outlier_runs"]}}
                        for k, v in aggregate.items()}}
if "0" in per_dev_summary: summary["intel"] = per_dev_summary["0"]
if "1" in per_dev_summary: summary["nvmtl"] = per_dev_summary["1"]
for k in sorted(runs):
    if runs[k]:
        print("  per-run totals dev%s: %s" % (k, ", ".join(
            "r%s=%s" % (r.get("run"), r.get("score")) for r in runs[k])))
if "0" in per_dev_summary and "1" in per_dev_summary:
    a, b = per_dev_summary["0"], per_dev_summary["1"]
    by_b = {str(w["id"]): w for w in b["workloads"]}
    comp = []
    print("== comparison MX250 / Intel (medians over %d run(s)) ==" % repeat)
    for w in a["workloads"]:
        o = by_b.get(str(w["id"]))
        ratio = (o["score"] / w["score"]) if o and w.get("score") else None
        comp.append({"id": w["id"], "name": w["name"], "intel": w.get("score"),
                     "nvmtl": o.get("score") if o else None,
                     "ratio": round(ratio, 3) if ratio else None})
        if ratio:
            sa = w.get("score_stats") or {}; sb = (o.get("score_stats") or {})
            print("  %-4s %-24s Intel=%-8s (cv %s%%) MX250=%-8s (cv %s%%) ratio=%.3f" % (
                w["id"], str(w["name"])[:24], w.get("score"), sa.get("cv_pct"),
                o.get("score"), sb.get("cv_pct"), ratio))
        else:
            print("  %s %s Intel=%s MX250=-" % (w["id"], w["name"], w.get("score")))
    tr = (b["score"] / a["score"]) if a.get("score") else None
    sa, sb = a["score_stats"], b["score_stats"]
    print("  TOTAL Intel=%s (cv %s%%, range %s%%) MX250=%s (cv %s%%, range %s%%) ratio=%s" % (
        a["score"], sa.get("cv_pct"), sa.get("range_pct"), b["score"], sb.get("cv_pct"),
        sb.get("range_pct"), ("%.3f" % tr) if tr else "-"))
    fa = (a.get("factory_sum") or {}); fb = (b.get("factory_sum") or {})
    print("  FACTORY SUM Intel=%s s (range %s%%) MX250=%s s (range %s%%, runs %s) ratio=%s" % (
        fa.get("median"), fa.get("range_pct"), fb.get("median"), fb.get("range_pct"), fb.get("n"),
        ("%.2f" % (fb["median"] / fa["median"])) if fa.get("median") and fb.get("median") else "-"))
    summary["comparison"] = comp
    summary["total"] = {"intel_median": a["score"], "nvmtl_median": b["score"],
                        "ratio": round(tr, 3) if tr else None}
    if repeat > 1:
        print("  noise: MX250 range %s%% vs threshold %s%% -> %s; outliers total=%s workloads=%s" % (
            sb.get("range_pct"), noise_thr, "OK" if aggregate["1"].get("noise_ok") else "HIGH",
            aggregate["1"].get("total_outlier_runs"), summary["outliers"]["1"]["workloads"]))
else:
    for k, v in per_dev_summary.items():
        s = v["score_stats"]
        print("== device %s: score=%s cv=%s%% range=%s%% valid=%s factory_sum=%s s ==" % (
            k, v["score"], s.get("cv_pct"), s.get("range_pct"), v["valid"], (v.get("factory_sum") or {}).get("median")))
        for w in v["workloads"]:
            print("  %-4s %-24s score=%-8s cv=%s%% runtime=%s" % (
                w["id"], str(w["name"])[:24], w["score"], w["score_stats"].get("cv_pct"), w["runtime"]))
json.dump(summary, open(outp, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
if fail: sys.exit(1)
PY
[ $? = 0 ] || bad "aggregate summary could not be built (missing/invalid runs)"
if [ "$REQUIRE_NOISE" = 1 ] && [ "$REPEAT" -gt 1 ]; then
    if ! python3 -c "import json,sys;d=json.load(open('$WORK/${TAG}_summary.json'));sys.exit(0 if d.get('aggregate',{}).get('1',{}).get('noise_ok') else 1)" 2>/dev/null; then
        bad "total-score noise exceeds ${NOISE_THRESHOLD}% threshold (--require-noise)"
    fi
fi

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
