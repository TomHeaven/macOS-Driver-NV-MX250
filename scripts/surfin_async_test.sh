#!/bin/bash
# test57: asynchronous host-pages surface-in upload (NVMTL_ASYNC_SURFACE_UPLOAD, on for applications).
#
# The surface-in copy of a CPU-written IOSurface ("G13 surface-in", the 1280x720 video frame path in PowerPoint) used
# to submit its copy engine DMA from the imported surface pages and WAIT for the fence on the render thread
# (~3.2 ms median / up to 15.7 ms p90 per video frame in PowerPoint; probe: 3.3 ms per setTexture on a 1280x720 IOSurface).
# The plugin now submits that copy without waiting and hands the handle to a reaper thread, which waits for the fence,
# releases the source import (unless it is the surface's cache) and invokes a completion callback that drops the
# IOSurface read lock - so the pages stay pinned and read-locked until the copy engine has finished reading them,
# without the render thread waiting for the GPU copy. A later upload, readback, surface-out, migration or destroy on the
# image waits for the reaper through the image's up_token (and NVMTLTexture dealloc drains it before dropping _hostPages).
# NVMTL_ASYNC_SURFACE_UPLOAD=0 keeps the old synchronous path (also the WindowServer policy).
#
# Checks:
#  1) installed plugin sha/codesign/release markers + async surface upload marker (adaptive descriptor batches still in)
#  2) hostmem_probe + mtlprobe regression; host unit tests (schedule policy, upload lifetimes, import cache)
#  3) tmp/nvmtltest 1280x720 IOSurface x 120 frames: every sampled frame matches the IOSurface contents (no stale/torn
#     frame; immediate getBytes after a committed upload sees the pending frame), async setTexture much shorter than the
#     synchronous control (NVMTL_ASYNC_SURFACE_UPLOAD=0)
#  4) 12 s PowerPoint telemetry default: playback detected, host-import uploads/readbacks, upload wait <= 1.0 ms/upload
#     (synchronous baseline ~1.68 ms), submit census shows the async imported-pages upload, NVDEC default-off, no errors;
#     control run with NVMTL_ASYNC_SURFACE_UPLOAD=0 shows the higher synchronous wait and the non-async census key
#  5) barcode pacing/order (16 s): 0 backward jumps; TCC_SKIP (rc=3) and LOCKED_SKIP (rc=4, locked console session where
#     screen capture only sees the lock-screen wallpaper) are tolerated; telemetry above stands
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
if grep -q "surface upload async (imported pages)" "$STR" && grep -q "nvmtl-hostup" "$STR"; then
  echo "PASS: plugin carries the asynchronous host-pages surface upload"
else echo "FAIL: async surface upload markers missing"; fail=1; fi
if grep -q "adaptive batches from 2 up to" "$STR"; then echo "PASS: adaptive descriptor batch code still present"; else echo "FAIL: adaptive descriptor batch marker missing"; fail=1; fi
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then echo "PASS: release build markers"; else echo "FAIL: release markers"; fail=1; fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== host unit tests: schedule policy, upload lifetimes, import cache =="
for t in test_schedule_policy test_tex_upload test_import_cache; do
  if xcrun clang -I "$ROOT/src/nullmoth-nvidia-macos-driver/plugin" "$ROOT/src/nullmoth-nvidia-macos-driver/tools/$t.c" \
       -o "$ROOT/tmp/$t" 2> "$RES/$t.build.err" && "$ROOT/tmp/$t" > "$RES/$t.out" 2>&1; then
    echo "PASS: $t ($(grep -cE '^(ok|PASS)' "$RES/$t.out" | tr -d ' ') checks)"
  else
    echo "FAIL: $t"; tail -5 "$RES/$t.out" 2>/dev/null | sed 's/^/  /'; tail -5 "$RES/$t.build.err" 2>/dev/null | sed 's/^/  /'; fail=1
  fi
done

