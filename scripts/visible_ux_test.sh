#!/bin/bash
# Visible UX regression (needs an unlocked console session + Screen Recording permission for tools/ScreenCap.app):
#  1) barcode video pacing on NVMTL (default knobs) at 720p, 1080p and 4K: in-order frames (0 backward jumps),
#     timeline fps ~= 30, bounded skipped frames, no NVMTL errors. High-resolution decks are generated into tmp/
#     from scripts/make_framecoded_video.swift (never touches test/).
#  2) full-screen slide-switch latency: pages_probe default vs NVK_VA_CACHE=0 control; dwell median <= 1000 ms and
#     <= 0.6x control, pool/VA markers present in the plugin logs.
#  3) mtlprobe sanity.
# A locked console (rc 4) or missing Screen Recording permission (rc 3) is reported as a FAIL/SKIP, not a PASS:
# PASS means the visible checks actually ran.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
mkdir -p "$RES/video_res" "$RES/pages"

need_mp4() {  # need_mp4 <out.mp4> <W> <H>
    local out="$1" w="$2" h="$3" bin="$ROOT/tmp/make_framecoded_video"
    [ -s "$out" ] && return 0
    if [ ! -x "$bin" ] || [ "$ROOT/scripts/make_framecoded_video.swift" -nt "$bin" ]; then
        swiftc -O -o "$bin" "$ROOT/scripts/make_framecoded_video.swift" || return 1
    fi
    "$bin" "$out" "$w" "$h" >/dev/null 2>&1 || return 1
}

echo "== barcode video pacing at 720p / 1080p / 4K (NVMTL default) =="
if [ ! -s "$ROOT/tmp/ppt_video_barcode.ppsx" ]; then
    "$PY" "$ROOT/scripts/make_barcode_ppsx.py" --force >/dev/null || { echo "FAIL: build 720p deck"; fail=1; }
fi
if need_mp4 "$ROOT/tmp/framecoded_1080.mp4" 1920 1080 && "$PY" "$ROOT/scripts/make_barcode_ppsx.py" \
        --mp4 "$ROOT/tmp/framecoded_1080.mp4" --out "$ROOT/tmp/ppt_video_barcode_1080.ppsx" --force >/dev/null; then :; else
    echo "FAIL: build 1080p deck"; fail=1
fi
if need_mp4 "$ROOT/tmp/framecoded_4k.mp4" 3840 2160 && "$PY" "$ROOT/scripts/make_barcode_ppsx.py" \
        --mp4 "$ROOT/tmp/framecoded_4k.mp4" --out "$ROOT/tmp/ppt_video_barcode_4k.ppsx" --force >/dev/null; then :; else
    echo "FAIL: build 4K deck"; fail=1
fi

run_res() {  # run_res <tag> <ppsx> <max_skips>
    local tag="$1" ppsx="$2" maxskip="$3"
    rm -rf "$RES/video_res/$tag"
    "$PY" "$ROOT/scripts/video_pace_bench.py" --name "$tag" --outdir "$RES/video_res" --seconds 16 --attempts 2 \
        --settle-timeout 120 --load-threshold 16 --ppsx "$ppsx" --config "nvmtl:1" > "$RES/video_res/${tag}.txt" 2>&1
    local rc=$?
    tail -2 "$RES/video_res/${tag}.txt" | sed 's/^/  /'
    if [ "$rc" = 3 ] || [ "$rc" = 4 ]; then
        echo "FAIL/SKIP: $tag: visible capture unavailable (rc=$rc LOCKED/TCC; unlocked session + Screen Recording required)"
        return 1
    fi
    "$PY" - "$RES/video_res/$tag/summary.json" "$tag" "$maxskip" <<'PY'
import json, os, sys
p, tag, maxskip = sys.argv[1], sys.argv[2], int(sys.argv[3])
if not os.path.exists(p):
    print("FAIL: %s: no summary.json" % tag); sys.exit(1)
s = json.load(open(p))
cfgs = s.get("configs") or []
if not cfgs:
    print("FAIL: %s: no config ran" % tag); sys.exit(1)
c = cfgs[0]
ok = True
def chk(cond, msg):
    global ok
    print(("PASS: " if cond else "FAIL: ") + msg)
    if not cond: ok = False
chk(bool(c.get("pass")), "%s: playback valid and in order (valid %s, last %s)" % (tag, c.get("valid"), c.get("last")))
chk((c.get("timeline_fps") or 0) >= 28.5, "%s: timeline fps >= 28.5 (%.2f)" % (tag, c.get("timeline_fps") or 0))
chk(not c.get("backward_jumps"), "%s: no backward old-frame jumps (%s)" % (tag, len(c.get("backward_jumps") or [])))
chk((c.get("skipped_frames") or 0) <= maxskip, "%s: skipped frames <= %d (%s)" % (tag, maxskip, c.get("skipped_frames")))
check_err = (c.get("nvmtl") or {}).get("errors", 0)
chk(check_err == 0, "%s: NVMTL log has no errors (%s)" % (tag, check_err))
print("  %s: p50 %s ms, p95 %s ms, p99 %s ms, max %s ms, stutter %s, CPU mean %s%%, GPU max %s%%, temp %s C, VRAM %s MB" % (
    tag, c.get("interval_p50_ms"), c.get("interval_p95_ms"), c.get("interval_p99_ms"), c.get("interval_max_ms"),
    c.get("stutter_gt66ms"), c.get("cpu_pct_mean"), c.get("gpu_core_util_max"), c.get("temp_c_max"),
    round((c.get("vram_used_max") or 0) / 1048576.0, 1)))
sys.exit(0 if ok else 1)
PY
    return $?
}

