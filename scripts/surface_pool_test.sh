#!/bin/bash
# test94: NVMTL large single-sample image pool also places storage-capable / IOSurface-backed private images.
#
# Core Image's RGBA16Float IOSurface intermediates (PowerPoint glow rows, CI textures created through
# -[NVMTLDevice newTextureWithDescriptor:iosurface:plane:]) are storage-forced: nvmtl_surface_image_create makes every
# IOSurface private image writable for both wrappers, so out->storage=1 and nvmtl_limg_pool_bind (pool kind 5) used to
# skip them; their NVK image requirement with tiling padding is 4.25-8 MiB (measured: 2158x151 RGBA16Float asks
# 4,456,448 B = 4.25 MiB), just over the <=4 MiB optimal-image pool, so every wrapper paid a 387 RM allocation
# (Warm 1.1-6.2 ms for the CI shape, ~25 ms for a 3000x2000 layer) instead of a pool placement. Instrumenting the
# 45-slide excerpt (scripts/ci_probe timing) showed ~84 shell wrappers >2 ms costing ~525 ms per 12 s excerpt.
#
# Fix (plugin/nvmtl_vk.c only): nvmtl_limg_pool_bind accepts out->storage; pool_take_vram_sz now applies the same
# 128 MB VRAM-reserve wall guard to kind 5 fresh blocks as to kind 3 (declined log "vk: large image pool declined a
# new ... block under the VRAM reserve"); nvmtl_vc_tick zero-initialises the top[] bucket array (uninitialised stack
# could print a garbage `vc bucket: n=4484510224 ...` line).
#
# Checks:
#  1) installed plugin sha equals staging (or known-good manifest for a test-only job) + codesign + release + markers
#  2) hostmem_probe + mtlprobe regression (scripts/hostmem_test.sh)
#  3) tmp/surface_pool_probe default vs NVMTL_LARGE_IMG_POOL=0: non-uniform pattern round-trip through replaceRegion /
#     getBytes PASS for 3 live 2158x151 RGBA16Float and 2 live 1536x1024 BGRA8 IOSurface wrappers (nonzero pool
#     offsets), RESULT OK both; default log shows "large image pool ON" + "large image pool: N placed images", control
#     shows OFF and none; default mean create <= 1.5 ms and <= 0.5x control; no FAIL/REFUSED/SPILLED/device lost.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
mkdir -p "$RES"

