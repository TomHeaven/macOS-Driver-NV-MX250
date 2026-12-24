#!/bin/bash
# test83: adaptive host-pages import cache cap (NVMTL_HOST_PAGES_MB) for large video surfaces.
#
# NVMTL imports an IOSurface's locked pages as host-visible device memory (VK_EXT_external_memory_host) so the copy
# engine reads the decoded frame without a CPU copy. The texture keeps that import for its lifetime, so the pages stay
# wired; the per-process byte cap was NVMTL_HOST_PAGES_MB=256 MB. PowerPoint's 4K H.264 playback rotates through
# ~21 3840x2160 VideoToolbox surfaces (33.2 MB each, ~700 MB) plus its two 3000x2000 slide surfaces (24 MB each), so
# at 256 MB only the first ~7 4K surfaces stayed cached: every frame landing on one of the others re-imported and
# pinned 33 MB again (~5.5 ms on the upload worker before its CE copy, measured with scripts/host_pages_probe.m; the
# live 16 s 4K playback logged NVRMLegacy hostMemAllocs delta 230 at 256 MB vs 43 at 1024 MB, and its present
# interval p50 dropped 47.5 -> 37.3 ms, CPU mean 62% -> 53%).
#
# test83 plugin/nvmtl_vk.c: nvmtl_host_pages_cap() default is now physical_memory / 16 clamped to 256..1024 MB
# (16 GB machine -> 1024 MB; NVMTL_HOST_PAGES_MB still overrides, 0 = never keep) and logs the effective cap once.
#
# Checks:
#  1) installed plugin sha equals staged + codesign + release markers + the new cap log marker
#  2) hostmem_probe + mtlprobe regression; host unit tests
#  3) scripts/host_pages_probe.m (16 x 3840x2160 rotating IOSurfaces, 64 frames, sampled pixels verified) at three
#     caps: default (adaptive, 1024 MB here) imports each surface once (NVRMLegacy hostMemAllocs delta <= 0.6x the
#     256 MB control and <= 0.5x the 0 MB worst case); NVMTL_HOST_PAGES_MB=256 (old default) thrashes (delta >= 32);
#     NVMTL_HOST_PAGES_MB=0 re-imports every frame (delta >= 60); all three RESULT OK and pixel-verified; log lines
#     show the effective cap
#  4) PowerPoint 4K barcode playback (16 s, default knobs): playback valid + in order (0 backward jumps), NVMTL log
#     no errors, log shows the adaptive cap, and NVRMLegacy hostMemAllocs delta <= 120 for the run (old cap: ~230);
#     TCC_SKIP(3) / LOCKED_SKIP(4) tolerated for the visible part only
#  5) mtlprobe sanity (inside hostmem_test.sh)
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
mkdir -p "$RES"

hostmem_allocs() {
  ioreg -r -c NVRMLegacy -l -w 0 2>/dev/null | sed -n 's/.*"hostMemAllocs" = \([0-9][0-9]*\).*/\1/p' | head -1
}

echo "== installed NVMTL plugin (adaptive host-pages cache) =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
inst=$(shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" 2>/dev/null)
echo "installed sha256: ${inst:-?}"
echo "staged    sha256: ${stg:-?}"
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then echo "PASS: installed plugin matches the staged build"; else echo "FAIL: installed plugin sha differs from staging"; fail=1; fi
else
  echo "FAIL: no staged plugin in this job"; fail=1
fi
if codesign --verify --strict "$PL"; then echo "PASS: plugin codesign"; else echo "FAIL: plugin codesign"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$PL/Contents/MacOS/NVMTLDriver" > "$STR" || true
for pat in "vk: imported surface pages stay cached up to %lld MB (NVMTL_HOST_PAGES_MB=%s; physical memory %lld MB): a surface's pages stay wired for its texture's lifetime" \
           "NVMTL_HOST_PAGES_MB"; do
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

echo "== host_pages_probe: 16 x 3840x2160 rotating surfaces, 64 frames (default vs 256 MB vs 0 MB) =="
pkill -x "Microsoft PowerPoint" 2>/dev/null || true
sleep 1
if xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
     -o "$ROOT/tmp/host_pages_probe" "$ROOT/scripts/host_pages_probe.m" > "$RES/host_pages_probe.build.txt" 2>&1; then
  codesign -s - -f "$ROOT/tmp/host_pages_probe" >/dev/null 2>&1 || true
else
  echo "FAIL: host_pages_probe build"; tail -10 "$RES/host_pages_probe.build.txt" | sed 's/^/  /'; fail=1
fi

mem_mb=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1048576 ))
exp_cap=$(( mem_mb / 16 ))
[ "$exp_cap" -lt 256 ] && exp_cap=256
[ "$exp_cap" -gt 1024 ] && exp_cap=1024
echo "  hw.memsize=${mem_mb} MB -> expected default cap ${exp_cap} MB"

