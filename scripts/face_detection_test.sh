#!/bin/bash
# Geekbench 4 Metal Face Detection (workload 309) regression on the NVMTL device.
#
# Geekbench's Face Detection kernels swap two threadgroup pointers through cyclic OpPhi values
# (sum_horizontal / sum_vertical). The translator used to refuse them with non-spillable-demote,
# leaving the workload with no compute pipeline (score 0, valid=0). This test runs workload 309 on
# the NVMTL Metal device and requires a positive score, valid=1, real pipelines for every kernel,
# and no translation failure / device loss in the NVMTL log.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/face_detection_test"
mkdir -p "$WORK"
GB="$ROOT/tmp/gb4clitest/geekbench_x86_64"
OUT="$WORK/face_309.gb4"
LOG="$WORK/nvmtl.log"
OUT_TXT="$WORK/out.txt"
OUT_ERR="$WORK/err.txt"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }

[ -x "$GB" ] || { echo "FAIL: missing Geekbench CLI $GB"; exit 1; }
[ -x "$ROOT/auto/bin/run_timeout.py" ] || { echo "FAIL: missing run_timeout.py"; exit 1; }

rm -f "$OUT" "$LOG" "$OUT_TXT" "$OUT_ERR"
env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$LOG" \
    "$ROOT/auto/bin/run_timeout.py" 150 "$GB" \
    --compute Metal --compute-device-id 1 --section 7 --workload 309 --no-upload --save "$OUT" \
    > "$OUT_TXT" 2> "$OUT_ERR"
rc=$?
echo "geekbench rc=$rc"
sed -n '1,40p' "$OUT_TXT"
if [ "$rc" != 0 ]; then
    bad "geekbench exited $rc"
    tail -10 "$OUT_ERR"
fi
if [ ! -f "$OUT" ]; then
    bad "missing result file $OUT"
else
    python3 - "$OUT" <<'PY' || FAIL=1
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    w = d["workload"]
    score = w.get("score", 0)
    valid = w.get("valid", 0)
    print(f"Face Detection: score={score} valid={valid} rate={w.get('rate_string', '')}")
    if not isinstance(score, (int, float)) or score <= 0:
        print(f"FAIL: Face Detection score is not positive: {score}")
        sys.exit(1)
    if valid != 1:
        print(f"FAIL: Face Detection result is not valid: valid={valid}")
        sys.exit(1)
except Exception as e:
    print(f"FAIL: cannot parse {sys.argv[1]}: {e}")
    sys.exit(1)
PY
fi

if [ -f "$LOG" ]; then
    for k in sum_horizontal sum_vertical detect upload_uint_buffer; do
        grep -aq "newComputePipelineStateWithFunction: $k" "$LOG" \
            || bad "no compute pipeline created for $k"
    done
    if grep -aqE 'translate (sum_horizontal|sum_vertical).*FAILED|function has no SPIR-V|dispatch with no valid compute sampler pipeline|workload 309 failed validation' \
        "$LOG" "$OUT_ERR" "$OUT_TXT" 2>/dev/null; then
        bad "translation failure or invalid workload in NVMTL log"
        grep -aE 'translate (sum_horizontal|sum_vertical).*FAILED|function has no SPIR-V|dispatch with no valid compute sampler pipeline|workload 309 failed validation' \
            "$LOG" "$OUT_ERR" "$OUT_TXT" 2>/dev/null | head -6
    fi
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$LOG" "$OUT_ERR" 2>/dev/null; then
        bad "device loss or GPU fault logged"
        grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$LOG" "$OUT_ERR" 2>/dev/null | head -4
    fi
else
    bad "missing NVMTL log $LOG"
fi

if [ "$FAIL" = 0 ]; then
    echo "RESULT OK"
    exit 0
else
    echo "RESULT FAIL"
    exit 1
fi
