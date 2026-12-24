#!/bin/bash
# test58: blit -> surface readback fusion (NVMTL_BLIT_READBACK, on for applications).
#
# PowerPoint renders each slideshow frame into a 3000x2000 private image, blits it into an IOSurface-backed private
# image and reads that image back into the IOSurface's host pages. Both GPU copies run on the copy engine, so the blit
# only exists to be read back. For a full copy from a plain private 2D image to a plain single-plane IOSurface texture
# the plugin now records the copy from the source image directly into the surface's host pages inside the blit command
# buffer: no destination-image blit, no separate readback submission, no host round trip between the blit fence and the
# readback. The surface's private image is marked stale and any later GPU use uploads the published host pages. A
# command buffer that records more blit work after the copy materializes the surface image from the host pages (the
# fallback). NVMTL_BLIT_READBACK=0 keeps the old path; WindowServer stays on the old path.
#
# Checks:
#  1) installed plugin sha/codesign/release markers + fusion markers (async surface upload and adaptive batches kept)
#  2) hostmem_probe + mtlprobe regression; host unit tests
#  3) tmp/nvmtltest (scripts/hostimport_probe.m) default vs NVMTL_BLIT_READBACK=0: every existing pixel test plus the
#     new fusion test (surface pages after each copy, sampling the surface afterwards, the second surface of the pair,
#     the materialize fallback when the blit command buffer records a later op) passes; the default log carries the
#     fusion markers and the disabled log does not
#  4) 12 s PowerPoint telemetry default vs NVMTL_BLIT_READBACK=0: playback detected; the default log shows fused
#     copies / fused surface-outs and readback wait per readback far below the old path; the control log shows the old
#     separate readback wait; host==readbacks, copy<=1 ms, NVDEC default-off, no errors
#  5) barcode pacing/order (16 s): 0 backward jumps; TCC_SKIP(3) and LOCKED_SKIP(4) tolerated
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
for pat in "G13 blit->surface readback fusion" "NVMTL_BLIT_READBACK" "G13 surface-out fused" "blit->surface readback fused" "surface upload async (imported pages)" "adaptive batches from 2 up to"; do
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

echo "== nvmtltest: blit->surface readback fusion + regressions (default vs NVMTL_BLIT_READBACK=0) =="
MARK="$ROOT/auto/state/blit_fusion_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous blit-fusion probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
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
  rm -f "$RES/nvmtltest-default.log" "$RES/nvmtltest-disabled.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-default.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-default.txt" 2>&1 || { echo "FAIL: nvmtltest default rc=$?"; fail=1; }
  NVMTL_BLIT_READBACK=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-disabled.log" \
    "$RUN_TIMEOUT" 180 "$ROOT/tmp/nvmtltest" > "$RES/nvmtltest-disabled.txt" 2>&1 || { echo "FAIL: nvmtltest disabled rc=$?"; fail=1; }
  grep -E "fusion|RESULT" "$RES/nvmtltest-default.txt" | sed 's/^/  default: /' || true
  grep -E "RESULT|MISMATCH|FAIL" "$RES/nvmtltest-disabled.txt" | sed 's/^/  disabled: /' || true
  for m in default disabled; do
    if grep -q "^RESULT OK" "$RES/nvmtltest-$m.txt" && ! grep -q "^FAIL " "$RES/nvmtltest-$m.txt"; then
      echo "PASS: nvmtltest $m RESULT OK"
    else
      echo "FAIL: nvmtltest $m"; grep -E "FAIL|MISMATCH" "$RES/nvmtltest-$m.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1
    fi
  done
  nf() { grep -c -F -- "$1" "$2" 2>/dev/null || true; }
  if grep -q "blit->surface readback fusion ON" "$RES/nvmtltest-default.log" && [ "$(nf 'G13 blit->surface readback fused #' "$RES/nvmtltest-default.log")" -ge 3 ] && [ "$(nf 'G13 surface-out fused #' "$RES/nvmtltest-default.log")" -ge 3 ]; then
    echo "PASS: default nvmtltest log shows fused copies ($(nf 'G13 blit->surface readback fused #' "$RES/nvmtltest-default.log")) and fused surface-outs ($(nf 'G13 surface-out fused #' "$RES/nvmtltest-default.log"))"
  else
    echo "FAIL: default nvmtltest log lacks fusion evidence"; fail=1
  fi
  if grep -q "G13 blit->surface readback fusion fallback #" "$RES/nvmtltest-default.log"; then
    echo "PASS: fallback path exercised (a command buffer with a later blit op)"
  else
    echo "FAIL: fallback path was not logged by the probe"; fail=1
  fi
  if grep -q "blit->surface readback fusion OFF" "$RES/nvmtltest-disabled.log" && [ "$(nf 'G13 surface-out fused #' "$RES/nvmtltest-disabled.log")" -eq 0 ] && [ "$(nf 'G13 blit->surface readback fused #' "$RES/nvmtltest-disabled.log")" -eq 0 ]; then
    echo "PASS: NVMTL_BLIT_READBACK=0 keeps the old path (no fused lines)"
  else
    echo "FAIL: NVMTL_BLIT_READBACK=0 log shows fusion lines or no OFF marker"; fail=1
  fi
