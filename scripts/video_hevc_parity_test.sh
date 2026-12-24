#!/bin/bash
# test84/86: 4K H.264 pacing parity with Intel + HEVC 720p/1080p/4K playback verification (visible, 80 Hz barcode).
#
# Findings this regression locks in (2026-12-24, installed test83 plugin/NVK/kext):
#  - 4K H.264 barcode deck: NVMTL plays in order (0 backward jumps, 0 errors) at 22-23 distinct fps; the Intel iGPU
#    path shows the same ~22 fps cadence on this machine (PowerPoint/VideoToolbox 4K presentation drops frames on both
#    sides), so the remaining 4K "skipped" frames are application/decoder side, not a driver regression. NVMTL also
#    uses much less CPU (~55% vs ~135%) and logs the adaptive host-pages import cache cap (test83).
#  - HEVC 720p/1080p: Apple/VideoToolbox decodes HEVC (NVDEC stays off by default), PowerPoint delivers 1280x720 /
#    1920x1080 BGRA IOSurfaces through NVMTL's host-pages upload path, and NVMTL plays at ~24-25 distinct fps /
#    30 fps timeline with 0 backward jumps and 0 errors (0-2 skipped). The Intel baseline on the same decks is
#    itself Apple-decode bound (measured 24.7-25.0 distinct fps when the hardware decoder is active; a CPU-heavy
#    ~12-13 fps software fallback was also observed under load), so the parity check is NVMTL >= 0.80x Intel plus an
#    absolute NVMTL floor and the 30 fps timeline check.
#  - HEVC 4K (test86): 3840x2160 BGRA surfaces (33.2 MB/frame) arrive through the same host-pages upload path at
#    ~1 GB/s plus the 24 MB 3000x2000 slide readback per frame, so NVMTL's distinct fps sits slightly below Intel's
#    (~19-20 vs ~23 distinct fps, 0.85x; CPU ~60% vs ~135%) while timeline stays at 30 fps with 0 backward jumps and
#    0 errors. The parity check therefore uses a 16 fps absolute floor for 4K HEVC (vs 20 for 720p/1080p) and a
#    30 skipped-frame cap (vs 20), on top of the shared >= 0.80x Intel and ordering rules.
#    Test clips are transcoded into tmp/ with the system avconvert tool (PresetHEVCHighestQuality /
#    PresetHEVC1920x1080 / PresetHEVC3840x2160) -- never from test/ originals.
#
# Checks:
#  1) installed plugin sanity: sha equals staging (or, in a test-only job with no staged build, the known-good
#     manifest backup taken by run_preboot), codesign, release markers
#  2) hostmem_probe + mtlprobe regression (scripts/hostmem_test.sh)
#  3) four A/B barcode pacing runs (Intel vs NVMTL, 16 s each config):
#       res4k    tmp/ppt_video_barcode_4k.ppsx             (H.264 3840x2160)
#       hevc720  tmp/ppt_video_barcode_hevc.ppsx           (HEVC 1280x720)
#       hevc1080 tmp/ppt_video_barcode_hevc_1080.ppsx      (HEVC 1920x1080)
#       hevc4k   tmp/ppt_video_barcode_hevc_4k.ppsx        (HEVC 3840x2160)
#     per pair: both playbacks valid + in order, timeline >= 28.5 fps, NVMTL distinct fps >= 0.80x Intel,
#     0 backward jumps, skipped <= 20 (<= 30 for hevc4k), 0 NVMTL log errors, NVDEC default-off (no failed
#     nvd264/StartSession), and the
#     run log shows the frame path (cap + 3840x2160 surfaces for res4k/hevc4k; HEVC surface size + host-page uploads).
#  A locked console (rc 4) or missing Screen Recording permission (rc 3) is a SKIP/FAIL (not a silent PASS): the
#  visible parity runs are the point of this test.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
visible_skip=0
mkdir -p "$RES/parity"

