#!/bin/bash
# test63: plugin render-thread CPU overhead, round 2 — the per-command-buffer resource set and the commit/finish paths.
#
# Profiling PowerPoint's slideshow render loop (tmp/tp_probe.dylib, per-call durations of the live NVMTL calls) showed
# the plugin accounts for ~9-10 ms of the ~30 ms CPU encode phase per present (33 single-draw command buffers + blit):
# commit ~4.2 ms (35 commits, p50 90 us), renderCommandEncoder ~1.7 ms, setFragmentTexture ~2.6 ms (one 1280x720
# IOSurface upload ~1.9 ms + 28 small binds), PSO ~0.9 ms, sampler ~0.25 ms. Each single-draw CB added ~6 resources to
# its NVMTLResSet, which created a CFMutableSet on the first add and hashed every member.
# Changes:
#  - NVMTLObjects.m: NVMTLResSet small sets (<= 16 members) live in an inline array (CFRetain ownership like the CFSet,
#    linear identity lookup, dense fast enumeration, no allocation until promotion at 17); promotes to the identity
#    CFSet beyond 16. Env A/B: NVMTL_RESSET_INLINE=0 forces the old always-CFSet storage.
#  - NVMTLEventSync.m / NVMTLObjects.m: a command buffer seals no surface write (32 of PowerPoint's 35 commits) skips
#    surface_register_writes / nvmtl_busy_mark_commit / nvmtl_surface_finish_writes and the ws pending-marks loop
#    entirely (_hasSurfaceWrites); the seal moves _scratch into the part instead of copying the array; nvmtl_ws_part_landed
#    returns early for parts without surfaces and the deferred-publication array is allocated lazily; callback groups are
#    created on the first handler (a handler-less CB allocates none).
#
# Checks:
#  1) installed plugin sha/codesign/release markers + new markers (resset inline, NVMTL_RESSET_INLINE)
#  2) hostmem_probe + mtlprobe regression; host unit tests
#  3) tmp/nvmtltest (scripts/hostimport_probe.m) default vs NVMTL_RESSET_INLINE=0: all pixel/async/fusion tests pass and
#     the logs show the inline storage ON vs OFF
#  4) desc_batch_probe wall + thread-CPU timings (medians of 4 interleaved runs each) default vs NVMTL_RESSET_INLINE=0:
#     RESULT OK in all; default thread-CPU encode <= 0.99x control (same process work minus the CFSet churn)
#  5) 12 s PowerPoint telemetry default vs NVMTL_RESSET_INLINE=0: playback detected, 0 errors, fusion active,
#     host==readbacks, copy<=1 ms, NVDEC default-off, caches active; default log shows inline ON, control OFF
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
for pat in "resset: inline small-set storage %s (NVMTL_RESSET_INLINE=%s)" "NVMTL_RESSET_INLINE" \
           "G13 blit->surface readback fusion" "adaptive batches from 2 up to" "binding table pool %s (NVMTL_BT_POOL=%s)" \
           "Microsoft PowerPoint"; do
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

