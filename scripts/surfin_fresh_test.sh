#!/bin/bash
# test68: deferred first upload of a fresh IOSurface (NVMTL_SURFIN_FRESH, default ON for applications).
#
# PowerPoint's decoder creates ~21 fresh 1280x720 IOSurface textures per playthrough. Their first bind took the
# synchronous surface-in path because the new private image rests in VK_IMAGE_LAYOUT_UNDEFINED until its first upload
# (the upload itself transitions UNDEFINED -> TRANSFER_DST -> SHADER_READ_ONLY). On the live slideshow each first bind
# blocked the render thread 5-16 ms (IOSurfaceLock wait for the decoder's in-flight GPU write + first host-page import);
# in tmp/nvmtltest the first setFragmentTexture measured 2.3-4.3 ms. Fresh render binds now queue for the nvmtl-surfin
# worker like every later frame; a compute bind or an attachment bind of the same texture in the same command buffer
# completes the pending upload synchronously (nvmtl_surface_in_complete_now) before prepare_sampled_image or a render
# pass touches the layout. NVMTL_SURFIN_FRESH=0 restores the synchronous first bind (A/B control).
#
# Checks:
#  1) installed plugin sha/codesign/release markers + the fresh-deferred markers
#  2) hostmem_probe + mtlprobe; host unit tests
#  3) tmp/nvmtltest default vs NVMTL_SURFIN_FRESH=0 vs NVMTL_SURFIN_DEFER=0: 120/120 deferred-render frame order and
#     4/4 mixed render->compute frame order in all three modes; default log shows fresh-deferred census lines (control
#     and deferoff do not); default first setFragmentTexture <= 1500 us and <= 0.5x NVMTL_SURFIN_FRESH=0
#  4) PowerPoint render-thread timing 10 s default vs NVMTL_SURFIN_FRESH=0: playback, >= 20 video binds; default log
#     shows fresh-deferred lines, control none; when the control window shows a fresh-surface spike (> 2 ms), default
#     video max <= 0.5x control max; no plugin errors
#  5) 12 s PowerPoint telemetry default vs NVMTL_SURFIN_FRESH=0: playback, 0 errors, fusion active, host==readbacks,
#     copy<=1 ms, NVDEC default-off, fresh-deferred lines default vs none control
#  6) barcode pacing/order 16 s: 0 backward jumps; TCC_SKIP(3) and LOCKED_SKIP(4) tolerated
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
for pat in "surface-in: deferred first upload of a fresh surface %s (NVMTL_SURFIN_FRESH=%s)" "NVMTL_SURFIN_FRESH" \
           "surface-in deferred fresh: %llu fresh surface first binds queued for the upload worker (%ux%u)" \
           "surface-in: deferred bind-time upload %s (NVMTL_SURFIN_DEFER=%s)" \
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

