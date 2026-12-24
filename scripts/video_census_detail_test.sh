#!/bin/bash
# test54: extended 2 s video-path census for the PowerPoint slideshow path (33 render passes + one 24 MB surface-out
# readback per present, GPU 100%): passes bucketed by (pipeline, render-target image, w x h, format, LOAD, first
# draw's vertex count, scissor coverage), passes per command buffer, surface upload calls/bytes/wait, and the binary
# image (dladdr) that creates the render encoders and samplers (mso40ui / Gfx / PowerPoint / ...).
# Checks: installed plugin + release markers + hostmem_probe/mtlprobe regression + 12 s PowerPoint telemetry with the
# new fields, host-import readbacks with no CPU copy, NVDEC default-off, no errors.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
fail=0
mkdir -p "$RES"

echo "== installed NVMTL plugin =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" || fail=1
if codesign --verify --strict "$PL"; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$PL/Contents/MacOS/NVMTLDriver" > "$STR" || true
if grep -q "vc bucket: n=" "$STR" && grep -q "vc caller %s: %s" "$STR"; then echo "PASS: plugin carries the pass/upload census and caller logging"; else echo "FAIL: census strings missing"; fail=1; fi
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then echo "PASS: release build markers"; else echo "FAIL: release markers"; fail=1; fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== telemetry: PowerPoint video path pass/upload detail (12 s) =="
TEL="$RES/telemetry"; mkdir -p "$TEL"
"$PY" "$ROOT/scripts/video_telemetry.py" --name census --seconds 12 --outdir "$TEL" > "$RES/telemetry.txt" 2>&1 || fail=1
tail -2 "$RES/telemetry.txt" | sed 's/^/  /'
LOG="$TEL/census/nvmtl.log"
grep -E "video census |vc bucket:|vc caller " "$LOG" > "$RES/census.txt" 2>/dev/null || true
echo "-- census lines --"; grep -E "video census " "$RES/census.txt" | sed 's/^/  /' || true
echo "-- last buckets / callers --"; tail -14 "$RES/census.txt" | grep -E "vc bucket:|vc caller " | sed 's/^/  /' || true
if "$PY" - "$TEL/census/summary.json" "$LOG" <<'PY'
import json, os, re, sys
sp, lp = sys.argv[1], sys.argv[2]
if not os.path.exists(sp): print("FAIL: missing summary.json"); sys.exit(1)
s = json.load(open(sp)); ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
txt = open(lp, errors="replace").read() if os.path.exists(lp) else ""
vc = s.get("video_census_last") or ""
chk("readbacks" in vc and "uploads" in vc and "cb passes" in vc, "video census carries readback, upload and cb-pass fields")
m = re.search(r"readbacks (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms copy ([0-9.]+) ms", vc)
chk(bool(m), "video census readback fields parse")
if m:
    rb, host, copy = int(m.group(1)), int(m.group(2)), float(m.group(5))
    chk(rb > 0 and host == rb, "all surface readbacks use imported host pages (%d/%d)" % (host, rb))
    chk(copy <= 1.0, "no CPU copy in surface-out (%.1f ms)" % copy)
u = re.search(r"uploads (\d+) \(host (\d+)\) ([0-9.]+) MB wait ([0-9.]+) ms", vc)
chk(bool(u) and int(u.group(1)) > 0, "surface uploads counted (%s)" % (u.group(1) if u else "none"))
b = re.search(r"cb passes (\d+) in (\d+) cbs", vc)
chk(bool(b) and int(b.group(1)) > 0, "passes-per-command-buffer counted (%s)" % (b.group(1) if b else "none"))
bk = re.findall(r"vc bucket: n=(\d+) pipe=(\S+) img=(\S+) (\d+)x(\d+) fmt=(\d+) load=(\d+) s=(\d+) verts=(\d+) cover=(\d+)", txt)
chk(len(bk) > 0, "per-pass buckets recorded (%d)" % len(bk))
if bk:
    big = [x for x in bk if int(x[3]) >= 2000 and int(x[4]) >= 1000]
    chk(bool(big), "3000x2000 passes appear in the buckets (%d rows)" % len(bk))
    chk(any(int(x[6]) == 1 for x in bk), "LOAD passes appear in the buckets")
    chk(any(int(x[8]) == 0 for x in bk), "4-vertex draws appear in the buckets")
chk(len(re.findall(r"vc caller encoder:", txt)) >= 1, "render encoder caller image logged")
chk(len(re.findall(r"vc caller sampler:", txt)) >= 1, "sampler caller image logged")
chk(s.get("registered", 0) == 0 and s.get("not_registered", 0) >= 2, "NVDEC still default-off")
chk(s.get("errors", 1) == 0, "no FAILED/REFUSED lines in nvmtl.log")
sys.exit(0 if ok else 1)
PY
then echo "telemetry: PASS"; else echo "FAIL: telemetry checks"; fail=1; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