run_res res720  "$ROOT/tmp/ppt_video_barcode.ppsx"      4 || fail=1
run_res res1080 "$ROOT/tmp/ppt_video_barcode_1080.ppsx" 4 || fail=1
# 4K (3840x2160, ~33 MB RGBA per frame through Apple decode -> host upload -> NVK): measured 4-16 skipped frames
# per 16 s across runs (timeline still ~30 fps, 0 backward jumps); allow 20 so the check catches real regressions.
run_res res4k   "$ROOT/tmp/ppt_video_barcode_4k.ppsx"   20 || fail=1

echo "== full-screen slide-switch latency: pages_probe default vs NVK_VA_CACHE=0 =="
if "$PY" "$ROOT/scripts/make_pages_probe_ppsx.py" --adv-ms 250 --slides 10 --force > "$RES/pages_ppsx.txt" 2>&1; then :; else
    echo "FAIL: make_pages_probe_ppsx"; fail=1
fi
rm -rf "$RES/pages/default" "$RES/pages/control"
"$PY" "$ROOT/scripts/pages_probe.py" --name visible --outdir "$RES/pages/default" --seconds 16 --attempts 2 \
    --settle-timeout 120 --load-threshold 16 --min-transitions 4 > "$RES/pages-default.txt" 2>&1
rca=$?
tail -3 "$RES/pages-default.txt" | sed 's/^/  /'
"$PY" "$ROOT/scripts/pages_probe.py" --name visible_control --outdir "$RES/pages/control" --seconds 16 --attempts 2 \
    --settle-timeout 120 --load-threshold 16 --min-transitions 4 --env NVK_VA_CACHE=0 > "$RES/pages-control.txt" 2>&1
rcb=$?
tail -3 "$RES/pages-control.txt" | sed 's/^/  /'
if [ "$rca" = 3 ] || [ "$rca" = 4 ] || [ "$rcb" = 3 ] || [ "$rcb" = 4 ]; then
    echo "FAIL/SKIP: pages_probe rc=$rca/$rcb (LOCKED/TCC; visible capture unavailable)"
    fail=1
elif [ "$rca" != 0 ] || [ "$rcb" != 0 ]; then
    echo "FAIL: pages_probe rc=$rca/$rcb"; fail=1
else
    if "$PY" - "$RES/pages/default" "$RES/pages/control" <<'PY'
import json, os, sys
def load(d):
    p = os.path.join(d, "summary.json")
    if not os.path.exists(p): return None, "", ""
    s = json.load(open(p))
    lp = os.path.join(d, "attempt_1", "nvmtl.log")
    sp = os.path.join(d, "attempt_1", "ppt-stderr.txt")
    log = open(lp, errors="replace").read() if os.path.exists(lp) else ""
    err = open(sp, errors="replace").read() if os.path.exists(sp) else ""
    return s, log, err
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
a, alog, aerr = load(sys.argv[1]); b, blog, berr = load(sys.argv[2])
chk(a is not None and b is not None, "both page-switch runs produced a summary")
if a and b:
    dm_a, dm_b = a.get("dwell_median_ms"), b.get("dwell_median_ms")
    chk(a.get("n_transitions", 0) >= 4 and b.get("n_transitions", 0) >= 4,
        "both runs observed >= 4 slide transitions (default %s, control %s)" % (a.get("n_transitions"), b.get("n_transitions")))
    print("  dwell median: default %s ms (switch %s ms, max %s) | control %s ms (switch %s ms, max %s)" % (
        dm_a, a.get("switch_median_ms"), a.get("dwell_max_ms"), dm_b, b.get("switch_median_ms"), b.get("dwell_max_ms")))
    if dm_a is not None and dm_b is not None:
        chk(dm_a <= 1000.0, "default slide dwell median <= 1000 ms (%.1f ms)" % dm_a)
        chk(dm_a <= 0.6 * dm_b, "default slide dwell median <= 0.6x control (%.3fx: %.1f vs %.1f ms)" % (dm_a / dm_b, dm_a, dm_b))
    chk("vk: multisample image pool ON" in alog, "default plugin log shows multisample pool ON")
    chk("multisample image pool: " in alog, "default plugin log shows placed multisample images")
    chk("vk: large image pool ON" in alog, "default plugin log shows large image pool ON")
    chk("vk: large image pool: " in alog, "default plugin log shows placed large-pool images")
    chk("nvk: va cache ON" in aerr, "default stderr shows the NVK VA cache ON")
    chk("nvk: va cache OFF" in berr, "control stderr shows the NVK VA cache OFF")
sys.exit(0 if ok else 1)
PY
    then :; else fail=1; fi
fi

echo "== mtlprobe sanity =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
    rm -f "$RES/nvmtl-probe.log"
    NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
        "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
    if grep "RESULT OK" "$RES/mtlprobe.txt" >/dev/null; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
else
    echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
