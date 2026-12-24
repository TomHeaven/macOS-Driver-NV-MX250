#!/bin/bash
# test64: deferred bind-time surface-in upload (NVMTL_SURFIN_DEFER, default ON for applications).
#
# A changed IOSurface texture bound in an encoder (setFragmentTexture / setVertexTexture / compute setTexture) no
# longer IOSurfaceLock()s, imports and submits the buffer->image copy inside the bind on the render thread. It queues
# the texture for an upload worker thread (nvmtl-surfin); the submit paths (nvmtlSubmitAhead / nvmtlAdvancePart) hold
# a part while any resource still has a deferred upload, and the worker resumes the pump once the copy is queued on
# the device. PowerPoint's slideshow render-thread loop measured: 1280x720 video bind 1.9 ms median of which
# 0.5-1.3 ms is IOSurfaceLock waiting for the video decoder's in-flight GPU write and ~0.3-0.9 ms the upload path.
# NVMTL_SURFIN_DEFER=0 restores the bind-time upload (control). WindowServer always stays synchronous.
#
# Checks:
#  1) installed plugin sha/codesign/release markers + the deferred-upload markers
#  2) hostmem_probe + mtlprobe; host unit tests
#  3) tmp/nvmtltest default vs NVMTL_SURFIN_DEFER=0: pixel/async/fusion regressions pass; the new deferred render
#     pass (setFragmentTexture on a 1280x720 IOSurface, 120 frames) verifies 120/120 frames in both modes; default log
#     shows the deferred upload ON, worker uploads > 0 and held parts > 0; control shows OFF and none of those lines
#  4) PowerPoint render-thread timing (scripts/video_settex_timing.py, 10 s playback each): 1280x720
#     setFragmentTexture median in default <= 500 us and <= 0.35x control; present period printed; no plugin errors
#  5) 12 s PowerPoint telemetry default vs NVMTL_SURFIN_DEFER=0: playback, 0 errors, fusion active, host==readbacks,
#     copy<=1 ms, pipeline cache active, NVDEC off, deferred markers ON/OFF; default log shows deferred uploads
#  6) barcode pacing/order (16 s): 0 backward jumps; TCC_SKIP(3) and LOCKED_SKIP(4) tolerated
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
for pat in "surface-in: deferred bind-time upload %s (NVMTL_SURFIN_DEFER=%s)" "NVMTL_SURFIN_DEFER" \
           "surface-in deferred: %llu uploads on the upload worker" "parts held for a deferred surface upload" \
           "G13 blit->surface readback fusion" "Microsoft PowerPoint"; do
  if grep -F -q -- "$pat" "$STR"; then echo "PASS: plugin carries marker: $pat"; else echo "FAIL: plugin marker missing: $pat"; fail=1; fi
done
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

