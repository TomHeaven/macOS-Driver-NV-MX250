#!/bin/bash
# test87: non-fullscreen (windowed slideshow) video playback regression (visible, 80 Hz barcode).
#
# Covers the remaining TODO 2b.6 "non-fullscreen" item with an automatable, UI-permission-free scenario: the same
# barcode deck (tmp/ppt_video_barcode.ppsx) is rebuilt with the OOXML show type "browsed by an individual (window)"
# (ppt/presProps.xml <p:showPr><p:browse/></p:showPr>), so PowerPoint opens the autoplay slideshow in a normal
# non-fullscreen window instead of filling the display. True edit-view click-to-play still needs a UI click, but this
# exercises the windowed rendering path: the slide is fitted into the window content area (3000x1744 px on this
# display instead of the 3000x2000 fullscreen surface) and PowerPoint presents at up to 60 Hz (two presents per
# 30 fps video frame) while the 1280x720 frames still arrive through the host-pages upload path.
#
# Checks:
#  1) installed NVMTL plugin sanity: sha equals staging, or (test-only job with no staged build) the known-good
#     manifest backup taken by run_preboot; codesign; release markers
#  2) hostmem_probe + mtlprobe regression (scripts/hostmem_test.sh)
#  3) build tmp/ppt_video_barcode_window.ppsx with --windowed and verify the <p:browse/> show type is present
#  4) 16 s windowed A/B barcode pacing (Intel vs NVMTL):
#       - both playbacks valid and in order; window geometry recorded and non-fullscreen (window height < screen
#         height, video rect height < screen height)
#       - timeline >= 28.5 fps on both, NVMTL 0 backward jumps, NVMTL skipped <= 20, NVMTL distinct >= 14
#         (distinct is lower than timeline only because the 80 Hz capture runs at ~30-45 Hz effective; timeline and
#         skipped_frames come from the decoded frame numbers themselves)
#       - NVMTL log: no real errors (a refused 4 KB host-pointer import is a benign fallback and counted separately),
#         NVDEC not registered / no nvd264/StartSession stderr, windowed surface size (width x content height) in the
#         fused readback log, host-page uploads through the upload worker, ~3.69 MB/frame for the 1280x720 video
#   A locked console (rc 4) or missing Screen Recording permission (rc 3) is a SKIP (not a silent PASS).
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
visible_skip=0
mkdir -p "$RES/windowed"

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
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then
  echo "PASS: release build markers"
else
  echo "FAIL: release markers"; fail=1
fi
if grep -q "blit->surface readback fused" "$STR" && grep -q "surface-in deferred fresh" "$STR"; then
  echo "PASS: windowed path markers present (fused readback + deferred fresh upload)"
else
  echo "FAIL: expected fused/deferred markers missing from plugin"; fail=1
fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== preparing windowed barcode deck =="
BASE_PPSX="$ROOT/tmp/ppt_video_barcode.ppsx"
WIN_PPSX="$ROOT/tmp/ppt_video_barcode_window.ppsx"
if [ ! -s "$BASE_PPSX" ]; then
  "$PY" "$ROOT/scripts/make_barcode_ppsx.py" --force >/dev/null || { echo "FAIL: cannot build base barcode ppsx"; fail=1; }
fi
if [ -s "$BASE_PPSX" ]; then
  if "$PY" "$ROOT/scripts/make_barcode_ppsx.py" --windowed --out "$WIN_PPSX" --force >/dev/null; then
    if "$PY" - "$WIN_PPSX" <<'PYZIP'
import sys, zipfile
try:
    z = zipfile.ZipFile(sys.argv[1])
    s = z.read("ppt/presProps.xml").decode("utf-8")
    ok = z.testzip() is None and "<p:showPr" in s and "<p:browse" in s and "slide2.xml" in str(z.namelist())
    sys.exit(0 if ok else 1)
except Exception:
    sys.exit(1)
PYZIP
    then echo "PASS: windowed deck ready ($WIN_PPSX, showPr=browse)"
    else echo "FAIL: windowed ppsx missing <p:browse/> show type or corrupt"; fail=1; fi
  else
    echo "FAIL: make_barcode_ppsx.py --windowed failed"; fail=1
  fi
fi

if [ -s "$WIN_PPSX" ]; then
  echo "== windowed pacing A/B (Intel vs NVMTL, 16 s each) =="
  rm -rf "$RES/windowed"
  env NVMTL_PROCESS_ENV=1 "$PY" "$ROOT/scripts/video_pace_bench.py" --name windowed --outdir "$RES/windowed" \
      --seconds 16 --attempts 2 --settle-timeout 120 --load-threshold 16 \
      --ppsx "$WIN_PPSX" --windowed --config intel:0 --config nvmtl:1 > "$RES/windowed-pacing.txt" 2>&1
  rc=$?
  tail -4 "$RES/windowed-pacing.txt" | sed 's/^/  /'
  if [ "$rc" = 3 ] || [ "$rc" = 4 ]; then
    echo "SKIP: windowed visible capture unavailable (rc=$rc LOCKED/TCC; unlocked session + Screen Recording required)"
    visible_skip=1
  elif [ "$rc" != 0 ]; then
    echo "FAIL: video_pace_bench --windowed rc=$rc"; fail=1
  else
    "$PY" - "$RES/windowed/windowed/summary.json" <<'PYCHK'
import json, os, re, sys
summary = sys.argv[1]
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
if not os.path.exists(summary):
    print("FAIL: no summary.json at %s" % summary); sys.exit(1)
s = json.load(open(summary))
cfgs = {c.get("config", {}).get("name"): c for c in (s.get("configs") or [])}
intel = cfgs.get("intel"); nv = cfgs.get("nvmtl")
if not intel or not nv:
    print("FAIL: missing intel/nvmtl config (got %s)" % sorted(cfgs)); sys.exit(1)