echo "== nvmtltest: fresh-surface deferred upload + frame-order regressions (default / fresh=0 / defer=0) =="
MARK="$ROOT/auto/state/surfin_fresh_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous surfin_fresh probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
  if [ ! -x "$ROOT/tmp/nvmtltest" ] || [ "$ROOT/scripts/hostimport_probe.m" -nt "$ROOT/tmp/nvmtltest" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/nvmtltest" "$ROOT/scripts/hostimport_probe.m" || { echo "FAIL: nvmtltest build"; fail=1; SKIP_REST=1; }
    codesign -s - -f "$ROOT/tmp/nvmtltest" >/dev/null 2>&1 || true
  fi
fi
if [ "$SKIP_REST" = 0 ]; then
  rm -f "$RES"/nvmtltest-*.log "$RES"/nvmtltest-*.txt
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-default.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-default.txt" 2>&1 || { echo "FAIL: nvmtltest default rc=$?"; fail=1; }
  NVMTL_SURFIN_FRESH=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-fresh0.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-fresh0.txt" 2>&1 || { echo "FAIL: nvmtltest fresh0 rc=$?"; fail=1; }
  NVMTL_SURFIN_DEFER=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-defer0.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-defer0.txt" 2>&1 || { echo "FAIL: nvmtltest defer0 rc=$?"; fail=1; }
  for m in default fresh0 defer0; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; grep -E "FAIL|MISMATCH" "$RES/nvmtltest-$m.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1
    fi
  done
  for m in default fresh0 defer0; do
    if grep -q "^PASS surface-in deferred render: every frame's sampled pixels match the frame just written" "$RES/nvmtltest-$m.txt" && \
       grep -q "^surface-in deferred render: frames 120/120 verified" "$RES/nvmtltest-$m.txt" && \
       grep -q "^PASS surface-in fresh mixed: render and compute both see the frame just written" "$RES/nvmtltest-$m.txt" && \
       grep -q "^surface-in fresh mixed render+compute: frames 4/4 verified" "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m frame order ($(grep -m1 '^surface-in deferred render:' "$RES/nvmtltest-$m.txt" | sed 's/^surface-in deferred render: //'); $(grep -m1 '^surface-in fresh mixed' "$RES/nvmtltest-$m.txt" | sed 's/^surface-in fresh mixed render+compute: //'))"
    else
      echo "FAIL: nvmtltest $m frame-order checks"; grep -E "deferred render|fresh mixed|MISMATCH" "$RES/nvmtltest-$m.txt" | head -6 | sed 's/^/  /'; fail=1
    fi
  done
  if "$PY" - "$RES" <<'PY'
import os, re, sys
res = sys.argv[1]
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
def read(n):
    p = os.path.join(res, n)
    try:
        return open(p, errors="replace").read()
    except OSError:
        return ""
logs = {m: read("nvmtltest-%s.log" % m) for m in ("default", "fresh0", "defer0")}
outs = {m: read("nvmtltest-%s.txt" % m) for m in ("default", "fresh0", "defer0")}
chk("surface-in: deferred bind-time upload ON" in logs["default"], "default log: deferred bind-time upload ON")
chk("surface-in: deferred first upload of a fresh surface ON" in logs["default"], "default log: fresh first upload ON")
chk("surface-in deferred fresh: " in logs["default"], "default log: fresh surface first binds were queued (%d census lines)" % len(re.findall(r"surface-in deferred fresh: ", logs["default"])))
chk("surface-in deferred: " in logs["default"], "default log: deferred uploads on the worker")
chk("surface-in: deferred first upload of a fresh surface OFF" in logs["fresh0"], "fresh=0 log: fresh first upload OFF")
chk("surface-in deferred fresh: " not in logs["fresh0"], "fresh=0 log: no fresh-deferred census")
chk("surface-in: deferred bind-time upload ON" in logs["fresh0"], "fresh=0 log: deferred bind-time upload still ON (later frames)")
chk("surface-in deferred: " in logs["fresh0"], "fresh=0 log: later frames still deferred")
chk("surface-in: deferred bind-time upload OFF" in logs["defer0"], "defer=0 log: deferred bind-time upload OFF")
chk("surface-in deferred: " not in logs["defer0"], "defer=0 log: no deferred uploads")
chk("surface-in deferred fresh: " not in logs["defer0"], "defer=0 log: no fresh-deferred census")
def render_t(m):
    mm = re.search(r"surface-in deferred render: frames (\d+)/(\d+) verified; setFragmentTexture avg ([0-9.]+) us \(first ([0-9.]+) us, max ([0-9.]+) us, >1ms (\d+)\)", outs[m])
    return tuple(float(x) for x in (mm.group(4), mm.group(5), mm.group(6))) if mm else None
def mixed_t(m):
    mm = re.search(r"surface-in fresh mixed render\+compute: frames (\d+)/(\d+) verified; first setFragmentTexture ([0-9.]+) us", outs[m])
    return float(mm.group(3)) if mm else None
rt = {m: render_t(m) for m in outs}
mt = {m: mixed_t(m) for m in outs}
for m in ("default", "fresh0", "defer0"):
    chk(rt[m] is not None and mt[m] is not None, "%s: timing lines parsed" % m)
if all(rt.values()) and all(mt[m] is not None for m in mt):
    print("  first setFragmentTexture: default %.1f us (max %.1f, >1ms %d), fresh=0 %.1f us (max %.1f, >1ms %d), defer=0 %.1f us | mixed: default %.1f us, fresh=0 %.1f us" % (
        rt["default"][0], rt["default"][1], int(rt["default"][2]), rt["fresh0"][0], rt["fresh0"][1], int(rt["fresh0"][2]),
        rt["defer0"][0], mt["default"], mt["fresh0"]))
    if rt["fresh0"][0] > 500.0:
        chk(rt["default"][0] <= 0.5 * rt["fresh0"][0], "default first bind <= 0.5x fresh=0 (%.3fx, %.1f vs %.1f us)" % (
            rt["default"][0] / rt["fresh0"][0], rt["default"][0], rt["fresh0"][0]))
    else:
        chk(rt["default"][0] <= 1500.0, "default first setFragmentTexture <= 1500 us (%.1f us; fresh=0 %.1f us too fast to ratio)" % (rt["default"][0], rt["fresh0"][0]))
    if mt["fresh0"] > 500.0 and mt["default"] > 0:
        chk(mt["default"] <= 0.5 * mt["fresh0"], "mixed first bind <= 0.5x fresh=0 (%.3fx)" % (mt["default"] / mt["fresh0"]))
sys.exit(0 if ok else 1)
PY
  then :; else fail=1; fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== PowerPoint render-thread timing: 1280x720 setFragmentTexture + present period (default vs NVMTL_SURFIN_FRESH=0) =="
  "$PY" "$ROOT/scripts/video_settex_timing.py" --name fresh --seconds 10 --outdir "$RES/settex" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/settex-default.txt" 2>&1 || fail=1
  tail -4 "$RES/settex-default.txt" | sed 's/^/  /'
  "$PY" "$ROOT/scripts/video_settex_timing.py" --name freshoff --seconds 10 --outdir "$RES/settex" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_SURFIN_FRESH=0 > "$RES/settex-control.txt" 2>&1 || fail=1
  tail -4 "$RES/settex-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/settex/fresh" "$RES/settex/freshoff" <<'PY'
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
    da, db = va.get("max_us"), vb.get("max_us")
    oa, ob = va.get("over1ms", 0), vb.get("over1ms", 0)
    if ma is not None and mb is not None:
        print("  video setFragmentTexture: default median %.1f us (p90 %.1f, max %.1f, >1ms %s) | control median %.1f us (p90 %.1f, max %.1f, >1ms %s)" % (
            ma, va.get("p90_us", 0), da or 0, oa, mb, vb.get("p90_us", 0), db or 0, ob))
        chk(ma <= 500.0, "default video bind median <= 500 us (%.1f us)" % ma)
        if db and db > 2000.0 and da is not None:
            chk(da <= 0.5 * db, "default video bind max <= 0.5x control max (%.3fx)" % (da / db))
        else:
            print("  control max %.1f us shows no fresh-surface spike in this window; ratio skipped" % (db or 0))
        if ob:
            chk(oa <= ob, "default video binds >1ms (%s) <= control (%s)" % (oa, ob))
    chk("surface-in: deferred bind-time upload ON" in alog, "default timing log shows deferred upload ON")
    chk("surface-in: deferred first upload of a fresh surface ON" in alog, "default timing log shows fresh first upload ON")
    chk("surface-in deferred fresh: " in alog, "default timing log shows fresh-deferred census lines")
    chk("surface-in: deferred first upload of a fresh surface OFF" in blog, "control timing log shows fresh first upload OFF")
    chk("surface-in deferred fresh: " not in blog, "control timing log shows no fresh-deferred census")
    ea = sum(1 for l in alog.splitlines() if re.search(r"FAILED|REFUSED|DEVICE_LOST|pipeline FAILED", l))
    eb = sum(1 for l in blog.splitlines() if re.search(r"FAILED|REFUSED|DEVICE_LOST|pipeline FAILED", l))
    chk(ea == 0 and eb == 0, "no plugin errors in the timing runs (default %d, control %d)" % (ea, eb))
sys.exit(0 if ok else 1)
PY
  then :; else fail=1; fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== telemetry: PowerPoint default (fresh first upload deferred) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name fresh --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/telemetry-default.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-default.txt" | sed 's/^/  /'
  echo "== telemetry: PowerPoint control (NVMTL_SURFIN_FRESH=0) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name fresh_off --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_SURFIN_FRESH=0 > "$RES/telemetry-control.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/telemetry/fresh" "$RES/telemetry/fresh_off" <<'PY'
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
    chk("surface-in: deferred bind-time upload ON" in alog and "surface-in: deferred bind-time upload ON" in blog, "both plugin logs report deferred bind-time upload ON")
    chk("surface-in: deferred first upload of a fresh surface ON" in alog, "default plugin log reports fresh first upload ON")
    chk("surface-in: deferred first upload of a fresh surface OFF" in blog, "control plugin log reports fresh first upload OFF")
    nf_a = len(re.findall(r"surface-in deferred fresh: ", alog))
    nf_b = len(re.findall(r"surface-in deferred fresh: ", blog))
    chk(nf_a > 0, "default plugin log shows fresh-deferred census lines (%d)" % nf_a)
    chk(nf_b == 0, "control plugin log shows no fresh-deferred census lines (%d)" % nf_b)
    chk("surface-in deferred: " in alog and "parts held for a deferred surface upload" in alog, "default plugin log shows deferred uploads and held parts")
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
  "$PY" "$ROOT/scripts/ppt_video_order.py" --name fresh --attempts 2 --seconds 16 --outdir "$RES/pacing" > "$RES/pace.txt" 2>&1
  prc=$?
  tail -6 "$RES/pace.txt" | sed 's/^/  /'
  if [ "$prc" = 0 ]; then echo "pacing: PASS (no backward old-frame jumps)";
  elif [ "$prc" = 3 ] || [ "$prc" = 4 ]; then echo "pacing: skipped (TCC_DENIED / LOCKED_SKIP rc=$prc; telemetry above stands)";
  else echo "FAIL: pacing rc=$prc"; fail=1; fi
fi

echo "RESULT $([ "$fail" = 0 ] && echo OK || echo FAIL)"
exit "$fail"
