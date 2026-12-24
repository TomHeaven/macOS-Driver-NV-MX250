#!/bin/bash
# test60: single-draw command buffer CPU overhead (PowerPoint commits 33 single-draw command buffers per present).
#
# Profiling the plugin with tmp/desc_batch_probe (scripts/desc_batch_probe.m) showed the main thread spending ~1/3 of
# its time in -[NVMTLCommandBuffer commit]: the submission seal (resource set + part objects) ran under the command
# buffer class lock, the worker/ahead wakes (dispatch_async kevent pokes) ran under that lock too, and every command
# buffer lazily calloc'd and freed a ~63 KB bind table (two sets of 321 slots + hazard keys; zeroed in full).
# Changes:
#  - nvmtl_vk.c: bind tables come from a pool (up to 64 kept, NVMTL_BT_POOL=0 disables), recycled tables clear only
#    the slots they bound (tracked in a used[] mask) plus their small scalar state; new logs "binding table pool ON/OFF"
#    and "binding table pool: H recycled, M allocated".
#  - NVMTLObjects.m: NVMTLResSet keeps _s nil until the first addObject: (the empty shell nvmtlTakeAll hands back no
#    longer builds a CFSet/NSSet); renderCommandEncoderWithDescriptor: reads colorAttachments[0] once.
#  - NVMTLEventSync.m: the submission seal and the execution/ahead dispatch wakes run outside the class lock.
#
# Checks:
#  1) installed plugin sha/codesign/release markers + new markers (binding table pool, NVMTL_BT_POOL)
#  2) hostmem_probe + mtlprobe regression; host unit tests
#  3) tmp/nvmtltest (scripts/hostimport_probe.m) default vs NVMTL_BT_POOL=0: all pixel/async/fusion tests pass and the
#     default log shows the pool ON + recycled tables while the control shows the pool OFF
#  4) desc_batch_probe timing runs (informational medians) default vs NVMTL_BT_POOL=0; RESULT OK in both
#  5) 12 s PowerPoint telemetry default vs NVMTL_BT_POOL=0: playback detected, 0 errors, fusion still active,
#     host==readbacks, copy<=1 ms, NVDEC default-off; default log carries the pool ON + recycled lines, control OFF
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
for pat in "binding table pool %s (NVMTL_BT_POOL=%s)" "binding table pool: %llu recycled" "NVMTL_BT_POOL" \
           "G13 blit->surface readback fusion" "adaptive batches from 2 up to" "Microsoft PowerPoint"; do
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