print("  [windowed] intel: distinct %.2f timeline %.2f p50 %s p95 %s skipped %s cpu %.1f%% | nvmtl: distinct %.2f timeline %.2f p50 %s p95 %s skipped %s cpu %.1f%% gpu %s%% temp %s C" % (
    intel.get("distinct_fps") or 0, intel.get("timeline_fps") or 0, intel.get("interval_p50_ms"),
    intel.get("interval_p95_ms"), intel.get("skipped_frames"), intel.get("cpu_pct_mean") or 0,
    nv.get("distinct_fps") or 0, nv.get("timeline_fps") or 0, nv.get("interval_p50_ms"),
    nv.get("interval_p95_ms"), nv.get("skipped_frames"), nv.get("cpu_pct_mean") or 0,
    nv.get("gpu_core_util_max"), nv.get("temp_c_max")))
chk(bool(intel.get("pass")) and bool(nv.get("pass")),
    "both Intel and NVMTL windowed playbacks are valid and in order (intel last %s, nvmtl last %s)" % (intel.get("last"), nv.get("last")))
for name, c in (("intel", intel), ("nvmtl", nv)):
    g = c.get("window_geometry") or {}
    wp = g.get("window_pts"); sp = g.get("screen_pts"); vr = g.get("video_rect_px"); px = g.get("screen_px")
    chk(bool(wp) and bool(sp) and bool(vr),
        "%s: slideshow window + video rect detected (%s; video_rect_px=%s)" % (name, wp, vr))
    if wp and sp and vr and px:
        chk(wp[3] < sp[1] - 10 and vr[3] < px[1] - 50,
            "%s: playback is non-fullscreen (window %sx%s pt on %sx%s pt screen; video rect height %s of %s px)" % (
                name, wp[2], wp[3], sp[0], sp[1], vr[3], px[1]))
chk((intel.get("timeline_fps") or 0) >= 28.5, "Intel timeline fps >= 28.5 (%.2f)" % (intel.get("timeline_fps") or 0))
chk((nv.get("timeline_fps") or 0) >= 28.5, "NVMTL timeline fps >= 28.5 (%.2f)" % (nv.get("timeline_fps") or 0))
chk(not nv.get("backward_jumps"), "NVMTL has no backward old-frame jumps (%d)" % len(nv.get("backward_jumps") or []))
chk((nv.get("distinct_fps") or 0) >= 14.0, "NVMTL distinct fps >= 14 (%.2f)" % (nv.get("distinct_fps") or 0))
chk((nv.get("skipped_frames") or 0) <= 20, "NVMTL skipped frames <= 20 (%s; Intel %s)" % (nv.get("skipped_frames"), intel.get("skipped_frames")))
chk((intel.get("skipped_frames") or 0) <= 20, "Intel skipped frames <= 20 (%s)" % (intel.get("skipped_frames")))
nvm = nv.get("nvmtl") or {}
chk(nvm.get("errors", 1) == 0, "NVMTL log has no real errors (%s; benign 4 KB host-import fallbacks %s)" % (
    nvm.get("errors"), nvm.get("host_import_refused")))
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
    chk(False, "no nvmtl attempt directory found"); sys.exit(1)
logp = os.path.join(att, "nvmtl.log")
log = open(logp, errors="replace").read() if os.path.exists(logp) else ""
errp = os.path.join(att, "ppt-stderr.txt")
err = open(errp, errors="replace").read() if os.path.exists(errp) else ""
chk("nvd264:" not in err and "StartSession: engine open failed" not in err, "PowerPoint stderr has no NVDEC failure lines")
chk("nvdec: H.264 decoder NOT registered" in log, "NVMTL log shows the H.264 NVDEC decoder is not registered (Apple decode)")
chk(re.search(r"uploads (\d+) \(host (\d+)\)", log) is not None, "video census shows frame uploads through imported host pages")
chk("surface-in deferred" in log and "uploads on the upload worker" in log, "windowed video frames go through the deferred upload worker")
chk("G13 surface-out fused" in log, "windowed surface-out uses the fused blit->surface readback path")
# Expected windowed surface = window content area in pixels: width x (window bottom - title bar end).
g = nv.get("window_geometry") or {}
exp_surf = None
try:
    wp = g["window_pts"]; sc = g["scale"]; ct = g["content_top_px"]
    sw = int(round(wp[2] * sc[0])); sh = int(round((wp[1] + wp[3]) * sc[1] - ct))
    exp_surf = "%dx%d" % (sw, sh)
except Exception:
    pass
if exp_surf:
    chk(exp_surf in log, "windowed slideshow renders to the non-fullscreen window surface %s (fused readback log)" % exp_surf)
else:
    chk("3000x1744" in log, "windowed slideshow renders to the 3000x1744 non-fullscreen window surface")
per = []
for n_up, mb in re.findall(r"uploads (\d+) \(host \d+\) ([\d.]+) MB", log):
    if int(n_up) >= 10:
        per.append(float(mb) / int(n_up))
if per:
    med = sorted(per)[len(per) // 2]
    expect = (1280 * 720 * 4) / 1e6
    chk(abs(med - expect) <= 0.5, "windowed upload size is ~%.2f MB/frame (steady census median %.2f MB/frame)" % (expect, med))
else:
    chk(False, "no steady host upload census line with MB in the NVMTL log")
sys.exit(0 if ok else 1)
PYCHK
    [ $? = 0 ] || fail=1
  fi
fi

if [ "$visible_skip" = 1 ]; then
  echo "RESULT SKIP"
  exit 3
fi
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