echo "== installed NVMTL plugin sanity =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
inst=$(shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" 2>/dev/null)
kg=$(awk '$2 == "./GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" {print $1; exit}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null)
echo "installed sha256: ${inst:-?}"
echo "staged    sha256: ${stg:-?}"
echo "known-good sha256: ${kg:-?}"
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then
    echo "PASS: installed plugin matches the staged build"
  else
    echo "FAIL: installed plugin sha differs from staging ($inst vs $stg)"; fail=1
  fi
elif [ -n "$kg" ]; then
  # Test-only job: run_preboot.sh wipes auto/staging (no JOB_BUILD/JOB_PLUGIN), so verify against the known-good
  # backup it just took of the installed system instead.
  if [ -n "$inst" ] && [ "$inst" = "$kg" ]; then
    echo "PASS: no staged plugin in this test-only job; installed plugin matches the known-good manifest ($inst)"
  else
    echo "FAIL: no staged plugin and installed sha differs from the known-good manifest ($inst vs $kg)"; fail=1
  fi
else
  echo "FAIL: cannot verify installed plugin (no staged sha and no known-good manifest)"; fail=1
fi
if codesign --verify --strict "$PL"; then echo "PASS: plugin codesign"; else echo "FAIL: plugin codesign"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$PL/Contents/MacOS/NVMTLDriver" > "$STR" || true
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then echo "PASS: release build markers"; else echo "FAIL: release markers"; fail=1; fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== preparing barcode test decks (H.264 4K + HEVC 720p/1080p/4K) =="
need_mp4() {  # need_mp4 <out.mp4> <W> <H>
    local out="$1" w="$2" h="$3" bin="$ROOT/tmp/make_framecoded_video"
    [ -s "$out" ] && return 0
    if [ ! -x "$bin" ] || [ "$ROOT/scripts/make_framecoded_video.swift" -nt "$bin" ]; then
        swiftc -O -o "$bin" "$ROOT/scripts/make_framecoded_video.swift" || return 1
    fi
    "$bin" "$out" "$w" "$h" >/dev/null 2>&1 || return 1
}
is_hevc() {  # is_hevc <file.mp4>: HEVC sample entry fourcc in the MP4 container
    grep -a -q -e "hvc1" -e "hev1" "$1" 2>/dev/null
}
ensure_hevc_deck() {  # ensure_hevc_deck <tag> <src.mp4> <W> <H> <preset> <hevc.mp4> <ppsx>
    local tag="$1" src="$2" w="$3" h="$4" preset="$5" hevc="$6" ppsx="$7"
    if [ ! -s "$ppsx" ] || [ ! -s "$hevc" ] || ! is_hevc "$hevc"; then
        [ -s "$src" ] || need_mp4 "$src" "$w" "$h" || { echo "FAIL: $tag: cannot build source $src"; fail=1; return 1; }
        rm -f "$hevc"
        "$PY" - "$src" "$hevc" "$preset" "$RES/avconvert-$tag.log" <<'PYAV'
import subprocess, sys
src, out, preset, logp = sys.argv[1:5]
try:
    r = subprocess.run(["/usr/bin/avconvert", "--source", src, "--preset", preset, "--output", out, "--replace"],
                       capture_output=True, text=True, timeout=300)
    with open(logp, "w") as f:
        f.write(r.stdout[-4000:] + "\n--- stderr ---\n" + r.stderr[-4000:])
    sys.exit(0 if r.returncode == 0 else 1)
except subprocess.TimeoutExpired:
    with open(logp, "w") as f: f.write("avconvert timed out after 300 s\n")
    sys.exit(2)
PYAV
        if [ $? != 0 ] || ! is_hevc "$hevc"; then
            echo "FAIL: $tag: avconvert $preset did not produce an HEVC mp4 (see $RES/avconvert-$tag.log)"
            fail=1; return 1
        fi
        "$PY" "$ROOT/scripts/make_barcode_ppsx.py" --mp4 "$hevc" --out "$ppsx" --force >/dev/null || { echo "FAIL: $tag: build ppsx"; fail=1; return 1; }
    fi
    echo "PASS: $tag deck ready ($ppsx, HEVC $(basename "$hevc"), fourcc $(grep -a -o -m1 -e hvc1 -e hev1 "$hevc"))"
}
if [ -s "$ROOT/tmp/framecoded_4k.mp4" ] && [ -s "$ROOT/tmp/ppt_video_barcode_4k.ppsx" ]; then
    echo "PASS: res4k deck ready (tmp/ppt_video_barcode_4k.ppsx)"
else
    if need_mp4 "$ROOT/tmp/framecoded_4k.mp4" 3840 2160 && "$PY" "$ROOT/scripts/make_barcode_ppsx.py" \
            --mp4 "$ROOT/tmp/framecoded_4k.mp4" --out "$ROOT/tmp/ppt_video_barcode_4k.ppsx" --force >/dev/null; then
        echo "PASS: res4k deck ready (generated)"
    else
        echo "FAIL: cannot build res4k deck"; fail=1
    fi
fi
ensure_hevc_deck hevc720  "$ROOT/tmp/framecoded.mp4"      1280 720  PresetHEVCHighestQuality "$ROOT/tmp/framecoded_hevc_720.mp4"  "$ROOT/tmp/ppt_video_barcode_hevc.ppsx"
ensure_hevc_deck hevc1080 "$ROOT/tmp/framecoded_1080.mp4" 1920 1080 PresetHEVC1920x1080     "$ROOT/tmp/framecoded_hevc_1080.mp4" "$ROOT/tmp/ppt_video_barcode_hevc_1080.ppsx"
ensure_hevc_deck hevc4k   "$ROOT/tmp/framecoded_4k.mp4"   3840 2160 PresetHEVC3840x2160     "$ROOT/tmp/framecoded_hevc_4k.mp4"   "$ROOT/tmp/ppt_video_barcode_hevc_4k.ppsx"

run_pair() {  # run_pair <tag> <ppsx> <kind: h264_4k|hevc>
    local tag="$1" ppsx="$2" kind="$3"
    echo "-- parity run: $tag (Intel vs NVMTL, 16 s each) --"
    if [ ! -s "$ppsx" ]; then echo "FAIL: $tag: deck missing"; fail=1; return 0; fi
    rm -rf "$RES/parity/$tag"
    env NVMTL_PROCESS_ENV=1 "$PY" "$ROOT/scripts/video_pace_bench.py" --name "$tag" --outdir "$RES/parity" \
        --seconds 16 --attempts 2 --settle-timeout 120 --load-threshold 16 --ppsx "$ppsx" \
        --config intel:0 --config nvmtl:1 > "$RES/parity-$tag.txt" 2>&1
    local rc=$?
    tail -3 "$RES/parity-$tag.txt" | sed 's/^/  /'
    if [ "$rc" = 3 ] || [ "$rc" = 4 ]; then
        echo "SKIP: $tag visible capture unavailable (rc=$rc LOCKED/TCC; unlocked session + Screen Recording required)"
        visible_skip=1; return 0
    elif [ "$rc" != 0 ]; then
        echo "FAIL: $tag video_pace_bench rc=$rc"; fail=1; return 0
    fi
    "$PY" - "$RES/parity/$tag/summary.json" "$tag" "$kind" <<'PYCHK'
import json, os, re, sys
summary, tag, kind = sys.argv[1:4]
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + "[%s] %s" % (tag, msg))
    if not c: ok = False
if not os.path.exists(summary):
    print("FAIL: [%s] no summary.json" % tag); sys.exit(1)
s = json.load(open(summary))
cfgs = {c.get("config", {}).get("name"): c for c in (s.get("configs") or [])}
intel = cfgs.get("intel"); nv = cfgs.get("nvmtl")
if not intel or not nv:
    print("FAIL: [%s] missing intel/nvmtl config (got %s)" % (tag, sorted(cfgs))); sys.exit(1)
print("  [%s] intel: distinct %.2f timeline %.2f p50 %s p95 %s skipped %s cpu %.1f%% | nvmtl: distinct %.2f timeline %.2f p50 %s p95 %s skipped %s cpu %.1f%% gpu %s%% temp %s C" % (
    tag, intel.get("distinct_fps") or 0, intel.get("timeline_fps") or 0, intel.get("interval_p50_ms"),
    intel.get("interval_p95_ms"), intel.get("skipped_frames"), intel.get("cpu_pct_mean") or 0,
    nv.get("distinct_fps") or 0, nv.get("timeline_fps") or 0, nv.get("interval_p50_ms"),
    nv.get("interval_p95_ms"), nv.get("skipped_frames"), nv.get("cpu_pct_mean") or 0,
    nv.get("gpu_core_util_max"), nv.get("temp_c_max")))
chk(bool(intel.get("pass")) and bool(nv.get("pass")), "both Intel and NVMTL playbacks are valid and in order (intel last %s, nvmtl last %s)" % (intel.get("last"), nv.get("last")))
chk((intel.get("timeline_fps") or 0) >= 28.5, "Intel timeline fps >= 28.5 (%.2f)" % (intel.get("timeline_fps") or 0))
chk((nv.get("timeline_fps") or 0) >= 28.5, "NVMTL timeline fps >= 28.5 (%.2f)" % (nv.get("timeline_fps") or 0))
chk(not nv.get("backward_jumps"), "NVMTL has no backward old-frame jumps (%d)" % len(nv.get("backward_jumps") or []))
idf = intel.get("distinct_fps") or 0.0; ndf = nv.get("distinct_fps") or 0.0
if kind != "hevc":
    min_distinct = 18.0
elif tag == "hevc4k":
    min_distinct = 16.0
else:
    min_distinct = 20.0
chk(ndf >= min_distinct, "NVMTL distinct fps >= %.0f (%.2f)" % (min_distinct, ndf))
chk(idf > 0 and ndf >= 0.80 * idf, "NVMTL distinct fps >= 0.80x Intel (%.2f vs %.2f = %.3fx)" % (ndf, idf, (ndf / idf) if idf else 0.0))
skip_cap = 30 if tag == "hevc4k" else 20
chk((nv.get("skipped_frames") or 0) <= skip_cap, "NVMTL skipped frames <= %d (%s; Intel %s)" % (skip_cap, nv.get("skipped_frames"), intel.get("skipped_frames")))
chk(((nv.get("nvmtl") or {}).get("errors", 0)) == 0, "NVMTL log has no errors (%s)" % ((nv.get("nvmtl") or {}).get("errors")))
chk((nv.get("stderr_nvdec") or 0) == 0 and (nv.get("stderr_nvdec_registered") or 0) == 0,
    "NVMTL run shows NVDEC is not registered / no failed NVDEC probe (nvd264 lines %s, registered %s)" % (
        nv.get("stderr_nvdec"), nv.get("stderr_nvdec_registered")))
att = None
want = int(nv.get("attempt") or 1)
for n in [want] + [k for k in range(1, 5) if k != want]:
    d = os.path.join(os.path.dirname(summary), "nvmtl", "attempt_%d" % n)
    if os.path.isdir(d):
        att = d; break
if not att:
    chk(False, "no nvmtl attempt directory found")
    sys.exit(1)
log = open(os.path.join(att, "nvmtl.log"), errors="replace").read() if os.path.exists(os.path.join(att, "nvmtl.log")) else ""
err = open(os.path.join(att, "ppt-stderr.txt"), errors="replace").read() if os.path.exists(os.path.join(att, "ppt-stderr.txt")) else ""
chk("nvd264:" not in err and "StartSession: engine open failed" not in err, "PowerPoint stderr has no NVDEC failure lines")
chk(re.search(r"uploads \d+ \(host \d+\)", log) is not None, "video census shows frame uploads through imported host pages")
if kind == "hevc":
    res = {"hevc720": "1280x720", "hevc1080": "1920x1080", "hevc4k": "3840x2160"}.get(tag, "1280x720")
    rw, rh = [int(x) for x in res.split("x")]
    chk("nvdec: HEVC decoder NOT registered" in log, "HEVC log shows the NVDEC HEVC decoder is not registered (Apple decode)")
    chk(("(%s)" % res) in log and ("surface-in deferred fresh" in log or "surface upload" in log),
        "HEVC frames reach NVMTL as %s surfaces (host-page upload path)" % res)
    if tag == "hevc4k":
        chk("stay cached up to" in log and "(3840x2160)" in log,
            "4K HEVC log shows the adaptive host-pages import cache cap and 3840x2160 surfaces")
    per_frame = []
    for n_up, mb in re.findall(r"uploads (\d+) \(host \d+\) ([\d.]+) MB", log):
        if int(n_up) >= 10:  # skip the startup census window (a handful of small UI uploads)
            per_frame.append(float(mb) / int(n_up))
    if per_frame:
        per = sorted(per_frame)[len(per_frame) // 2]
        expect = (rw * rh * 4) / 1e6
        chk(abs(per - expect) <= 0.5, "HEVC upload size is ~%.2f MB/frame (steady census median %.2f MB/frame)" % (expect, per))
    else:
        chk(False, "no steady host upload census line with MB in the HEVC log")
else:
    chk("stay cached up to" in log, "4K H.264 log shows the adaptive host-pages import cache cap")
    chk("(3840x2160)" in log, "4K frames arrive as 3840x2160 surfaces")
sys.exit(0 if ok else 1)
PYCHK
    [ $? = 0 ] || fail=1
}

run_pair res4k    "$ROOT/tmp/ppt_video_barcode_4k.ppsx"       h264_4k
run_pair hevc720  "$ROOT/tmp/ppt_video_barcode_hevc.ppsx"     hevc
run_pair hevc1080 "$ROOT/tmp/ppt_video_barcode_hevc_1080.ppsx" hevc
run_pair hevc4k   "$ROOT/tmp/ppt_video_barcode_hevc_4k.ppsx"  hevc

if [ "$visible_skip" = 1 ]; then
  echo "RESULT SKIP"
  exit 3
fi
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