echo "== nvmtltest: host-import / async upload / fusion pixel regressions (default vs NVMTL_BT_POOL=0) =="
MARK="$ROOT/auto/state/cb_cpu_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous cb_cpu probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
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
  rm -f "$RES/nvmtltest-default.log" "$RES/nvmtltest-pooloff.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-default.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-default.txt" 2>&1 || { echo "FAIL: nvmtltest default rc=$?"; fail=1; }
  NVMTL_BT_POOL=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-pooloff.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-pooloff.txt" 2>&1 || { echo "FAIL: nvmtltest pooloff rc=$?"; fail=1; }
  for m in default pooloff; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; grep -E "FAIL|MISMATCH" "$RES/nvmtltest-$m.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1
    fi
  done
  if grep -q "binding table pool ON" "$RES/nvmtltest-default.log" && grep -q "binding table pool: .* recycled" "$RES/nvmtltest-default.log"; then
    echo "PASS: default nvmtltest log shows the bind table pool ON and tables recycled ($(grep -m1 "binding table pool:" "$RES/nvmtltest-default.log" | sed 's/^.*binding table pool: //'))"
  else
    echo "FAIL: default nvmtltest log lacks pool-recycle evidence"; fail=1
  fi
  if grep -q "binding table pool OFF" "$RES/nvmtltest-pooloff.log" && ! grep -q "binding table pool: .* recycled" "$RES/nvmtltest-pooloff.log"; then
    echo "PASS: NVMTL_BT_POOL=0 keeps the per-command-buffer allocation (pool OFF, no recycled line)"
  else
    echo "FAIL: NVMTL_BT_POOL=0 log shows pool recycling or no OFF marker"; fail=1
  fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== desc_batch_probe: single-draw command buffer CPU (medians of 3 runs; default vs NVMTL_BT_POOL=0) =="
  xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
    -o "$ROOT/tmp/desc_batch_probe" "$ROOT/scripts/desc_batch_probe.m" || { echo "FAIL: probe build"; fail=1; }
  for mode in default pooloff; do
    for i in 1 2 3; do
      envs=(NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/probe-$mode-$i.log")
      [ "$mode" = pooloff ] && envs+=(NVMTL_BT_POOL=0)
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
for mode in ("default", "pooloff"):
    encs, drs, coms = [], [], []
    for p in sorted(glob.glob(os.path.join(res, "probe-%s-*.txt" % mode))):
        t = open(p, errors="replace").read()
        m = re.search(r"single-draw cbs: \d+ frames x 33 passes: encode ([0-9.]+) us/pass \(draw ([0-9.]+), commit ([0-9.]+)\)", t)
        if m:
            encs.append(float(m.group(1))); drs.append(float(m.group(2))); coms.append(float(m.group(3)))
    if not encs:
        print("FAIL: no probe timings for %s" % mode); ok = False; continue
    vals[mode] = (statistics.median(encs), statistics.median(drs), statistics.median(coms))
    print("  %-7s median encode %.1f us/pass (draw %.1f, commit %.1f) over %d runs" % (mode, vals[mode][0], vals[mode][1], vals[mode][2], len(encs)))
for mode in ("default", "pooloff"):
    log = os.path.join(res, "probe-%s-1.log" % mode)
    txt = open(log, errors="replace").read() if os.path.exists(log) else ""
    if mode == "default":
        c = "binding table pool ON" in txt and re.search(r"binding table pool: [0-9]+ recycled", txt) is not None
    else:
        c = "binding table pool OFF" in txt and re.search(r"binding table pool: [0-9]+ recycled", txt) is None
    print(("PASS: " if c else "FAIL: ") + "probe %s log pool marker" % mode)
    if not c: ok = False
if "default" in vals and "pooloff" in vals:
    d = vals["default"][0] - vals["pooloff"][0]
    print("  encode delta (default - pooloff): %+.1f us/pass" % d)
sys.exit(0 if ok else 1)
PY
    if [ $? -ne 0 ]; then fail=1; fi
  fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== telemetry: PowerPoint default (bind table pool, fusion, async upload) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name cbtest --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/telemetry-default.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-default.txt" | sed 's/^/  /'
  echo "== telemetry: PowerPoint control (NVMTL_BT_POOL=0) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name cboff --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_BT_POOL=0 > "$RES/telemetry-control.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/telemetry/cbtest" "$RES/telemetry/cboff" <<'PY'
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
    chk("binding table pool ON" in alog, "default plugin log reports binding table pool ON")
    chk("binding table pool OFF" in blog, "control plugin log reports binding table pool OFF")
    ma = re.search(r"binding table pool: ([0-9]+) recycled, ([0-9]+) allocated", alog)
    mb = re.search(r"binding table pool: ([0-9]+) recycled, ([0-9]+) allocated", blog)
    chk(ma is not None and int(ma.group(1)) > 0, "default PowerPoint log shows recycled bind tables (%s)" % (ma.group(0) if ma else "none"))
    chk(mb is None, "control PowerPoint log shows no recycled bind tables")
    fa, sa = counts(alog, "G13 blit->surface readback fused #"), counts(alog, "G13 surface-out fused #")
    chk(fa >= 4 and sa >= 6, "default fusion still active (fused %d, surface-out %d)" % (fa, sa))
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