declare -a pnames pdel psteady
if [ -x "$ROOT/tmp/host_pages_probe" ]; then
  for spec in "default:" "cap256:NVMTL_HOST_PAGES_MB=256" "cap0:NVMTL_HOST_PAGES_MB=0"; do
    name=${spec%%:*}; envv=${spec#*:}
    rm -f "$RES/hostcap-$name.log"
    h0=$(hostmem_allocs); h0=${h0:-0}
    if [ -n "$envv" ]; then
      env NVMTL_ENABLE=1 NVMTL_PROCESS_ENV=1 "$envv" NVMTL_LOG_PATH="$RES/hostcap-$name.log" \
        "$RUN_TIMEOUT" 180 "$ROOT/tmp/host_pages_probe" > "$RES/hostcap-$name.txt" 2>&1
    else
      env NVMTL_ENABLE=1 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/hostcap-$name.log" \
        "$RUN_TIMEOUT" 180 "$ROOT/tmp/host_pages_probe" > "$RES/hostcap-$name.txt" 2>&1
    fi
    rc=$?
    h1=$(hostmem_allocs); h1=${h1:-0}
    d=$((h1 - h0))
    pdel+=("$name:$d")
    grep -aE "created|frames |RESULT|MISMATCH" "$RES/hostcap-$name.txt" | sed 's/^/  /'
    if [ "$rc" != 0 ] || ! grep -q "^RESULT OK" "$RES/hostcap-$name.txt" || ! grep -q "frames 64/64 verified" "$RES/hostcap-$name.txt"; then
      echo "FAIL: host_pages_probe $name rc=$rc (no RESULT OK / 64 frames verified)"; fail=1
    else
      echo "PASS: host_pages_probe $name RESULT OK, 64/64 frames verified, hostMemAllocs delta $d"
    fi
  done
fi

echo "== PowerPoint 4K barcode playback (16 s, adaptive host-pages cap) =="
pace_rc=99
if [ ! -s "$ROOT/tmp/ppt_video_barcode_4k.ppsx" ]; then
  if [ ! -x "$ROOT/tmp/make_framecoded_video" ] || [ "$ROOT/scripts/make_framecoded_video.swift" -nt "$ROOT/tmp/make_framecoded_video" ]; then
    swiftc -O -o "$ROOT/tmp/make_framecoded_video" "$ROOT/scripts/make_framecoded_video.swift" || echo "FAIL: build make_framecoded_video" >&2
  fi
  if [ -x "$ROOT/tmp/make_framecoded_video" ] && [ ! -s "$ROOT/tmp/framecoded_4k.mp4" ]; then
    "$ROOT/tmp/make_framecoded_video" "$ROOT/tmp/framecoded_4k.mp4" 3840 2160 >/dev/null 2>&1 || true
  fi
  "$PY" "$ROOT/scripts/make_barcode_ppsx.py" --mp4 "$ROOT/tmp/framecoded_4k.mp4" --out "$ROOT/tmp/ppt_video_barcode_4k.ppsx" --force >/dev/null 2>&1 || true
fi
rm -rf "$RES/ppt4k"
if [ -s "$ROOT/tmp/ppt_video_barcode_4k.ppsx" ]; then
  h0=$(hostmem_allocs); h0=${h0:-0}
  env NVMTL_PROCESS_ENV=1 "$PY" "$ROOT/scripts/video_pace_bench.py" --name ppt4k --outdir "$RES/ppt4k" \
    --seconds 16 --attempts 2 --settle-timeout 120 --load-threshold 16 --ppsx "$ROOT/tmp/ppt_video_barcode_4k.ppsx" \
    --config "nvmtl:1" > "$RES/ppt4k.txt" 2>&1
  pace_rc=$?
  h1=$(hostmem_allocs); h1=${h1:-0}
  pace_delta=$((h1 - h0))
  echo "  video_pace_bench rc=$pace_rc hostMemAllocs delta=$pace_delta"
  tail -4 "$RES/ppt4k.txt" | sed 's/^/  /'
else
  echo "FAIL: 4K barcode deck missing"; fail=1
fi

if [ "$pace_rc" = 3 ] || [ "$pace_rc" = 4 ]; then
  echo "SKIP: PowerPoint 4K visible pacing unavailable (rc=$pace_rc LOCKED/TCC); probe checks above still ran"
elif [ -n "${pace_delta:-}" ]; then
  if "$PY" - "$RES" "$pace_delta" "$exp_cap" <<'PYHC'
import json, os, re, sys
res, delta, exp_cap = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
p = os.path.join(res, "ppt4k", "ppt4k", "summary.json")
if not os.path.exists(p):
    print("FAIL: no 4K summary.json"); sys.exit(1)
s = json.load(open(p))
c = (s.get("configs") or [{}])[0]
chk(bool(c.get("pass")), "4K playback valid and in order (valid %s, last %s)" % (c.get("valid"), c.get("last")))
chk(not c.get("backward_jumps"), "4K playback has no backward old-frame jumps (%s)" % len(c.get("backward_jumps") or []))
chk((c.get("nvmtl") or {}).get("errors", 0) == 0, "4K NVMTL log has no errors (%s)" % (c.get("nvmtl") or {}).get("errors", 0))
chk(delta <= 120, "PowerPoint 4K hostMemAllocs delta <= 120 (got %d; old 256 MB cap measured ~230)" % delta)
# the run's log must show the adaptive cap (and the host-page upload path was actually used)
logp = os.path.join(res, "ppt4k", "ppt4k", "nvmtl", "attempt_1", "nvmtl.log")
if not os.path.exists(logp):
    alt = os.path.join(res, "ppt4k", "ppt4k", "nvmtl", "attempt_2", "nvmtl.log")
    logp = alt if os.path.exists(alt) else logp
log = open(logp, errors="replace").read() if os.path.exists(logp) else ""
m = re.search(r"imported surface pages stay cached up to (\d+) MB \(NVMTL_HOST_PAGES_MB=unset", log)
chk(bool(m) and int(m.group(1)) == exp_cap, "4K log shows the adaptive host-pages cap (%s MB, expected %d MB)" % (m.group(1) if m else "?", exp_cap))
chk("surface upload async (imported pages)" in log or "uploads" in log, "4K log shows host-page uploads")
sys.exit(0 if ok else 1)
PYHC
  then :; else echo "FAIL: PowerPoint 4K host-pages checks"; fail=1; fi
else
  echo "FAIL: PowerPoint 4K run did not produce a delta"; fail=1
fi

# Probe import-count comparison (default vs old 256 MB vs 0)
if [ "${#pdel[@]}" -ge 3 ]; then
  if "$PY" - "${pdel[@]}" "$exp_cap" "$RES" <<'PYPR'
import os, sys
pairs = dict(a.split(":") for a in sys.argv[1:4])
exp_cap = int(sys.argv[4]); res = sys.argv[5]
d = {k: int(v) for k, v in pairs.items()}
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
print("  hostMemAllocs deltas: default %d, 256 MB %d, 0 MB %d (expected default cap %d MB)" % (d.get("default", -1), d.get("cap256", -1), d.get("cap0", -1), exp_cap))
chk(d.get("default", -1) > 0, "default probe imported the surfaces at least once")
chk(d.get("cap256", -1) >= 32, "256 MB control re-imports rotating 4K surfaces (delta >= 32, got %d)" % d.get("cap256", -1))
chk(d.get("cap0", -1) >= 60, "0 MB control re-imports every frame (delta >= 60, got %d)" % d.get("cap0", -1))
chk(d.get("default", 10**9) <= 0.6 * d.get("cap256", 1), "default imports <= 0.6x the 256 MB control (%d vs %d)" % (d.get("default", -1), d.get("cap256", -1)))
chk(d.get("default", 10**9) <= 0.5 * d.get("cap0", 1), "default imports <= 0.5x the 0 MB control (%d vs %d)" % (d.get("default", -1), d.get("cap0", -1)))
for name, cap in (("default", exp_cap), ("cap256", 256), ("cap0", 0)):
    p = os.path.join(res, "hostcap-%s.log" % name)
    log = open(p, errors="replace").read() if os.path.exists(p) else ""
    want = "stay cached up to %d MB" % cap
    chk(want in log, "%s probe log shows '%s'" % (name, want))
sys.exit(0 if ok else 1)
PYPR
  then :; else echo "FAIL: host-pages import-count comparison"; fail=1; fi
else
  echo "FAIL: probe runs missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