echo "== installed NVMTL plugin sanity =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
inst=$(shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" 2>/dev/null)
kg=$(awk '$2 == "./GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" {print $1; exit}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null)
echo "installed sha256: ${inst:-?}"
echo "staged    sha256: ${stg:-?}"
echo "known-good sha256: ${kg:-?}"
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then echo "PASS: installed plugin matches the staged build"
  else echo "FAIL: installed plugin sha differs from staging ($inst vs $stg)"; fail=1; fi
elif [ -n "$kg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$kg" ]; then echo "PASS: no staged plugin in this test-only job; installed plugin matches the known-good manifest ($inst)"
  else echo "FAIL: no staged plugin and installed sha differs from known-good ($inst vs $kg)"; fail=1; fi
else
  echo "FAIL: cannot verify installed plugin (no staged sha and no known-good manifest)"; fail=1
fi
if codesign --verify --strict "$PL"; then echo "PASS: plugin codesign"; else echo "FAIL: plugin codesign"; fail=1; fi
PSTR=$(strings -a "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null)
for pat in "NVMTL_FLAVOR=release" \
           "vk: large image pool ON (NVMTL_LARGE_IMG_POOL=%s): large single-sample colour targets share VRAM blocks (32..256 MiB)" \
           "vk: large image pool OFF (NVMTL_LARGE_IMG_POOL=0)" \
           "vk: large image pool: %llu placed images (%u MB in a %zu MiB block, %zu blocks total)" \
           "vk: large image pool declined a new %zu MiB block under the VRAM reserve"; do
  case "$PSTR" in *"$pat"*) echo "PASS: plugin marker: $pat";; *) echo "FAIL: plugin marker missing: $pat"; fail=1;; esac
done

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== surface_pool_probe: large-pool storage/IOSurface placement (default vs NVMTL_LARGE_IMG_POOL=0) =="
PROBE="$ROOT/tmp/surface_pool_probe"
if [ ! -x "$PROBE" ] || [ "$ROOT/scripts/surface_pool_probe.m" -nt "$PROBE" ]; then
  if xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
       -o "$PROBE" "$ROOT/scripts/surface_pool_probe.m" > "$RES/surface_pool_probe.build.txt" 2>&1; then
    echo "PASS: surface_pool_probe built"
  else
    echo "FAIL: surface_pool_probe build"; tail -20 "$RES/surface_pool_probe.build.txt" | sed 's/^/  /'; fail=1
  fi
fi
if [ -x "$PROBE" ]; then
  rm -f "$RES/surface_pool_on.log" "$RES/surface_pool_off.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/surface_pool_on.log" \
    "$RUN_TIMEOUT" 90 "$PROBE" > "$RES/surface_pool_on.txt" 2>&1; rcon=$?
  NVMTL_LARGE_IMG_POOL=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/surface_pool_off.log" \
    "$RUN_TIMEOUT" 90 "$PROBE" > "$RES/surface_pool_off.txt" 2>&1; rcoff=$?
  grep -E "pattern |TIMING |PASS |FAIL |RESULT " "$RES/surface_pool_on.txt" | sed 's/^/  on:  /'
  grep -E "pattern |TIMING |PASS |FAIL |RESULT " "$RES/surface_pool_off.txt" | sed 's/^/  off: /'
  if [ "$rcon" != 0 ] || ! grep -q "^RESULT OK" "$RES/surface_pool_on.txt"; then
    echo "FAIL: surface_pool_probe default rc=$rcon"; fail=1
  fi
  if [ "$rcoff" != 0 ] || ! grep -q "^RESULT OK" "$RES/surface_pool_off.txt"; then
    echo "FAIL: surface_pool_probe control rc=$rcoff"; fail=1
  fi
  if grep -q "^FAIL " "$RES/surface_pool_on.txt" "$RES/surface_pool_off.txt"; then
    echo "FAIL: surface_pool_probe reported a FAIL line"; fail=1
  else
    echo "PASS: surface_pool_probe both configs report no FAIL"
  fi
  if [ -f "$RES/surface_pool_on.log" ] && [ -f "$RES/surface_pool_off.log" ]; then
    if grep -q "vk: large image pool ON" "$RES/surface_pool_on.log" &&
       grep -q "vk: large image pool: " "$RES/surface_pool_on.log" &&
       ! grep -q "vk: large image pool OFF" "$RES/surface_pool_on.log"; then
      echo "PASS: default log shows large image pool ON and placed images"
    else
      echo "FAIL: default log lacks large pool ON / placed-images markers"; grep -n "large image pool" "$RES/surface_pool_on.log" | head -5 | sed 's/^/  /'; fail=1
    fi
    if grep -q "vk: large image pool OFF" "$RES/surface_pool_off.log" &&
       ! grep -q "vk: large image pool: " "$RES/surface_pool_off.log" &&
       ! grep -q "vk: large image pool ON" "$RES/surface_pool_off.log"; then
      echo "PASS: NVMTL_LARGE_IMG_POOL=0 control log shows OFF and no placed images"
    else
      echo "FAIL: control log wrong large-pool markers"; grep -n "large image pool" "$RES/surface_pool_off.log" | head -5 | sed 's/^/  /'; fail=1
    fi
  else
    echo "FAIL: missing surface_pool_probe plugin logs"; fail=1
  fi
  if grep -qE "REFUSED VRAM|SPILLED to system memory|device lost|NVRM channel faulted|image create FAILED" "$RES/surface_pool_on.log" "$RES/surface_pool_off.log"; then
    echo "FAIL: VRAM refusal / spill / device loss / image create failure in probe logs"; fail=1
  else
    echo "PASS: no VRAM refusal / spill / device loss / image create failure in probe logs"
  fi
  "$PY" - "$RES/surface_pool_on.txt" "$RES/surface_pool_off.txt" <<'PYCHK'
import re, sys
def timing(p):
    s = open(p, errors="replace").read()
    m = re.search(r"TIMING shape=2158x151_rgba16f n=(\d+) nulls=(\d+) total_ms=([0-9.]+) mean_ms=([0-9.]+) max_ms=([0-9.]+)", s)
    return (int(m.group(1)), int(m.group(2)), float(m.group(4)), float(m.group(5))) if m else None
on, off = timing(sys.argv[1]), timing(sys.argv[2])
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
if not on or not off:
    print("FAIL: missing TIMING lines (on=%s off=%s)" % (on, off)); sys.exit(1)
print("  default mean %.3f ms max %.3f ms | control mean %.3f ms max %.3f ms" % (on[2], on[3], off[2], off[3]))
chk(on[1] == 0 and on[0] == 6, "default created all 6 wrappers")
chk(off[1] == 0 and off[0] == 6, "control created all 6 wrappers")
chk(on[2] <= 1.5, "default mean create <= 1.5 ms (%.3f)" % on[2])
chk(off[2] > 0 and on[2] <= 0.5 * off[2], "default mean <= 0.5x control (%.3f vs %.3f)" % (on[2], off[2]))
sys.exit(0 if ok else 1)
PYCHK
  [ $? = 0 ] || fail=1
else
  echo "FAIL: tmp/surface_pool_probe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
