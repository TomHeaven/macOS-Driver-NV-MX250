#!/bin/bash
# test61: pipeline-key / sampler-state / AIR-text CPU caches (PowerPoint render thread spends ~half its time in the
# plugin; a render-thread sample of a slideshow showed newRenderPipelineStateWithDescriptor 22/217 samples, almost all
# in CFStringFind over the 0.5-3.7 MB AIR texts, nvmtl_spirv_tess_info (3 calloc'd arrays) and fresh-function AIR
# SHA-256; newSamplerStateWithDescriptor 12/217 (dladdr, getenv, a new wrapper + interner lock per call); and
# newFunctionWithName 8/217 (first CFStringFind flag scan per new library).
#
# Changes (release safe, all with env A/B knobs):
#  - NVMTLLibraryLoad.m: NVMTL_AIR_TEXT_CACHE (default ON): AIR module texts are shared by their content-addressed cache
#    path across NVMTLLibrary objects (bounded 8M chars FIFO), the state threshold drops 4096 -> 256 chars, and the two
#    marker flags are pre-scanned on the raw UTF-8 bytes with memchr when the text comes from its cache file.
#  - NVMTLObjects.m: NVMTL_PIPE_KEY_CACHE (default ON): the render-pipeline cache key uses cached
#    nvmtl_air_text_flags instead of CFStringFind on both module texts, caches the tessellation answer and the SPIR-V
#    SHA-256 on the shared SPIR-V NSData, and caches the AIR key on the shared AIR NSString (helps fresh functions).
#    Also drops the duplicate _resources NVMTLResSet allocation in -[NVMTLCommandQueue commandBuffer].
#  - NVMTLDevice.m: NVMTL_SAMPLER_CACHE (default ON): equivalent normalized sampler descriptors share one immutable
#    NVMTLSamplerState; the sampler caller-image log caches dladdr by return address; NVMTL_NO_SAMPLER_CONTRACT is read
#    once.
#
# Checks:
#  1) installed plugin sha/codesign/release + new markers
#  2) hostmem_probe + mtlprobe regression; host unit tests
#  3) key_cost_probe (scripts/key_cost_probe.m + key_cost_probe.metal) default vs all-off control, 3+3 runs:
#     pso fresh-functions/same-functions and sampler faster by a wide margin; sampler returns the same state in
#     default and never in control; AIR text shared across two libraries from one metallib (default log; the probe's
#     second library pads the container so it bypasses the in-memory library memo and decodes its entries through the
#     AIR text cache); knobs ON/OFF in logs
#  4) nvmtltest default & control: all pixel/async/fusion regressions RESULT OK
#  5) 12 s PowerPoint telemetry default vs control: playback, 0 errors, fusion, host==readbacks, copy<=1 ms, pipeline
#     cache hits>=512 (logged at powers of two) misses<=64, ON/OFF markers, NVDEC off
#  6) barcode pacing/order: 0 backward jumps; TCC_SKIP(3)/LOCKED_SKIP(4) tolerated
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
CTL_ENV="NVMTL_PIPE_KEY_CACHE=0 NVMTL_SAMPLER_CACHE=0 NVMTL_AIR_TEXT_CACHE=0"
fail=0
mkdir -p "$RES"

echo "== installed NVMTL plugin =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" || fail=1
if codesign --verify --strict "$PL"; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$PL/Contents/MacOS/NVMTLDriver" > "$STR" || true
for pat in "pipeline cache: key material caching %s (NVMTL_PIPE_KEY_CACHE=%s)" \
           "sampler state cache: %s (NVMTL_SAMPLER_CACHE=%s)" \
           "sampler state cache: %llu hits" \
           "air text cache: %s (NVMTL_AIR_TEXT_CACHE=%s)" \
           "air text cache: %llu shared module texts reused" \
           "NVMTL_PIPE_KEY_CACHE" "NVMTL_SAMPLER_CACHE" "NVMTL_AIR_TEXT_CACHE" \
           "G13 blit->surface readback fusion" "binding table pool %s" "adaptive batches from 2 up to" "Microsoft PowerPoint"; do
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

