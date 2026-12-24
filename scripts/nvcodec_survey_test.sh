#!/bin/bash
# test106: deterministic, read-only static NVDEC/NVENC capability survey for the
# GP108 (MX250) 387 legacy RM stack. Parses VBIOS + GP100HAL + NVDAResmanWeb +
# NVRMLegacy files only — never opens an RM client/IOConnect or touches the GPU.
# Emits nvcodec_survey.txt/json into $RES and prints RESULT OK on full PASS.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
mkdir -p "$RES"
OUT="$RES/nvcodec_survey.txt"
JSON="$RES/nvcodec_survey.json"
python3 "$ROOT/scripts/nvcodec_survey.py" --json "$JSON" > "$OUT" 2>&1
rc=$?
cat "$OUT"
if [ "$rc" -eq 0 ] && grep -q "^RESULT OK" "$OUT" && [ -s "$JSON" ]; then
  echo "RESULT OK"
  exit 0
fi
echo "RESULT FAIL (survey rc=$rc)"
exit 1