fi

SYNC=""
if [ "$SKIP_REST" = 0 ]; then
  echo "== telemetry: PowerPoint default (blit readback fusion, async surface upload) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name fusion --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 > "$RES/telemetry-fusion.txt" 2>&1 || fail=1
  tail -6 "$RES/telemetry-fusion.txt" | sed 's/^/  /'
  echo "== telemetry: PowerPoint control (NVMTL_BLIT_READBACK=0) =="
  "$PY" "$ROOT/scripts/video_telemetry.py" --name old --seconds 12 --outdir "$RES/telemetry" --attempts 2 --playback-timeout 150 --settle-timeout 120 --env NVMTL_BLIT_READBACK=0 > "$RES/telemetry-old.txt" 2>&1 || fail=1
  tail -6 "$RES/telemetry-old.txt" | sed 's/^/  /'
  if "$PY" - "$RES/telemetry/fusion" "$RES/telemetry/old" <<'PY'
import json, os, re, sys
def load(d):
    p = os.path.join(d, "summary.json")
    if not os.path.exists(p): return None, "", ""
    s = json.load(open(p)); log = open(os.path.join(d, "nvmtl.log"), errors="replace").read() if os.path.exists(os.path.join(d, "nvmtl.log")) else ""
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
    chk("blit->surface readback fusion ON" in alog, "default plugin log reports fusion ON")
    chk("blit->surface readback fusion OFF" in blog, "control plugin log reports fusion OFF")
    fa, sa = counts(alog, "G13 blit->surface readback fused #"), counts(alog, "G13 surface-out fused #")
    fb, sb = counts(blog, "G13 blit->surface readback fused #"), counts(blog, "G13 surface-out fused #")
    print("  fusion log counts: default fused=%d surface-out=%d | control fused=%d surface-out=%d" % (fa, sa, fb, sb))
    # Both markers are rate-limited in the plugin (fused copies: first 4 then every 2000; fused surface-outs: first 6
    # then every 500), so a 12 s slideshow (a few hundred presents) logs exactly 4 and 6 lines.
    chk(fa >= 4 and sa >= 6, "default PowerPoint log shows fused copies (%d) and fused surface-outs (%d)" % (fa, sa))
    chk(fb == 0 and sb == 0, "control log shows no fused copies/surface-outs")
    ca, cb_ = census(alog), census(blog)
    chk(ca is not None and cb_ is not None, "both runs logged a video census")
    if ca and cb_:
        print("  default census: passes %d readbacks %d (host %d) wait %.1f ms copy %.1f ms uploads %d (host %d) -> %.2f ms/readback" % (
            ca["passes"], ca["rb"], ca["rbh"], ca["wait"], ca["copy"], ca["up"], ca["uph"], ca["wait"] / max(1, ca["rb"])))
        print("  control census: passes %d readbacks %d (host %d) wait %.1f ms copy %.1f ms uploads %d (host %d) -> %.2f ms/readback" % (
            cb_["passes"], cb_["rb"], cb_["rbh"], cb_["wait"], cb_["copy"], cb_["up"], cb_["uph"], cb_["wait"] / max(1, cb_["rb"])))
        chk(ca["passes"] >= 300 and ca["rb"] >= 10, "default census shows slideshow-scale work")
        chk(ca["rb"] == ca["rbh"] and cb_["rb"] == cb_["rbh"], "all surface readbacks use imported host pages in both runs")
        chk(ca["copy"] <= 1.0 and cb_["copy"] <= 1.0, "no CPU copy in surface-out in either run")
        wa = ca["wait"] / max(1, ca["rb"]); wb = cb_["wait"] / max(1, cb_["rb"])
        chk(wa <= 2.0, "default fused readback wait per readback is at most 2 ms (%.2f ms)" % wa)
        chk(wb >= 3.0, "control (old path) readback wait per readback stays high (%.2f ms)" % wb)
        chk(wa * 2.0 <= wb, "default readback wait is at least 2x shorter than the old path (%.2f vs %.2f ms)" % (wa, wb))
    # stderr should have no nvd264/vt session failures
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