MARK="$ROOT/auto/state/key_cache_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous key_cache probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== key_cost_probe: pipeline cache key / sampler state / fresh function CPU (medians of 3; default vs all-off) =="
  xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
    -o "$ROOT/tmp/key_cost_probe" "$ROOT/scripts/key_cost_probe.m" || { echo "FAIL: key_cost_probe build"; fail=1; SKIP_REST=1; }
  xcrun -sdk macosx metal -c "$ROOT/scripts/key_cost_probe.metal" -o "$ROOT/tmp/key_cost_probe.air" > "$RES/metal_build.txt" 2>&1 \
    && xcrun -sdk macosx metallib "$ROOT/tmp/key_cost_probe.air" -o "$ROOT/tmp/key_cost_probe.metallib" >> "$RES/metal_build.txt" 2>&1
  if [ ! -s "$ROOT/tmp/key_cost_probe.metallib" ]; then echo "FAIL: metallib build"; tail -5 "$RES/metal_build.txt" | sed 's/^/  /'; fail=1; SKIP_REST=1; fi
fi
if [ "$SKIP_REST" = 0 ]; then
  for mode in default control; do
    for i in 1 2 3; do
      envs=(NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/keyprobe-$mode-$i.log")
      [ "$mode" = control ] && envs+=($CTL_ENV)
      env "${envs[@]}" "$RUN_TIMEOUT" 120 "$ROOT/tmp/key_cost_probe" "$ROOT/tmp/key_cost_probe.metallib" 200 > "$RES/keyprobe-$mode-$i.txt" 2>&1 || { echo "FAIL: keyprobe $mode run $i rc=$?"; fail=1; }
      grep -q "^RESULT OK" "$RES/keyprobe-$mode-$i.txt" || { echo "FAIL: keyprobe $mode run $i no RESULT OK"; tail -5 "$RES/keyprobe-$mode-$i.txt" | sed 's/^/  /'; fail=1; SKIP_REST=1; }
    done
  done
fi
if [ "$SKIP_REST" = 0 ]; then
  "$PY" - "$RES" <<'PY'
import glob, os, re, statistics, sys
res = sys.argv[1]; ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
vals = {}
for mode in ("default", "control"):
    rows = []
    for p in sorted(glob.glob(os.path.join(res, "keyprobe-%s-*.txt" % mode))):
        t = open(p, errors="replace").read()
        m1 = re.search(r"pso fresh-functions: ([0-9.]+) us/call \(same pipeline (\d+)/(\d+)\)", t)
        m2 = re.search(r"pso same-functions:\s+([0-9.]+) us/call \(same pipeline (\d+)/(\d+)\)", t)
        m3 = re.search(r"sampler:\s+([0-9.]+) us/call \(same state (\d+)/(\d+)\)", t)
        m4 = re.search(r"newFunction:\s+([0-9.]+) us/call", t)
        m5 = re.search(r"descriptor-only:\s+([0-9.]+) us/call", t)
        if m1 and m2 and m3 and m4:
            rows.append(dict(fresh=float(m1.group(1)), fresh_hit=int(m1.group(2))==int(m1.group(3)),
                             same=float(m2.group(1)), same_hit=int(m2.group(2))==int(m2.group(3)),
                             samp=float(m3.group(1)), samp_same=int(m3.group(2)), samp_n=int(m3.group(3)),
                             fn=float(m4.group(1)), desc=float(m5.group(1)) if m5 else 0.0))
    if not rows: chk(False, "no keyprobe timings for %s" % mode); continue
    med = lambda k: statistics.median(r[k] for r in rows)
    vals[mode] = dict(fresh=med("fresh"), same=med("same"), samp=med("samp"), fn=med("fn"), desc=med("desc"),
                      fresh_hit=all(r["fresh_hit"] for r in rows), same_hit=all(r["same_hit"] for r in rows),
                      samp_same=all(r["samp_same"] == r["samp_n"] for r in rows),
                      samp_none=all(r["samp_same"] == 0 for r in rows))
    print("  %-7s median pso fresh %.1f us, pso same %.1f us (descriptor-only %.1f us), sampler %.2f us, newFunction %.2f us over %d runs" %
          (mode, vals[mode]["fresh"], vals[mode]["same"], vals[mode]["desc"], vals[mode]["samp"], vals[mode]["fn"], len(rows)))
if "default" in vals and "control" in vals:
    d, c = vals["default"], vals["control"]
    chk(d["fresh_hit"] and d["same_hit"] and c["fresh_hit"] and c["same_hit"], "pipeline cache hits return the same pipeline state in every run")
    chk(d["samp_same"] and c["samp_none"], "default sampler cache returns the same state object (%s) and control never does" % ("same state each run" if d["samp_same"] else "NOT same"))
    chk(d["fresh"] <= 0.65 * c["fresh"], "pso fresh-functions median <= 0.65x control (%.1f vs %.1f us, %.2fx)" % (d["fresh"], c["fresh"], c["fresh"] / max(0.1, d["fresh"])))
    chk(d["same"] <= 0.65 * c["same"], "pso same-functions median <= 0.65x control (%.1f vs %.1f us, %.2fx)" % (d["same"], c["same"], c["same"] / max(0.1, d["same"])))
    chk(d["samp"] <= 0.60 * c["samp"], "sampler median <= 0.60x control (%.2f vs %.2f us, %.2fx)" % (d["samp"], c["samp"], c["samp"] / max(0.01, d["samp"])))
# log markers
for mode in ("default", "control"):
    p = os.path.join(res, "keyprobe-%s-1.log" % mode)
    log = open(p, errors="replace").read() if os.path.exists(p) else ""
    if mode == "default":
        chk("pipeline cache: key material caching ON" in log, "default log: key material caching ON")
        chk("sampler state cache: ON" in log, "default log: sampler state cache ON")
        chk("air text cache: ON" in log, "default log: air text cache ON")
        hitvals = [int(x) for x in re.findall(r"sampler state cache: ([0-9]+) hits,", log)]
        chk(bool(hitvals) and max(hitvals) >= 256, "default log: sampler state cache hits logged (max %s)" % (max(hitvals) if hitvals else "none"))
        chk(re.search(r"air text cache: [0-9]+ shared module texts reused", log) is not None,
            "default log: AIR text shared across two libraries from one metallib")
    else:
        chk("pipeline cache: key material caching OFF" in log, "control log: key material caching OFF")
        chk("sampler state cache: OFF" in log, "control log: sampler state cache OFF")
        chk("air text cache: OFF" in log, "control log: air text cache OFF")
        chk(re.search(r"sampler state cache: [0-9]+ hits,", log) is None, "control log: no sampler cache hits")
        chk(re.search(r"air text cache: [0-9]+ shared module texts reused", log) is None, "control log: no shared AIR text line")
sys.exit(0 if ok else 1)
PY
  if [ $? -ne 0 ]; then fail=1; fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== nvmtltest: pixel/async/fusion regressions (default vs all-off control) =="
  if [ ! -x "$ROOT/tmp/nvmtltest" ] || [ "$ROOT/scripts/hostimport_probe.m" -nt "$ROOT/tmp/nvmtltest" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/nvmtltest" "$ROOT/scripts/hostimport_probe.m" || { echo "FAIL: nvmtltest build"; fail=1; SKIP_REST=1; }
  fi
fi
if [ "$SKIP_REST" = 0 ]; then
  rm -f "$RES/nvmtltest-default.log" "$RES/nvmtltest-control.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-default.log" \
    "$RUN_TIMEOUT" 240 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-default.txt" 2>&1 || { echo "FAIL: nvmtltest default rc=$?"; fail=1; }
  env $CTL_ENV NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-control.log" \
    "$RUN_TIMEOUT" 240 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-control.txt" 2>&1 || { echo "FAIL: nvmtltest control rc=$?"; fail=1; }
  for m in default control; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; grep -E "FAIL|MISMATCH" "$RES/nvmtltest-$m.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1
    fi
  done
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== telemetry: PowerPoint default (key/sampler/AIR caches) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name kc_def --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/telemetry-default.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-default.txt" | sed 's/^/  /'
  echo "== telemetry: PowerPoint control (all three caches off) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name kc_ctl --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_PIPE_KEY_CACHE=0 --env NVMTL_SAMPLER_CACHE=0 --env NVMTL_AIR_TEXT_CACHE=0 > "$RES/telemetry-control.txt" 2>&1 || fail=1
  tail -4 "$RES/telemetry-control.txt" | sed 's/^/  /'
  if "$PY" - "$RES/telemetry/kc_def" "$RES/telemetry/kc_ctl" <<'PY'
import json, os, re, sys
def load(d):
    p = os.path.join(d, "summary.json")
    if not os.path.exists(p): return None, "", ""
    s = json.load(open(p)); lp = os.path.join(d, "nvmtl.log")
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
    na, nb = a.get("nvmtl", {}), b.get("nvmtl", {})
    # video_telemetry.py records pipeline cache hit/miss totals at the summary top level (the hits line itself is
    # logged at powers of two, so 512 on a slower boot already means >512 lookups).
    ah = a.get("pipeline_cache_hits_max", na.get("pipeline_cache_hits_max", 0))
    bh = b.get("pipeline_cache_hits_max", nb.get("pipeline_cache_hits_max", 0))
    chk(a.get("pipeline_cache_on") and ah >= 512, "default pipeline cache hits >= 512 (%s)" % ah)
    chk(b.get("pipeline_cache_on") and bh >= 512, "control pipeline cache hits >= 512 (%s)" % bh)
    chk(a.get("pipeline_cache_misses_max", 1) <= 64 and b.get("pipeline_cache_misses_max", 1) <= 64, "pipeline cache misses <= 64 in both")
    for pat, nm in (("pipeline cache: key material caching ON", "key material caching ON"), ("sampler state cache: ON", "sampler state cache ON"), ("air text cache: ON", "air text cache ON")):
        chk(pat in alog, "default log: %s" % nm)
    for pat, nm in (("pipeline cache: key material caching OFF", "key material caching OFF"), ("sampler state cache: OFF", "sampler state cache OFF"), ("air text cache: OFF", "air text cache OFF")):
        chk(pat in blog, "control log: %s" % nm)
    # Sampler cache census lines are cumulative and logged at powers of two; take the largest hit count, not the
    # first line (0 hits, 1 miss, 1 entry is the initial miss).
    sam_hits = [(int(m.group(1)), m.group(0)) for m in re.finditer(r"sampler state cache: ([0-9]+) hits, ([0-9]+) misses, ([0-9]+) entries", alog)]
    sam_max = max(sam_hits) if sam_hits else (0, "none (no equivalent re-created samplers seen)")
    print("  default sampler state cache max line: %s" % sam_max[1])
    chk(sam_max[0] >= 256, "default sampler state cache hits logged (max %s)" % (sam_max[0] if sam_hits else "none"))
    chk(re.search(r"sampler state cache: [0-9]+ hits,", blog) is None, "control log: no sampler cache hits")
    fa, sa = len(re.findall(re.escape("G13 blit->surface readback fused #"), alog)), len(re.findall(re.escape("G13 surface-out fused #"), alog))
    chk(fa >= 4 and sa >= 6, "default fusion still active (fused %d, surface-out %d)" % (fa, sa))
    ca, cb_ = census(alog), census(blog)
    chk(ca is not None and cb_ is not None, "both runs logged a video census")
    if ca and cb_:
        print("  default census: passes %d readbacks %d (host %d) wait %.1f ms copy %.1f ms uploads %d" % (ca["passes"], ca["rb"], ca["rbh"], ca["wait"], ca["copy"], ca["up"]))
        print("  control census: passes %d readbacks %d (host %d) wait %.1f ms copy %.1f ms uploads %d" % (cb_["passes"], cb_["rb"], cb_["rbh"], cb_["wait"], cb_["copy"], cb_["up"]))
        chk(ca["passes"] >= 300 and ca["rb"] >= 10 and cb_["passes"] >= 300 and cb_["rb"] >= 10, "both censuses show slideshow-scale work")
        chk(ca["rb"] == ca["rbh"] and cb_["rb"] == cb_["rbh"], "all surface readbacks use imported host pages in both runs")
        chk(ca["copy"] <= 1.0 and cb_["copy"] <= 1.0, "no CPU copy in surface-out in either run")
    print("  cpu mean: default %.1f%%, control %.1f%%" % (a.get("cpu_pct_mean", 0), b.get("cpu_pct_mean", 0)))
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
