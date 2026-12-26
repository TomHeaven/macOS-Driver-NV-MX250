#!/bin/bash
# Geekbench 4 Metal compute performance benchmark for the Intel iGPU (device 0) and the NVMTL/NVK
# MX250 (device 1). Runs the full Metal Compute suite (or a comma-separated workload subset), parses
# every workload score/runtime, compares MX250 against Intel when both are requested, and writes a
# machine-readable summary for the automation loop.
#
# usage: metal_perf_bench.sh [--devices 0,1] [--workloads all|203,210,...] [--tag NAME]
# Output: tmp/metal_perf_bench/<tag>_*.gb4, <tag>_*.nvmtl.log, <tag>_summary.json
# Exit: 0 + "RESULT OK" when all requested runs are valid and free of translation/device-loss errors.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GB="$ROOT/tmp/gb4clitest/geekbench_x86_64"
WORK="$ROOT/tmp/metal_perf_bench"
DEVICES="0,1"
WORKLOADS="all"
TAG="$(date +%Y%m%d_%H%M%S)"
while [ $# -gt 0 ]; do
    case "$1" in
        --devices) DEVICES="${2:?}"; shift 2 ;;
        --workloads) WORKLOADS="${2:?}"; shift 2 ;;
        --tag) TAG="${2:?}"; shift 2 ;;
        *) echo "usage: metal_perf_bench.sh [--devices 0,1] [--workloads all|203,210] [--tag NAME]" >&2; exit 2 ;;
    esac
done
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -x "$GB" ] || { echo "FAIL: missing Geekbench CLI $GB"; exit 1; }
[ -x "$ROOT/auto/bin/run_timeout.py" ] || { echo "FAIL: missing run_timeout.py"; exit 1; }

run_one_device() {  # dev tag
    local dev=$1
    local log="$WORK/${TAG}_dev${dev}.nvmtl.log"
    local out_json="$WORK/${TAG}_dev${dev}_results.json"
    local err_file="$WORK/${TAG}_dev${dev}.err"
    rm -f "$log" "$err_file"
    echo "== device $dev (workloads: $WORKLOADS) =="
    if [ "$WORKLOADS" = "all" ]; then
        local gb4="$WORK/${TAG}_dev${dev}_full.gb4"
        rm -f "$gb4"
        env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" \
            "$ROOT/auto/bin/run_timeout.py" 300 "$GB" --compute Metal --compute-device-id "$dev" --no-upload --save "$gb4" \
            > "$WORK/${TAG}_dev${dev}.out" 2> "$err_file"
        local rc=$?
        [ "$rc" = 0 ] || bad "device $dev geekbench exited $rc"
        [ -f "$gb4" ] || { bad "device $dev missing result $gb4"; return 1; }
        python3 - "$dev" "$gb4" "$out_json" <<'PY' || return 1
import json, math, sys
dev, gb4, out_json = int(sys.argv[1]), sys.argv[2], sys.argv[3]
d = json.load(open(gb4, encoding="utf-8"))
wl = [w for s in d.get("sections", []) for w in s.get("workloads", [])]
rows = []
ok = True
for w in wl:
    score = w.get("score", 0); valid = w.get("valid", 0)
    rows.append({"id": w.get("id"), "name": w.get("name"), "score": score, "valid": valid,
                 "runtime": w.get("runtime"), "rate": w.get("rate_string")})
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
        local combined="$WORK/${TAG}_dev${dev}_results.json"
        rm -f "$combined"
        local rc_all=0
        for w in ${WORKLOADS//,/ }; do
            local gb4="$WORK/${TAG}_dev${dev}_w${w}.gb4"
            rm -f "$gb4"
            env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" \
                "$ROOT/auto/bin/run_timeout.py" 90 "$GB" --compute Metal --compute-device-id "$dev" --section 7 --workload "$w" --no-upload --save "$gb4" \
                > "$WORK/${TAG}_dev${dev}_w${w}.out" 2>> "$err_file"
            local rc=$?
            [ "$rc" = 0 ] || { bad "device $dev workload $w exited $rc"; rc_all=1; }
            [ -f "$gb4" ] || { bad "device $dev workload $w missing result"; rc_all=1; continue; }
            python3 - "$dev" "$w" "$gb4" "$combined" <<'PY' || rc_all=1
import json, math, os, sys
dev, wid, gb4, combined = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
d = json.load(open(gb4, encoding="utf-8"))
w = d.get("workload", {})
row = {"id": w.get("id", int(wid)), "name": w.get("name"), "score": w.get("score", 0),
       "valid": w.get("valid", 0), "runtime": w.get("runtime"), "rate": w.get("rate_string")}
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
        [ "$rc_all" = 0 ] || return 1
    fi
    if [ "$dev" = 1 ]; then
        if [ ! -f "$log" ]; then
            bad "device 1 NVMTL log missing: $log"
        else
            if grep -aqE 'translate .* FAILED|function has no SPIR-V|dispatch with no valid compute sampler pipeline|VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$log" "$err_file" 2>/dev/null; then
                bad "device 1 NVMTL log has translation failure/device fault"
                grep -aE 'translate .* FAILED|function has no SPIR-V|dispatch with no valid compute sampler pipeline|VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$log" "$err_file" 2>/dev/null | head -5
            fi
        fi
        [ -f "$WORK/${TAG}_dev1_results.json" ] || bad "device 1 summary missing"
    fi
    return 0
}

for dev in ${DEVICES//,/ }; do
    run_one_device "$dev"
done

if [ -f "$WORK/${TAG}_dev0_results.json" ] && [ -f "$WORK/${TAG}_dev1_results.json" ]; then
    python3 - "$WORK/${TAG}_dev0_results.json" "$WORK/${TAG}_dev1_results.json" "$WORK/${TAG}_summary.json" <<'PY'
import json, sys
a = json.load(open(sys.argv[1], encoding="utf-8")); b = json.load(open(sys.argv[2], encoding="utf-8"))
by_b = {str(w["id"]): w for w in b["workloads"]}
rows = []
print("== comparison MX250 / Intel ==")
for w in a["workloads"]:
    o = by_b.get(str(w["id"]))
    ratio = (o["score"] / w["score"]) if o and w.get("score") else None
    rows.append({"id": w["id"], "name": w["name"], "intel": w.get("score"), "nvmtl": o.get("score") if o else None,
                 "ratio": round(ratio, 3) if ratio else None})
    print(f"  {w['id']} {str(w['name']):24s} Intel={w.get('score'):<8} MX250={o.get('score') if o else '-':<8} ratio={ratio:.3f}" if ratio else f"  {w['id']} {w['name']} Intel={w.get('score')} MX250=-")
print(f"  TOTAL Intel={a.get('score')} MX250={b.get('score')} ratio={b.get('score',0)/a.get('score',1):.3f}")
json.dump({"intel": a, "nvmtl": b, "comparison": rows}, open(sys.argv[3], "w", encoding="utf-8"), ensure_ascii=False, indent=1)
PY
fi

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
