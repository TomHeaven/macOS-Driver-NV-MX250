#!/bin/bash
# test56: adaptive descriptor-set batches in the NVMTL plugin. A single-draw command buffer (PowerPoint's slideshow
# commits one per render pass) now allocates 2 descriptor sets instead of a fixed batch of 32 (measured locally:
# drawPrimitives 211 us -> 62 us, encode+commit 556 us -> 379 us per pass), while multi-draw command buffers still
# ramp 2 -> 4 -> 8 -> ... up to NVMTL_DESC_BATCH (default 32). nvmtl_vc_caller_log remembers resolved call sites
# (no dladdr per render pass).
# Checks: installed plugin + release markers + descriptor-batch census marker + hostmem_probe/mtlprobe regression +
# desc_batch_probe timings + 12 s PowerPoint telemetry (sets/batch ~2, host-import readbacks, no CPU copy, NVDEC
# default-off, no errors) + 16 s barcode pacing/order (TCC_SKIP tolerated).
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
mkdir -p "$RES"

echo "== installed NVMTL plugin =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" || fail=1
if codesign --verify --strict "$PL"; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$PL/Contents/MacOS/NVMTLDriver" > "$STR" || true
if grep -q "adaptive batches from 2 up to" "$STR" && grep -q "descriptor alloc: %llu sets in %llu batches" "$STR"; then
  echo "PASS: plugin carries the adaptive descriptor batch code and its census"
else echo "FAIL: adaptive descriptor batch markers missing"; fail=1; fi
if grep -q "vc caller %s: %s" "$STR"; then echo "PASS: caller logging present"; else echo "FAIL: caller logging missing"; fail=1; fi
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then echo "PASS: release build markers"; else echo "FAIL: release markers"; fail=1; fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== desc_batch_probe: per-draw plugin CPU with single-draw cbs vs one 33-draw cb =="
MARK="$ROOT/auto/state/desc_batch_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous desc_batch_probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi
if [ "$SKIP_REST" = 0 ]; then
  xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
    -o "$ROOT/tmp/desc_batch_probe" "$ROOT/scripts/desc_batch_probe.m" || { echo "FAIL: probe build"; fail=1; }
  rm -f "$RES/desc_batch_probe.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/desc_batch_probe.log" \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/desc_batch_probe" 40 > "$RES/desc_batch_probe.txt" 2>&1 || { echo "FAIL: probe rc=$?"; fail=1; }
  grep -E "device:|single-draw|one 33-draw|RESULT" "$RES/desc_batch_probe.txt" | sed 's/^/  /' || true
  if grep -q "^RESULT OK" "$RES/desc_batch_probe.txt"; then echo "PASS: probe RESULT OK"; else echo "FAIL: probe no RESULT OK"; fail=1; SKIP_REST=1; fi
  if [ -f "$RES/desc_batch_probe.log" ]; then
    grep -E "descriptor alloc:" "$RES/desc_batch_probe.log" | tail -2 | sed 's/^/  /' || true
  fi
fi

echo "== telemetry: PowerPoint video path (12 s) =="
TEL="$RES/telemetry"; mkdir -p "$TEL"
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: probe did not finish cleanly"
else
"$PY" "$ROOT/scripts/video_telemetry.py" --name descbatch --seconds 12 --outdir "$TEL" > "$RES/telemetry.txt" 2>&1 || fail=1
tail -2 "$RES/telemetry.txt" | sed 's/^/  /'
LOG="$TEL/descbatch/nvmtl.log"
grep -E "descriptor alloc:|video census " "$LOG" > "$RES/census.txt" 2>/dev/null || true
grep -E "descriptor alloc:" "$RES/census.txt" | tail -3 | sed 's/^/  /' || true
if "$PY" - "$TEL/descbatch/summary.json" "$LOG" <<'PY'
import json, os, re, sys
sp, lp = sys.argv[1], sys.argv[2]
if not os.path.exists(sp): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(sp)); ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
txt = open(lp, errors="replace").read() if os.path.exists(lp) else ""
alloc = re.findall(r"descriptor alloc: (\d+) sets in (\d+) batches \(([0-9.]+) sets/batch\) - adaptive batches from 2 up to (\d+)", txt)
chk(bool(alloc), "descriptor alloc census present (%d lines)" % len(alloc))
if alloc:
    sets, batches, ratio, cap = int(alloc[-1][0]), int(alloc[-1][1]), float(alloc[-1][2]), int(alloc[-1][3])
    chk(ratio <= 8.0, "single-draw command buffers allocate a small batch, not 32 (%.2f sets/batch, cap %d, %d sets in %d batches)" % (ratio, cap, sets, batches))
vc = s.get("video_census_last") or ""
m = re.search(r"readbacks (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms copy ([0-9.]+) ms", vc)
chk(bool(m), "video census line carries readbacks (host/bytes/wait/copy)")
if m:
    rb, host, copy = int(m.group(1)), int(m.group(2)), float(m.group(5))
    chk(rb > 0 and host == rb, "all surface readbacks use imported host pages (%d/%d)" % (host, rb))
    chk(copy <= 1.0, "no CPU copy in surface-out (%.1f ms)" % copy)
chk(len(re.findall(r"vc caller encoder:", txt)) >= 1, "render encoder caller image still logged once")
chk(s.get("registered", 0) == 0 and s.get("not_registered", 0) >= 2, "NVDEC still default-off")
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
err = open(os.path.join(os.path.dirname(sp), "ppt-stderr.txt"), errors="replace").read()
chk("no NVDEC class" not in err and "StartSession" not in err, "no NVDEC probe failures on stderr")
sys.exit(0 if ok else 1)
PY
then echo "telemetry: PASS"; else echo "FAIL: telemetry checks"; fail=1; fi
fi

echo "== barcode video frame order / pacing (16 s, screen capture) =="
PACE="$RES/pace"; mkdir -p "$PACE"
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: probe did not finish cleanly"
else
PACE_RC=0
"$PY" "$ROOT/scripts/video_pace_bench.py" --name nvmtl --seconds 16 --attempts 2 --outdir "$PACE" \
      --config "nvmtl:1:" > "$RES/pace.txt" 2>&1 || PACE_RC=$?
if [ "$PACE_RC" = 0 ]; then
  echo "pacing: PASS (no backward old-frame jumps)"
  grep -E '^\{"name"' "$RES/pace.txt" | tail -1 | sed 's/^/  /' || true
elif [ "$PACE_RC" = 3 ]; then
  echo "TCC_SKIP: Screen Recording denied in this context (pacing not measured; telemetry above stands)"
else
  echo "FAIL: barcode playback pacing/order test rc=$PACE_RC"; fail=1
  tail -5 "$RES/pace.txt" | sed 's/^/  /' || true
fi
fi
if [ -f "$MARK" ] && [ "$SKIP_REST" = 0 ]; then mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || true; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
