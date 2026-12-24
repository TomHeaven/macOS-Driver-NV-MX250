#!/bin/bash
# Post-boot regression for the PowerPoint video old-frame fix (NVMTL schedule-after-surface-writes policy):
#  1) installed NVMTLDriver.bundle signature + PowerPoint schedule rule present
#  2) 16 s barcode-video slideshow playback on the installed plugin with default knobs: no backward frame jumps
#  3) mtlprobe sanity on NVRMLegacy/NVK/NVMTL
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
PLUG=/Library/GPUBundles/NVMTLDriver.bundle
BIN="$PLUG/Contents/MacOS/NVMTLDriver"
fail=0
mkdir -p "$RES"

echo "== installed NVMTLDriver =="
shasum -a 256 "$BIN" || fail=1
if codesign --verify --deep --strict "$PLUG"; then echo "codesign: ok"; else echo "FAIL: codesign verify"; fail=1; fi
# NOTE: no `grep -q` on the left of a pipe under `pipefail`: grep exits early, strings dies of SIGPIPE (141).
if strings -a "$BIN" | grep "Microsoft PowerPoint" >/dev/null; then
  echo "schedule policy: Microsoft PowerPoint rule present"
else
  echo "FAIL: installed plugin lacks the PowerPoint schedule policy rule"; fail=1
fi

echo "== barcode video playback, installed plugin, default knobs (16 s) =="
OUT="$RES/video_order"
mkdir -p "$OUT"
if python3 "$ROOT/scripts/ppt_video_order.py" --name default --seconds 16 --outdir "$OUT"; then
  echo "video order: PASS (no backward old-frame jumps)"
else
  echo "FAIL: video order test (backward old-frame jumps or no playback)"; fail=1
fi

echo "== mtlprobe sanity on installed plugin/NVK/NVRMLegacy =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
  rm -f "$RES/nvmtl-probe.log"
  NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
    "$ROOT/auto/bin/run_timeout.py" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
  if grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
else
  echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
