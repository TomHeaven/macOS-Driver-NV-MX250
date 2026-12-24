#!/bin/bash
# test53: NVRMLegacy implements NV_ESC_REGISTER_FD (device node -> control node peer) so NVK's b72 host-pointer import
# probe succeeds, NVK advertises VK_EXT_external_memory_host, and NVMTL takes its zero-copy / host-pages paths:
#  1) installed NVRMLegacy signature + hostmem_probe + mtlprobe regression (scripts/hostmem_test.sh, panic-marker guarded)
#  2) tmp/nvmtltest (hostimport_probe.m): newBufferWithBytesNoCopy zero-copy import read by a compute kernel, plus
#     IOSurface clears read back from the surface's own pages (256x256, 1024x1024, and 3000x2000 whose logical
#     allocation size 24,000,000 is NOT page-rounded); plugin log says host-pointer import ON and IMPORTED
#  3) ioreg NVRMLegacy: hostFdPeers>=1, hostMemAllocs>=1, hostMemBytes>=65536
#  4) capture-free PowerPoint telemetry (12 s): the video census shows surface readbacks through imported host pages
#     (host == readbacks) with no CPU copy, NVDEC still default-off, no errors
#  5) 16 s barcode playback pacing (ScreenCap): no backward old-frame jumps; TCC_SKIP (rc=3) tolerated
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
mkdir -p "$RES"

echo "== installed NVRMLegacy =="
shasum -a 256 /Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy || fail=1
if codesign --verify --strict /Library/Extensions/NVRMLegacy.kext; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

MARK="$ROOT/auto/state/hostimport_inflight"
if [ -f "$MARK" ]; then
  echo "FAIL: the previous host-import attempt did not finish (kernel panic or hang); skipping nvmtltest/telemetry/pacing to avoid a panic loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1
  SKIP_HOSTIMPORT=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  SKIP_HOSTIMPORT=0
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi

echo "== nvmtltest: buffer + IOSurface host import =="
if [ "$SKIP_HOSTIMPORT" = 1 ]; then
  echo "SKIPPED: previous host-import attempt failed"
elif [ ! -x "$ROOT/tmp/nvmtltest" ]; then
  echo "FAIL: tmp/nvmtltest missing"; fail=1
else
  rm -f "$RES/hostimport-nvmtl.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/hostimport-nvmtl.log" \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/nvmtltest" > "$RES/hostimport.txt" 2>&1 || { echo "FAIL: nvmtltest rc=$?"; fail=1; }
  grep -E "PASS |FAIL |RESULT|readback:|mismatch" "$RES/hostimport.txt" | sed 's/^/  /'
  if grep -q "^RESULT OK" "$RES/hostimport.txt"; then echo "PASS: nvmtltest RESULT OK"; else echo "FAIL: nvmtltest no RESULT OK"; fail=1; fi
  LOG="$RES/hostimport-nvmtl.log"
  if [ -f "$LOG" ]; then
    if grep -q "newBufferWithBytesNoCopy: imports the caller's pages (VK_EXT_external_memory_host)" "$LOG"; then
      echo "PASS: plugin reports host-pointer import ON (VK_EXT_external_memory_host)"
    else
      echo "FAIL: plugin did not enable host-pointer import"; grep -n "newBufferWithBytesNoCopy" "$LOG" | head -3 | sed 's/^/  /'; fail=1
    fi
    if grep -q "newBufferWithBytesNoCopy: IMPORTED the caller's pages" "$LOG"; then
      echo "PASS: newBufferWithBytesNoCopy imported the caller's pages zero-copy"
    else
      echo "FAIL: no zero-copy buffer import logged"; fail=1
    fi
    if grep -q "must COPY" "$LOG"; then echo "FAIL: plugin still reports must COPY"; fail=1; fi
    if grep -qE "readback FAILED|surface-out: IOSurfaceLock FAILED" "$LOG"; then echo "FAIL: surface-out failure logged"; fail=1; fi
  else
    echo "FAIL: missing $LOG"; fail=1
  fi
fi

echo "== ioreg NVRMLegacy host import diagnostics =="
IOR="$RES/ioreg-nvrmlegacy.txt"
ioreg -r -c NVRMLegacy -l -w 0 > "$IOR" 2>/dev/null || true
"$PY" - "$IOR" <<'PY' || fail=1
import re, sys
try: s = open(sys.argv[1], errors="replace").read()
except OSError: s = ""
def val(k):
    m = re.search(r'"%s" = (\d+)' % k, s)
    return int(m.group(1)) if m else 0
p, a, b = val("hostFdPeers"), val("hostMemAllocs"), val("hostMemBytes")
print("  hostFdPeers=%d hostMemAllocs=%d hostMemBytes=%d" % (p, a, b))
ok = p >= 1 and a >= 1 and b >= 65536
print(("PASS" if ok else "FAIL") + ": NVRMLegacy recorded control/device peer registration and host imports")
sys.exit(0 if ok else 1)
PY

echo "== telemetry: PowerPoint video path with host import (12 s) =="
TEL="$RES/telemetry"; mkdir -p "$TEL"
if [ "$SKIP_HOSTIMPORT" = 1 ]; then
  echo "SKIPPED: previous host-import attempt failed"
else
"$PY" "$ROOT/scripts/video_telemetry.py" --name hostimport --seconds 12 --outdir "$TEL" > "$RES/telemetry.txt" 2>&1 || fail=1
tail -2 "$RES/telemetry.txt" | sed 's/^/  /'
if "$PY" - "$TEL/hostimport/summary.json" <<'PY'
import json, os, re, sys
p = sys.argv[1]
if not os.path.exists(p): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(p)); ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
n = s.get("nvmtl") or {}
vc = s.get("video_census_last") or ""
m = re.search(r"readbacks (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms copy ([0-9.]+) ms", vc)
chk(bool(m), "video census line carries readbacks (host/bytes/wait/copy)")
if m:
    rb, host, mb, wait, copy = int(m.group(1)), int(m.group(2)), float(m.group(3)), float(m.group(4)), float(m.group(5))
    chk(rb > 0, "surface readbacks occurred (%d in the census window)" % rb)
    chk(host == rb and host > 0, "every surface readback used imported host pages (host %d/%d)" % (host, rb))
    chk(copy <= 1.0, "no CPU copy in surface-out (copy %.1f ms in the census window)" % copy)
    print("  census wait %.1f ms, %s MB" % (wait, mb))
txt = ""
lp = os.path.join(os.path.dirname(p), "nvmtl.log")
if os.path.exists(lp): txt = open(lp, errors="replace").read()
chk("newBufferWithBytesNoCopy: imports the caller's pages (VK_EXT_external_memory_host)" in txt,
    "PowerPoint plugin enabled host-pointer import")
chk(s.get("registered", 0) == 0 and s.get("not_registered", 0) >= 2, "NVDEC still default-off")
chk(s.get("nvd264_stderr", 0) == 0 and s.get("vt_session_stderr", 0) == 0, "no nvd264/StartSession stderr")
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "telemetry: PASS"; else echo "FAIL: telemetry checks"; fail=1; fi
fi

echo "== barcode video frame order / pacing (16 s, screen capture) =="
PACE="$RES/pace"; mkdir -p "$PACE"
if [ "$SKIP_HOSTIMPORT" = 1 ]; then
  echo "SKIPPED: previous host-import attempt failed"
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
if [ -f "$MARK" ] && [ "$SKIP_HOSTIMPORT" = 0 ]; then mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || true; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
