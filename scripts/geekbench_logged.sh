#!/bin/bash
# Launch Geekbench 4 with NVMTL/NVK diagnostics enabled so a compute (Metal) run leaves logs for analysis.
# Usage: bash scripts/geekbench_logged.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG="$ROOT/tmp/geekbench_nvmtl.log"
DIAG_GLOB="/private/tmp/nvk-diag-*.log"
rm -f "$LOG" $DIAG_GLOB 2>/dev/null || true
echo "NVMTL log: $LOG (click 'Run Compute Benchmark' in Geekbench 4, then send back the result/time)"
open -na "Geekbench 4" \
    --env NVMTL_PROCESS_ENV=1 \
    --env "NVMTL_LOG_PATH=$LOG" \
    --env NVK_DIAG=1 \
    "$@"