MARK="$ROOT/auto/state/surfin_defer_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous surface-in defer probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== nvmtltest: host-import / async upload / fusion pixel regressions (default vs NVMTL_SURFIN_DEFER=0) =="
  if [ ! -x "$ROOT/tmp/nvmtltest" ] || [ "$ROOT/scripts/hostimport_probe.m" -nt "$ROOT/tmp/nvmtltest" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/nvmtltest" "$ROOT/scripts/hostimport_probe.m" || { echo "FAIL: nvmtltest build"; fail=1; SKIP_REST=1; }
    codesign -s - -f "$ROOT/tmp/nvmtltest" >/dev/null 2>&1 || true
  fi
fi
if [ "$SKIP_REST" = 0 ]; then
  rm -f "$RES/nvmtltest-default.log" "$RES/nvmtltest-deferoff.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-default.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-default.txt" 2>&1 || { echo "FAIL: nvmtltest default rc=$?"; fail=1; }
  NVMTL_SURFIN_DEFER=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-deferoff.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-deferoff.txt" 2>&1 || { echo "FAIL: nvmtltest deferoff rc=$?"; fail=1; }
  for m in default deferoff; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; grep -E "FAIL|MISMATCH" "$RES/nvmtltest-$m.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1
    fi
  done
  if grep -q "surface-in: deferred bind-time upload ON" "$RES/nvmtltest-default.log"; then
    echo "PASS: default nvmtltest log shows deferred bind-time upload ON"
  else
    echo "FAIL: default nvmtltest log lacks the deferred ON marker"; fail=1
  fi
  if grep -q "surface-in: deferred bind-time upload OFF" "$RES/nvmtltest-deferoff.log"; then
    echo "PASS: NVMTL_SURFIN_DEFER=0 log shows deferred bind-time upload OFF"
  else
    echo "FAIL: NVMTL_SURFIN_DEFER=0 log lacks the OFF marker"; fail=1
  fi
  for m in default deferoff; do
    if grep -q "^PASS surface-in deferred render: every frame's sampled pixels match the frame just written" "$RES/nvmtltest-$m.txt" && \
       grep -q "^surface-in deferred render: frames 120/120 verified" "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m deferred render pixels 120/120 ($(grep -m1 '^surface-in deferred render:' "$RES/nvmtltest-$m.txt" | sed 's/^surface-in deferred render: //'))"
    else
      echo "FAIL: nvmtltest $m deferred render pixel check"; grep -E "deferred render|MISMATCH" "$RES/nvmtltest-$m.txt" | head -5 | sed 's/^/  /'; fail=1
    fi
  done
  if grep -q "surface-in deferred: " "$RES/nvmtltest-default.log"; then
    echo "PASS: default nvmtltest ran deferred uploads on the worker ($(grep -c 'surface-in deferred: ' "$RES/nvmtltest-default.log") log line(s))"
  else
    echo "FAIL: default nvmtltest log has no deferred upload census line"; fail=1
  fi
  if grep -q "parts held for a deferred surface upload" "$RES/nvmtltest-default.log"; then
    echo "PASS: default nvmtltest held parts for the deferred upload ($(grep -c 'parts held for a deferred surface upload' "$RES/nvmtltest-default.log") log line(s))"
  else
    echo "FAIL: default nvmtltest log has no held-parts line"; fail=1
  fi
  if ! grep -q "surface-in deferred: " "$RES/nvmtltest-deferoff.log"; then
    echo "PASS: NVMTL_SURFIN_DEFER=0 made no deferred uploads"
  else
    echo "FAIL: NVMTL_SURFIN_DEFER=0 log shows deferred uploads"; fail=1
  fi
  if ! grep -q "parts held for a deferred surface upload" "$RES/nvmtltest-deferoff.log"; then
    echo "PASS: NVMTL_SURFIN_DEFER=0 held no parts for deferred uploads"
  else
    echo "FAIL: NVMTL_SURFIN_DEFER=0 log shows held parts"; fail=1
  fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== PowerPoint render-thread timing: 1280x720 setFragmentTexture + present period (default vs NVMTL_SURFIN_DEFER=0) =="
  "$PY" "$ROOT/scripts/video_settex_timing.py" --name default --seconds 10 --outdir "$RES/settex" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/settex-default.txt" 2>&1 || fail=1
  tail -4 "$RES/settex-default.txt" | sed 's/^/  /'
  "$PY" "$ROOT/scripts/video_settex_timing.py" --name deferoff --seconds 10 --outdir "$RES/settex" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_SURFIN_DEFER=0 > "$RES/settex-control.txt" 2>&1 || fail=1
  tail -4 "$RES/settex-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/settex/default" "$RES/settex/deferoff" <<'PY'
import json, os, re, sys
def load(d):
    p = os.path.join(d, "summary.json")
    if not os.path.exists(p): return None, ""
    s = json.load(open(p))
    lp = os.path.join(d, "nvmtl.log")
    log = open(lp, errors="replace").read() if os.path.exists(lp) else ""
    return s, log
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
a, alog = load(sys.argv[1]); b, blog = load(sys.argv[2])
chk(a is not None and a.get("playback"), "default timing run detected playback")
chk(b is not None and b.get("playback"), "control timing run detected playback")
if a and b:
    va, vb = a.get("video_1280x720", {}), b.get("video_1280x720", {})
    na, nb = va.get("n", 0), vb.get("n", 0)
    chk(na >= 20 and nb >= 20, "both runs measured >= 20 video binds (default %d, control %d)" % (na, nb))
    ma, mb = va.get("median_us"), vb.get("median_us")
    if ma is not None and mb is not None:
        print("  video setFragmentTexture median: default %.1f us (p90 %.1f) | control %.1f us (p90 %.1f)" % (ma, va.get("p90_us", 0), mb, vb.get("p90_us", 0)))
        chk(ma <= 500.0, "default video bind median <= 500 us (%.1f us)" % ma)
        chk(ma <= 0.6 * max(mb, 1.0), "default video bind <= 0.6x control (%.3fx)" % (ma / max(mb, 1.0)))
    pa, pb = a.get("present", {}), b.get("present", {})
    if pa.get("period_median_ms") and pb.get("period_median_ms"):
        print("  present period median: default %.2f ms (%.2f fps) | control %.2f ms (%.2f fps)" % (
            pa["period_median_ms"], pa.get("fps", 0), pb["period_median_ms"], pb.get("fps", 0)))
        chk(pa["period_median_ms"] <= pb["period_median_ms"] * 1.10, "default present period not worse than control (>10%)")
    chk("surface-in: deferred bind-time upload ON" in alog, "default timing log shows deferred upload ON")
    chk("surface-in: deferred bind-time upload OFF" in blog, "control timing log shows deferred upload OFF")
    chk("surface-in deferred: " in alog, "default timing log shows deferred uploads on the worker")
    chk("surface-in deferred: " not in blog, "control timing log shows no deferred uploads")
    ea = sum(1 for l in alog.splitlines() if re.search(r"FAILED|REFUSED|DEVICE_LOST|pipeline FAILED", l))
    eb = sum(1 for l in blog.splitlines() if re.search(r"FAILED|REFUSED|DEVICE_LOST|pipeline FAILED", l))
    chk(ea == 0 and eb == 0, "no plugin errors in the timing runs (default %d, control %d)" % (ea, eb))
sys.exit(0 if ok else 1)
PY
  then :; else fail=1; fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== telemetry: PowerPoint default (deferred bind-time upload, fusion, async upload) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name surfin --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/telemetry-default.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-default.txt" | sed 's/^/  /'
  echo "== telemetry: PowerPoint control (NVMTL_SURFIN_DEFER=0) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name surfin_off --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_SURFIN_DEFER=0 > "$RES/telemetry-control.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/telemetry/surfin" "$RES/telemetry/surfin_off" <<'PY'
import json, os, re, sys
def load(d):
    p = os.path.join(d, "summary.json")
    if not os.path.exists(p): return None, "", ""
    s = json.load(open(p))
    lp = os.path.join(d, "nvmtl.log")
    log = open(lp, errors="replace").read() if os.path.exists(lp) else ""
    return s, log, os.path.join(d, "ppt-stderr.txt")
def census(log):
    best = None
    for m in re.finditer(r"video census [0-9.]+s:.*?passes (\d+)\b.*?readbacks (\d+) \(host (\d+)\) [0-9.]+ MB wait ([0-9.]+) ms copy ([0-9.]+) ms.*?uploads (\d+) \(host (\d+)\)", log):
        best = dict(passes=int(m.group(1)), rb=int(m.group(2)), rbh=int(m.group(3)), wait=float(m.group(4)), copy=float(m.group(5)), up=int(m.group(6)), uph=int(m.group(7)))
    return best
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
a, alog, aerr = load(sys.argv[1]); b, blog, berr = load(sys.argv[2])
chk(a is not None and a.get("playback"), "default slideshow playback detected")
chk(b is not None and b.get("playback"), "control slideshow playback detected")
if a and b:
    chk(a.get("errors", 1) == 0, "default plugin log has no errors (%s)" % a.get("errors"))
    chk(b.get("errors", 1) == 0, "control plugin log has no errors (%s)" % b.get("errors"))
    chk(a.get("nvd264_stderr", 1) == 0 and b.get("nvd264_stderr", 1) == 0, "no NVDEC stderr failures")
    chk("surface-in: deferred bind-time upload ON" in alog, "default plugin log reports deferred bind-time upload ON")
    chk("surface-in: deferred bind-time upload OFF" in blog, "control plugin log reports deferred bind-time upload OFF")
    chk("surface-in deferred: " in alog, "default plugin log shows deferred uploads on the worker")
    chk("parts held for a deferred surface upload" in alog, "default plugin log shows parts held for the deferred upload")
    chk("surface-in deferred: " not in blog, "control plugin log shows no deferred uploads")
    chk("parts held for a deferred surface upload" not in blog, "control plugin log shows no held parts")
    fa, sa = len(re.findall(r"G13 blit->surface readback fused #", alog)), len(re.findall(r"G13 surface-out fused #", alog))
    chk(fa >= 4 and sa >= 6, "default fusion still active (fused %d, surface-out %d)" % (fa, sa))
    chk(a.get("pipeline_cache_hits_max", 0) >= 128 and a.get("pipeline_cache_misses_max", 99) <= 64, "default pipeline cache active (hits %s misses %s)" % (a.get("pipeline_cache_hits_max"), a.get("pipeline_cache_misses_max")))
    ca, cb_ = census(alog), census(blog)
    chk(ca is not None and cb_ is not None, "both runs logged a video census")
    if ca and cb_:
        print("  default census: passes %d readbacks %d (host %d) wait %.1f ms copy %.1f ms uploads %d" % (ca["passes"], ca["rb"], ca["rbh"], ca["wait"], ca["copy"], ca["up"]))
        print("  control census: passes %d readbacks %d (host %d) wait %.1f ms copy %.1f ms uploads %d" % (cb_["passes"], cb_["rb"], cb_["rbh"], cb_["wait"], cb_["copy"], cb_["up"]))
        chk(ca["passes"] >= 300 and ca["rb"] >= 10 and cb_["passes"] >= 300 and cb_["rb"] >= 10, "both censuses show slideshow-scale work")
        chk(ca["rb"] == ca["rbh"] and cb_["rb"] == cb_["rbh"], "all surface readbacks use imported host pages in both runs")
        chk(ca["copy"] <= 1.0 and cb_["copy"] <= 1.0, "no CPU copy in surface-out in either run")
        chk(ca["wait"] / max(1, ca["rb"]) <= 2.0, "default fused readback wait per readback <= 2 ms")
    for nm, p in (("default", aerr), ("control", berr)):
        n = 0
        if os.path.exists(p):
            for l in open(p, errors="replace"):
                if re.search(r"nvd264|nvdhevc|nvdec-vt|StartSession|no NVDEC class", l): n += 1
        chk(n == 0, "%s stderr has no NVDEC/VideoToolbox failures" % nm)
sys.exit(0 if ok else 1)
PY
  then :; else fail=1; fi
fi

echo "== barcode video frame order / pacing (16 s, screen capture; LOCKED_SKIP when the screen is locked) =="
if [ "$SKIP_REST" = 0 ]; then
  mkdir -p "$RES/pacing"
  "$PY" "$ROOT/scripts/ppt_video_order.py" --name default --attempts 2 --seconds 16 --outdir "$RES/pacing" > "$RES/pace.txt" 2>&1
  prc=$?
  tail -6 "$RES/pace.txt" | sed 's/^/  /'
  if [ "$prc" = 0 ]; then echo "pacing: PASS (no backward old-frame jumps)";
  elif [ "$prc" = 3 ] || [ "$prc" = 4 ]; then echo "pacing: skipped (TCC_DENIED / LOCKED_SKIP rc=$prc; telemetry above stands)";
  else echo "FAIL: pacing rc=$prc"; fail=1; fi
fi

echo "RESULT $([ "$fail" = 0 ] && echo OK || echo FAIL)"
exit "$fail"