echo "== nvmtltest: host-import / async upload / fusion pixel regressions (default vs NVMTL_RESSET_INLINE=0) =="
MARK="$ROOT/auto/state/resset_cpu_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous resset_cpu probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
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
  rm -f "$RES/nvmtltest-default.log" "$RES/nvmtltest-inlineoff.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-default.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-default.txt" 2>&1 || { echo "FAIL: nvmtltest default rc=$?"; fail=1; }
  NVMTL_RESSET_INLINE=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-inlineoff.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-inlineoff.txt" 2>&1 || { echo "FAIL: nvmtltest inlineoff rc=$?"; fail=1; }
  for m in default inlineoff; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; grep -E "FAIL|MISMATCH" "$RES/nvmtltest-$m.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1
    fi
  done
  if grep -q "inline small-set storage ON" "$RES/nvmtltest-default.log"; then
    echo "PASS: default nvmtltest log shows inline small-set storage ON"
  else
    echo "FAIL: default nvmtltest log lacks the inline storage ON marker"; fail=1
  fi
  if grep -q "inline small-set storage OFF" "$RES/nvmtltest-inlineoff.log"; then
    echo "PASS: NVMTL_RESSET_INLINE=0 log shows inline small-set storage OFF"
  else
    echo "FAIL: NVMTL_RESSET_INLINE=0 log lacks the OFF marker"; fail=1
  fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== desc_batch_probe: single-draw command buffer CPU (medians of 4 interleaved runs; default vs NVMTL_RESSET_INLINE=0) =="
  xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
    -o "$ROOT/tmp/desc_batch_probe" "$ROOT/scripts/desc_batch_probe.m" || { echo "FAIL: probe build"; fail=1; }
  for i in 1 2 3 4; do
    for mode in default inlineoff; do
      envs=(NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/probe-$mode-$i.log")
      [ "$mode" = inlineoff ] && envs+=(NVMTL_RESSET_INLINE=0)
      env "${envs[@]}" "$RUN_TIMEOUT" 120 "$ROOT/tmp/desc_batch_probe" 120 > "$RES/probe-$mode-$i.txt" 2>&1 || { echo "FAIL: probe $mode run $i rc=$?"; fail=1; }
      if ! grep -q "^RESULT OK" "$RES/probe-$mode-$i.txt"; then echo "FAIL: probe $mode run $i no RESULT OK"; fail=1; SKIP_REST=1; fi
    done
  done
  if [ "$SKIP_REST" = 0 ]; then
    "$PY" - "$RES" <<'PY'
import glob, os, re, statistics, sys
res = sys.argv[1]
ok = True
vals = {}
for mode in ("default", "inlineoff"):
    encs, cpus, drs = [], [], []
    for p in sorted(glob.glob(os.path.join(res, "probe-%s-*.txt" % mode))):
        t = open(p, errors="replace").read()
        m = re.search(r"single-draw cbs: \d+ frames x 33 passes: encode ([0-9.]+) us/pass \(draw ([0-9.]+), commit ([0-9.]+); cpu ([0-9.]+)\)", t)
        if m:
            encs.append(float(m.group(1))); drs.append(float(m.group(2))); cpus.append(float(m.group(4)))
    if not cpus:
        print("FAIL: no probe timings for %s" % mode); ok = False; continue
    vals[mode] = (statistics.median(encs), statistics.median(drs), statistics.median(cpus))
    print("  %-9s median encode %.1f us/pass (draw %.1f, thread-cpu %.1f) over %d runs" % (mode, vals[mode][0], vals[mode][1], vals[mode][2], len(cpus)))
for mode in ("default", "inlineoff"):
    log = os.path.join(res, "probe-%s-1.log" % mode)
    txt = open(log, errors="replace").read() if os.path.exists(log) else ""
    want = "inline small-set storage %s" % ("ON" if mode == "default" else "OFF")
    c = want in txt
    print(("PASS: " if c else "FAIL: ") + "probe %s log %s" % (mode, want))
    if not c: ok = False
if "default" in vals and "inlineoff" in vals:
    d = vals["default"][2] - vals["inlineoff"][2]
    r = vals["default"][2] / vals["inlineoff"][2] if vals["inlineoff"][2] else 0
    print("  thread-cpu delta (default - inlineoff): %+.1f us/pass (%.3fx)" % (d, r))
    if r > 0.99:
        print("FAIL: default thread-cpu encode is not <= 0.99x the inline-off control"); ok = False
    else:
        print("PASS: default thread-cpu encode <= 0.99x control (%.3fx)" % r)
sys.exit(0 if ok else 1)
PY
    if [ $? -ne 0 ]; then fail=1; fi
  fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== telemetry: PowerPoint default (inline small-set storage, fusion, async upload) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name rsset --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/telemetry-default.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-default.txt" | sed 's/^/  /'
  echo "== telemetry: PowerPoint control (NVMTL_RESSET_INLINE=0) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name rsoff --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_RESSET_INLINE=0 > "$RES/telemetry-control.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/telemetry/rsset" "$RES/telemetry/rsoff" <<'PY'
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
def counts(log, pat): return len(re.findall(re.escape(pat), log))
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
    chk("inline small-set storage ON" in alog, "default plugin log reports inline small-set storage ON")
    chk("inline small-set storage OFF" in blog, "control plugin log reports inline small-set storage OFF")
    fa, sa = counts(alog, "G13 blit->surface readback fused #"), counts(alog, "G13 surface-out fused #")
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
