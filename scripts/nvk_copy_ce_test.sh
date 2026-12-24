#!/bin/bash
# test55: NVK copy-engine (NV90B5 LAUNCH_DMA) fast path for simple full-image 4-byte colour copies.
#
# NVK routes vkCmdCopyImage / vkCmdCopyImageToBuffer / vkCmdCopyBufferToImage through the shared vk_meta copy
# (a compute/fragment shader, tile by tile) whenever the queue has graphics/compute bits; on the legacy-RM GP108
# stack that meta path runs at ~2-3 GB/s and is a large share of PowerPoint's slideshow present time (3000x2000
# texture-to-texture blit + 24 MB surface-out readback per present).  The patch nvk-copy-ce (nvk/nvk-copy-ce.patch)
# sends full-image 4-byte, uncompressed, single-sample, Fermi-GOB-tiled copies to nv_cmd_copy_*_ce (LAUNCH_DMA) and
# fixes the linear branch that added one extra layer stride to buffer/linear addresses.
#
# Checks:
#  1) installed NVK carries the patch markers
#  2) hostmem_probe + mtlprobe regression
#  3) tmp/nvmtltest: host-pointer import + IOSurface clears + full 3000x2000 blit/surface-out + sub-region blit +
#     full replaceRegion/getBytes round-trip, pixel-exact; stderr logs the copy-engine path for all three copy kinds
#  4) 12 s capture-free PowerPoint telemetry: host-import readbacks, no CPU copy, NVDEC default-off, no errors, and
#     stderr logs the copy-engine path for image->image, image->buffer and buffer->image
#  5) 16 s barcode pacing/order (ScreenCap; TCC_SKIP tolerated): no backward old-frame jumps
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
NVK_LIB=/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib
fail=0
mkdir -p "$RES"

echo "== installed NVK copy-engine patch =="
if [ -f "$NVK_LIB" ]; then
  shasum -a 256 "$NVK_LIB" || fail=1
  NVK_STR="$RES/nvk-strings.txt"; strings -a "$NVK_LIB" > "$NVK_STR" || true
  if grep -q "via the copy engine DMA" "$NVK_STR"; then echo "PASS: NVK carries the copy-engine path marker"; else echo "FAIL: copy-engine path marker missing"; fail=1; fi
  if grep -q "NVK_CE_COPY" "$NVK_STR"; then echo "PASS: NVK carries the NVK_CE_COPY opt-out"; else echo "FAIL: NVK_CE_COPY marker missing"; fail=1; fi
else
  echo "FAIL: $NVK_LIB missing"; fail=1
fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== nvmtltest: host import + copy-engine copy correctness =="
MARK="$ROOT/auto/state/nvk_copyce_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous nvmtltest attempt did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi
if [ "$SKIP_REST" = 0 ]; then
  if [ ! -x "$ROOT/tmp/nvmtltest" ] || [ "$ROOT/scripts/hostimport_probe.m" -nt "$ROOT/tmp/nvmtltest" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/nvmtltest" "$ROOT/scripts/hostimport_probe.m" || { echo "FAIL: probing build"; fail=1; }
  fi
  rm -f "$RES/hostimport-nvmtl.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/hostimport-nvmtl.log" \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/nvmtltest" > "$RES/hostimport.txt" 2>&1 || { echo "FAIL: nvmtltest rc=$?"; fail=1; }
  grep -E "PASS |FAIL |RESULT|readback:|mismatch" "$RES/hostimport.txt" | sed 's/^/  /' || true
  if grep -q "^RESULT OK" "$RES/hostimport.txt"; then echo "PASS: nvmtltest RESULT OK"; else echo "FAIL: nvmtltest no RESULT OK"; fail=1; SKIP_REST=1; fi
  for kind in "image->buffer" "buffer->image" "image->image"; do
    if grep -q "nvk: copy $kind via the copy engine DMA" "$RES/hostimport.txt"; then
      echo "PASS: nvmtltest exercised the copy engine for $kind"
    else
      echo "FAIL: no copy-engine line for $kind in nvmtltest stderr"; fail=1
    fi
  done
  if grep -q "FAIL " "$RES/hostimport.txt"; then echo "FAIL: nvmtltest reported FAIL lines"; fail=1; fi
fi

echo "== telemetry: PowerPoint video path with copy-engine copies (12 s) =="
TEL="$RES/telemetry"; mkdir -p "$TEL"
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: nvmtltest did not finish cleanly"
else
"$PY" "$ROOT/scripts/video_telemetry.py" --name copyce --seconds 12 --outdir "$TEL" > "$RES/telemetry.txt" 2>&1 || fail=1
tail -2 "$RES/telemetry.txt" | sed 's/^/  /'
if "$PY" - "$TEL/copyce/summary.json" "$TEL/copyce/ppt-stderr.txt" <<'PY'
import json, os, re, sys
p, ep = sys.argv[1], sys.argv[2]
if not os.path.exists(p): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(p)); ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
vc = s.get("video_census_last") or ""
m = re.search(r"readbacks (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms copy ([0-9.]+) ms", vc)
chk(bool(m), "video census line carries readbacks (host/bytes/wait/copy)")
if m:
    rb, host, mb, wait, copy = int(m.group(1)), int(m.group(2)), float(m.group(3)), float(m.group(4)), float(m.group(5))
    chk(rb > 0 and host == rb, "all surface readbacks use imported host pages (%d/%d)" % (host, rb))
    chk(copy <= 1.0, "no CPU copy in surface-out (%.1f ms)" % copy)
    print("  readback wait %.1f ms over %d readbacks = %.2f ms each (test54 meta baseline 8.82 ms), %.1f MB" %
          (wait, rb, wait / rb if rb else 0.0, mb))
err = open(ep, errors="replace").read() if os.path.exists(ep) else ""
for kind in ("image->image", "image->buffer", "buffer->image"):
    chk(("nvk: copy %s via the copy engine DMA" % kind) in err,
        "PowerPoint process logged the copy engine for %s" % kind)
chk(s.get("registered", 0) == 0 and s.get("not_registered", 0) >= 2, "NVDEC still default-off")
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "telemetry: PASS"; else echo "FAIL: telemetry checks"; fail=1; fi
fi

echo "== barcode video frame order / pacing (16 s, screen capture) =="
PACE="$RES/pace"; mkdir -p "$PACE"
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: nvmtltest did not finish cleanly"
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