echo "== nvmtltest: asynchronous surface-in ping-pong (1280x720 IOSurface x 120 frames) =="
MARK="$ROOT/auto/state/surfin_async_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous surface-in probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
  if [ ! -x "$ROOT/tmp/nvmtltest" ] || [ "$ROOT/scripts/hostimport_probe.m" -nt "$ROOT/tmp/nvmtltest" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/nvmtltest" "$ROOT/scripts/hostimport_probe.m" || { echo "FAIL: nvmtltest build"; fail=1; SKIP_REST=1; }
  fi
fi
if [ "$SKIP_REST" = 0 ]; then
  rm -f "$RES/nvmtltest-async.log" "$RES/nvmtltest-sync.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-async.log" \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-async.txt" 2>&1 || { echo "FAIL: nvmtltest async rc=$?"; fail=1; }
  NVMTL_ASYNC_SURFACE_UPLOAD=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-sync.log" \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-sync.txt" 2>&1 || { echo "FAIL: nvmtltest sync rc=$?"; fail=1; }
  grep -E "surface-in async|RESULT" "$RES/nvmtltest-async.txt" | sed 's/^/  async: /' || true
  grep -E "surface-in async|RESULT" "$RES/nvmtltest-sync.txt" | sed 's/^/  sync:  /' || true
  for m in async sync; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; fail=1; SKIP_REST=1
    fi
  done
  if grep -q "async surface upload ON" "$RES/nvmtltest-async.log"; then echo "PASS: default run enables async surface upload"; else echo "FAIL: default run did not enable async surface upload"; fail=1; fi
  if grep -q "async surface upload OFF" "$RES/nvmtltest-sync.log"; then echo "PASS: NVMTL_ASYNC_SURFACE_UPLOAD=0 disables it"; else echo "FAIL: =0 did not disable async surface upload"; fail=1; fi
  if "$PY" - "$RES/nvmtltest-async.txt" "$RES/nvmtltest-sync.txt" <<'PY'
import re, sys
def parse(p):
    t = open(p, errors="replace").read()
    m = re.search(r"surface-in async: frames (\d+)/(\d+) verified; setTexture avg ([0-9.]+) us \(p90 ([0-9.]+)\), encode avg ([0-9.]+) us, commit\+wait avg ([0-9.]+) us", t)
    return (int(m.group(1)), int(m.group(2)), float(m.group(3)), float(m.group(4))) if m else None
a = parse(sys.argv[1]); b = parse(sys.argv[2]); ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
chk(a is not None and b is not None, "both runs reported surface-in timing lines")
if a and b:
    chk(a[0] == 120 and a[1] == 120 and b[0] == 120 and b[1] == 120,
        "all 120 frames verified in both runs (async %d/%d, sync %d/%d)" % (a[0], a[1], b[0], b[1]))
    print("  setTexture avg: async %.1f us (p90 %.1f) vs sync %.1f us (p90 %.1f) -> %.2fx" %
          (a[2], a[3], b[2], b[3], (b[2] / a[2]) if a[2] else 0.0))
    chk(a[2] * 1.5 <= b[2] and (b[2] - a[2]) >= 500.0,
        "async setTexture is much shorter than the synchronous GPU round trip (%.1f us vs %.1f us)" % (a[2], b[2]))
    chk(a[3] <= 2000.0, "async setTexture p90 stays low (%.1f us)" % a[3])
sys.exit(0 if ok else 1)
PY
  then :; else fail=1; SKIP_REST=1; fi
fi

echo "== telemetry: PowerPoint default (async host surface upload, 12 s) =="
TEL="$RES/telemetry"; mkdir -p "$TEL"
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: probe did not finish cleanly"
else
TEL_RC=0
"$RUN_TIMEOUT" 300 "$PY" "$ROOT/scripts/video_telemetry.py" --name async --seconds 12 --playback-timeout 120 --attempts 2 --outdir "$TEL" > "$RES/telemetry-async.txt" 2>&1 || TEL_RC=$?
tail -3 "$RES/telemetry-async.txt" | sed 's/^/  /'
if [ "$TEL_RC" != 0 ]; then echo "FAIL: telemetry async rc=$TEL_RC"; fail=1; fi
if "$PY" - "$TEL/async/summary.json" "$TEL/async/nvmtl.log" <<'PY'
import json, os, re, sys
sp, lp = sys.argv[1], sys.argv[2]
if not os.path.exists(sp): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(sp)); ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
chk(s.get("playback") is True, "slideshow playback detected (%.1f s, attempt %s)" % (s.get("playback_detect_s") or -1, s.get("attempt")))
vc = s.get("video_census_last") or ""
m = re.search(r"passes (\d+) .*?readbacks (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms copy ([0-9.]+) ms \| uploads (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms", vc)
chk(bool(m), "video census line carries passes/readbacks/uploads")
if m:
    passes, rb, hrb, copy = int(m.group(1)), int(m.group(2)), int(m.group(3)), float(m.group(6))
    up, hup, upw = int(m.group(7)), int(m.group(8)), float(m.group(10))
    chk(passes >= 300, "slideshow renders full-screen passes (%d in 2 s)" % passes)
    chk(rb > 0 and hrb == rb, "all surface readbacks use imported host pages (%d/%d)" % (hrb, rb))
    chk(copy <= 1.0, "no CPU copy in surface-out (%.1f ms)" % copy)
    chk(up > 0 and hup == up, "all surface uploads use imported host pages (%d/%d)" % (hup, up))
    avg = upw / up if up else 999.0
    print("  upload wait total %.1f ms over %d = %.3f ms/upload (synchronous baseline ~1.68 ms)" % (upw, up, avg))
    chk(avg <= 1.0, "render thread upload wait <= 1.0 ms/upload (%.3f ms)" % avg)
txt = open(lp, errors="replace").read() if os.path.exists(lp) else ""
chk("async surface upload ON" in txt, "plugin log reports async surface upload ON")
brk = (s.get("nvmtl") or {}).get("submission_breakdown") or {}
chk(any("surface upload async (imported pages)" in k and v > 0 for k, v in brk.items()) or "surface upload async (imported pages)" in txt,
    "submit census shows async imported-pages surface uploads")
