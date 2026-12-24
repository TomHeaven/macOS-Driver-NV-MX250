#!/bin/bash
# test52: NVMTL render pipeline state cache (default ON, NVMTL_PIPE_CACHE=0 control) + video-path census.
# PowerPoint creates fresh MTLFunction objects and asks for the same render pipeline state on every video frame; the
# cache returns the immutable NVMTLRenderPipelineState keyed on the function SPIR-V + descriptor instead of building a
# new VkPipeline each time. Checks:
#  1) installed NVMTLDriver signature + new markers ("pipeline cache:", "video census", "NVMTL_PIPE_CACHE") + NVDEC opt-in marker
#  2) telemetry run (capture-free, 12 s, default ON): cache ON, hits > 0, few misses/entries, pipeline_key_lines far below
#     the ~1000/8 s baseline, a video census line with passes/readbacks, NVDEC still default-off (no nvd264/StartSession
#     stderr, "decoder NOT registered" in the log), no FAILED/REFUSED errors
#  3) telemetry run with NVMTL_PIPE_CACHE=0 (8 s): log shows OFF and fresh pipeline keys return (knob works), no errors
#  4) 16 s screen-captured barcode playback (tools/ScreenCap.app): no backward old-frame jumps, >=300 frames; TCC_SKIP
#     (rc=3) is reported but not fatal when Screen Recording is unavailable in this context
#  5) mtlprobe sanity on NVRMLegacy/NVK/NVMTL
# Note: python3 must be /usr/local/bin/python3 for tools/ScreenCap.app in the postboot LaunchAgent context (the platform
# /usr/bin/python3 resets TCC responsibility); PATH is set accordingly below.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
PLUG=/Library/GPUBundles/NVMTLDriver.bundle
BIN="$PLUG/Contents/MacOS/NVMTLDriver"
fail=0
mkdir -p "$RES"

echo "== installed NVMTLDriver =="
shasum -a 256 "$BIN" || fail=1
if codesign --verify --deep --strict "$PLUG"; then echo "codesign: ok"; else echo "FAIL: codesign verify"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$BIN" > "$STR" 2>/dev/null || true
for pat in "pipeline cache:" "video census" "NVMTL_PIPE_CACHE" "NVMTL_NVDEC=1 opts in"; do
  if grep -F "$pat" "$STR" >/dev/null; then echo "marker: $pat present"; else echo "FAIL: installed plugin lacks marker: $pat"; fail=1; fi
done
if grep -F "Microsoft PowerPoint" "$STR" >/dev/null; then echo "schedule policy: Microsoft PowerPoint rule present"; else echo "FAIL: missing PowerPoint schedule policy"; fail=1; fi

echo "== telemetry: pipeline cache ON (12 s playback) =="
TEL="$RES/telemetry"; mkdir -p "$TEL"
"$PY" "$ROOT/scripts/video_telemetry.py" --name cache_on --seconds 12 --outdir "$TEL" > "$RES/telemetry_on.txt" 2>&1 || fail=1
tail -2 "$RES/telemetry_on.txt" | sed 's/^/  /'
if "$PY" - "$TEL/cache_on/summary.json" <<'PY'
import json, os, re, sys
p = sys.argv[1]
if not os.path.exists(p): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(p))
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
n = s.get("nvmtl") or {}
chk(s.get("pipeline_cache_on") is True, "plugin logged pipeline cache ON")
chk(s.get("pipeline_cache_hits_max", 0) > 0, "cache hits logged (max %s)" % s.get("pipeline_cache_hits_max"))
chk(s.get("pipeline_cache_entries_max", 0) <= 256 and s.get("pipeline_cache_entries_max", 0) > 0,
    "cache bounded and populated (entries max %s)" % s.get("pipeline_cache_entries_max"))
chk(s.get("pipeline_cache_misses_max", 0) <= 64, "few cache misses (max %s <= 64)" % s.get("pipeline_cache_misses_max"))
chk(s.get("pipeline_key_lines", 99999) <= 250, "pipeline key lines dropped (12 s: %s; baseline ~1000/8 s)" % s.get("pipeline_key_lines"))
chk(s.get("video_census_lines", 0) >= 1, "video census line emitted (%s)" % s.get("video_census_lines"))
vc = s.get("video_census_last") or ""
chk("passes" in vc and "readbacks" in vc, "video census carries passes/readbacks")
m = re.search(r"readbacks (\d+)", vc)
chk(bool(m) and int(m.group(1)) > 0, "video census shows surface readbacks > 0")
chk(s.get("not_registered", 0) >= 2 and s.get("registered", 0) == 0, "NVDEC still default-off (NOT registered lines %s)" % s.get("not_registered"))
chk(s.get("nvd264_stderr", 0) == 0 and s.get("vt_session_stderr", 0) == 0, "no nvd264/StartSession stderr")
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "cache ON: PASS"; else echo "FAIL: cache ON checks"; fail=1; fi

echo "== telemetry: NVMTL_PIPE_CACHE=0 control (8 s playback) =="
"$PY" "$ROOT/scripts/video_telemetry.py" --name cache_off --seconds 8 --outdir "$TEL" --env NVMTL_PIPE_CACHE=0 > "$RES/telemetry_off.txt" 2>&1 || fail=1
tail -2 "$RES/telemetry_off.txt" | sed 's/^/  /'
if "$PY" - "$TEL/cache_off/summary.json" <<'PY'
import json, os, sys
p = sys.argv[1]
if not os.path.exists(p): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(p))
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
chk(s.get("pipeline_cache_off") is True, "NVMTL_PIPE_CACHE=0 logs cache OFF")
chk(s.get("pipeline_key_lines", 0) >= 100, "fresh pipeline keys still built with cache off (%s)" % s.get("pipeline_key_lines"))
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "cache OFF control: PASS"; else echo "FAIL: cache OFF control"; fail=1; fi

echo "== barcode video frame order / pacing (16 s, screen capture) =="
PACE="$RES/pace"; mkdir -p "$PACE"
PACE_RC=0
"$PY" "$ROOT/scripts/video_pace_bench.py" --name nvmtl --seconds 16 --attempts 2 --outdir "$PACE" \
      --config "nvmtl:1:" > "$RES/pace.txt" 2>&1 || PACE_RC=$?
if [ "$PACE_RC" = 0 ]; then
  echo "pacing: PASS (no backward old-frame jumps)"
  grep -E '^\{"name"' "$RES/pace.txt" | tail -1 | sed 's/^/  /' || true
elif [ "$PACE_RC" = 3 ]; then
  echo "TCC_SKIP: Screen Recording denied in this context (pacing not measured; cache checks above stand)"
else
  echo "FAIL: barcode playback pacing/order test rc=$PACE_RC"; fail=1
  tail -5 "$RES/pace.txt" | sed 's/^/  /' || true
fi

echo "== mtlprobe sanity on installed plugin/NVK/NVRMLegacy =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
  rm -f "$RES/nvmtl-probe.log"
  NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
    "$ROOT/auto/bin/run_timeout.py" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
  if grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
else
  echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