chk(s.get("registered", 0) == 0 and s.get("not_registered", 0) >= 2, "NVDEC still default-off")
chk(s.get("nvd264_stderr", 0) == 0 and s.get("vt_session_stderr", 0) == 0, "no nvd264/StartSession stderr")
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "telemetry async: PASS"; else echo "FAIL: telemetry async checks"; fail=1; fi
fi

echo "== telemetry: PowerPoint control (NVMTL_ASYNC_SURFACE_UPLOAD=0, 12 s) =="
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: probe did not finish cleanly"
else
TEL_RC=0
"$RUN_TIMEOUT" 300 "$PY" "$ROOT/scripts/video_telemetry.py" --name sync --seconds 12 --playback-timeout 120 --attempts 2 --env NVMTL_ASYNC_SURFACE_UPLOAD=0 --outdir "$TEL" > "$RES/telemetry-sync.txt" 2>&1 || TEL_RC=$?
tail -3 "$RES/telemetry-sync.txt" | sed 's/^/  /'
if [ "$TEL_RC" != 0 ]; then echo "FAIL: telemetry sync rc=$TEL_RC"; fail=1; fi
if "$PY" - "$TEL/async/summary.json" "$TEL/sync/summary.json" "$TEL/sync/nvmtl.log" <<'PY'
import json, os, re, sys
ap, sp, lp = sys.argv[1], sys.argv[2], sys.argv[3]
if not os.path.exists(sp): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(sp)); ok = True
a = json.load(open(ap)) if os.path.exists(ap) else {}
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
chk(s.get("playback") is True, "control slideshow playback detected (%.1f s, attempt %s)" % (s.get("playback_detect_s") or -1, s.get("attempt")))
def upavg(x):
    m = re.search(r"uploads (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms", x.get("video_census_last") or "")
    return (int(m.group(1)), int(m.group(2)), float(m.group(4)) / int(m.group(1))) if m and int(m.group(1)) else (0, 0, 999.0)
up, hup, avg = upavg(s)
chk(up > 0 and hup == up, "control surface uploads use imported host pages (%d/%d)" % (hup, up))
print("  control upload wait = %.3f ms/upload" % avg)
chk(avg >= 0.7, "synchronous control waits for the GPU copy (%.3f ms/upload)" % avg)
au, ah, aavg = upavg(a)
print("  async vs sync upload wait: %.3f ms vs %.3f ms (%.2fx)" % (aavg, avg, (avg / aavg) if aavg else 0.0))
chk(aavg < 999.0 and avg >= aavg * 1.5, "control wait is at least 1.5x the async wait (%.3f ms vs %.3f ms)" % (avg, aavg))
txt = open(lp, errors="replace").read() if os.path.exists(lp) else ""
chk("async surface upload OFF" in txt, "control plugin log reports async surface upload OFF")
brk = (s.get("nvmtl") or {}).get("submission_breakdown") or {}
chk(any(k.strip() == "surface upload (imported pages)" and v > 0 for k, v in brk.items()) or "surface upload (imported pages)" in txt,
    "control submit census shows the synchronous imported-pages upload")
chk(s.get("registered", 0) == 0 and s.get("not_registered", 0) >= 2, "control NVDEC still default-off")
chk(s.get("errors", 1) == 0, "control no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "telemetry control: PASS"; else echo "FAIL: telemetry control checks"; fail=1; fi
fi

echo "== barcode video frame order / pacing (16 s, screen capture; LOCKED_SKIP when the screen is locked) =="
PACE="$RES/pace"; mkdir -p "$PACE"
if [ "$SKIP_REST" = 1 ]; then
  echo "SKIPPED: probe did not finish cleanly"
else
PACE_RC=0
"$PY" "$ROOT/scripts/video_pace_bench.py" --name nvmtl --seconds 16 --attempts 2 --outdir "$PACE" \
      --config "nvmtl:1:" > "$RES/pace.txt" 2>&1 || PACE_RC=$?
case "$PACE_RC" in
  0) echo "pacing: PASS (no backward old-frame jumps)"
     grep -E '^\{"name"' "$RES/pace.txt" | tail -1 | sed 's/^/  /' || true ;;
  3) echo "TCC_SKIP: Screen Recording denied in this context (pacing not measured; telemetry above stands)" ;;
  4) echo "LOCKED_SKIP: console session screen is locked (on-screen barcode capture cannot see the slideshow; telemetry above stands)"
     tail -1 "$RES/pace.txt" | sed 's/^/  /' || true ;;
  *) echo "FAIL: barcode playback pacing/order test rc=$PACE_RC"; fail=1
     tail -5 "$RES/pace.txt" | sed 's/^/  /' || true ;;
esac
fi
if [ -f "$MARK" ] && [ "$SKIP_REST" = 0 ]; then mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || true; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
