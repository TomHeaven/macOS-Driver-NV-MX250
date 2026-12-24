#!/bin/bash
# test82: NVMTL tiled image-pool blocks + NVK block-VA image reuse (nvk_image_plane_bind).
#
# The 387 RM charges ~0.5-1 ms per MB for every NV50_MEMORY_VIRTUAL alloc/free and MapMemoryDma. PowerPoint's
# slideshow creates ~30-40 shape targets per slide while several earlier slides' targets are still alive, so the
# NVK VA cache (128 parked ranges) cannot hand a live range out again: in a 25 s slideshow NVK logged 930 VA misses,
# 512 map rebinds and 216 evictions, and every pooled target paid ~4 ms per 5.9 MB on the render thread.
#
# test82 plugin/nvmtl_vk.c: the image pools (kinds 3..5) allocate their blocks through NVK's
# nvmtl_nvk_alloc_tiled_memory_v1: a VRAM VkDeviceMemory whose own VA carries pte_kind 0xfe (GENERIC_16BX2, the kind
# every pooled uncompressed colour image uses), 64 KiB aligned, big non-contiguous pages, zeroed through that VA by
# nvmtl_nvk_zero_memory_v1 outside the pool lock. NVMTL_TILED_POOL=0 restores linear blocks (A/B control); an NVK
# without the exports, a refused allocation or the VRAM wall falls back to the linear block path.
# test82 NVK/nvk-va-cache.patch: nvk_image_plane_bind places an image bound to a non-dedicated memory whose VA already
# has the image's block-linear pte kind at its 64 KiB-aligned offset inside that VA, with no VA of its own (no RM
# alloc / MapMemoryDma / free per image); all other images keep the per-image VA path.
#
# Checks:
#  1) installed plugin sha equals staged + codesign + tiled-pool markers; installed NVK sha equals staged + exports
#     nvmtl_nvk_alloc_tiled_memory_v1 / nvmtl_nvk_zero_memory_v1
#  2) scripts/tiled_pool_probe.c against the installed NVK: tiled block alloc, zero fill and nvmtl_nvk_zero_memory_v1
#     on a dirtied block, non-uniform per-pixel pattern roundtrip for two images at offsets 0 / 6 MiB, s=8 bind, and
#     create+bind time with the previous images alive: tiled <= 0.25 ms and <= 0.10x linear
#  3) msaa_texbench default vs NVMTL_TILED_POOL=0: pixel checks and non-uniform tiled pattern PASS; live churn
#     (5 generations of 5 s=1 targets, every generation held alive) default median <= 3 ms/gen and <= 0.20x control;
#     log markers match each config
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
NVK_LIB=/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib
fail=0
mkdir -p "$RES"

echo "== installed NVMTL plugin (tiled pools) =="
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
for pat in "vk: image pool blocks are allocated as tiled VA (pte_kind 0xfe, 64 KiB; NVMTL_TILED_POOL=%s): pooled images reuse the block VA instead of a per-image RM VA alloc/map" \
           "vk: image pool blocks stay linear (NVMTL_TILED_POOL=0): pooled images keep their own NV50_MEMORY_VIRTUAL VA" \
           "vk: tiled pool block %llu: %zu MiB, memory type %u, VA pte kind 0xfe, allocated in %.2f ms" \
           "NVK fill through the tiled VA" "NVMTL_TILED_POOL"; do
  if grep -F -q -- "$pat" "$STR"; then echo "PASS: plugin carries marker: $pat"; else echo "FAIL: plugin marker missing: $pat"; fail=1; fi
done
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then echo "PASS: release build markers"; else echo "FAIL: release markers"; fail=1; fi

echo "== installed NVK (tiled-block allocator + VA reuse) =="
if [ -f "$NVK_LIB" ]; then
  if [ -f "$ROOT/auto/staging/nvmtl/libvulkan_nouveau.dylib" ]; then
    nstg=$(shasum -a 256 "$ROOT/auto/staging/nvmtl/libvulkan_nouveau.dylib" | awk '{print $1}')
    ninst=$(shasum -a 256 "$NVK_LIB" | awk '{print $1}')
    if [ "$nstg" = "$ninst" ]; then echo "PASS: installed NVK matches the staged build"; else echo "FAIL: installed NVK sha differs from staging ($ninst vs $nstg)"; fail=1; fi
  else
    echo "FAIL: no staged NVK in this job"; fail=1
  fi
  if codesign --verify --strict "$NVK_LIB" 2>/dev/null; then echo "PASS: NVK codesign"; else echo "FAIL: NVK codesign"; fail=1; fi
  NMSO=$(nm -gU "$NVK_LIB" 2>/dev/null)
  for sym in _nvmtl_nvk_alloc_tiled_memory_v1 _nvmtl_nvk_zero_memory_v1; do
    if printf '%s\n' "$NMSO" | grep -q " $sym\$"; then echo "PASS: NVK exports $sym"; else echo "FAIL: NVK export missing: $sym"; fail=1; fi
  done
else
  echo "FAIL: $NVK_LIB missing"; fail=1
fi

echo "== tiled block probe (installed NVK: alloc/zero/pattern/s=8/timing) =="
if xcrun clang -arch x86_64 -O2 -I "$ROOT/src/mesa-git/include" -o "$ROOT/tmp/tiled_pool_probe" "$ROOT/scripts/tiled_pool_probe.c" > "$RES/tiled_probe_build.txt" 2>&1; then
  VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json \
    NVMTL_PROCESS_ENV=1 "$RUN_TIMEOUT" 120 "$ROOT/tmp/tiled_pool_probe" > "$RES/tiled-probe.txt" 2>&1
  rtp=$?
  grep -aE "tiled block|buffer bind|zero |image [01]|s=8 image|timing|RESULT" "$RES/tiled-probe.txt" | sed 's/^/  /'
  if [ "$rtp" != 0 ]; then echo "FAIL: tiled_pool_probe rc=$rtp"; fail=1; fi
  if "$PY" - "$RES/tiled-probe.txt" <<'PYTP'
import re, sys
t = open(sys.argv[1], errors="replace").read()
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
chk("tiled block 16 MiB: result 0" in t, "tiled 16 MiB block allocated through nvmtl_nvk_alloc_tiled_memory_v1")
chk("zero fill check: PASS" in t, "zero flag clears the tiled block (read through a bound buffer)")
chk("zero export check (nvmtl_nvk_zero_memory_v1 clears a dirty block): PASS" in t, "nvmtl_nvk_zero_memory_v1 clears a dirtied block")
chk("image 0 pattern roundtrip: PASS" in t and "image 1 pattern roundtrip: PASS" in t, "non-uniform pattern roundtrip PASS at offsets 0 and 6 MiB of one tiled block")
chk("s=8 image bind on tiled block2: 0" in t, "s=8 MSAA image binds into a tiled block")
chk("RESULT OK" in t, "probe prints RESULT OK")
m = re.search(r"timing 2131x695 create\+bind\(\+destroy prev\): tiled ([0-9.]+) ms/iter, linear ([0-9.]+) ms/iter", t)
chk(m is not None, "probe timing line present")
if m:
    tt, tl = float(m.group(1)), float(m.group(2))
    chk(tt <= 0.25, "tiled create+bind avg <= 0.25 ms/iter (%.3f ms)" % tt)
    chk(tl > 0 and tt <= 0.10 * tl, "tiled create+bind <= 0.10x linear block with previous images alive (%.3f vs %.3f ms/iter)" % (tt, tl))
sys.exit(0 if ok else 1)
PYTP
  then :; else fail=1; fi
else
  echo "FAIL: tiled_pool_probe build"; head -10 "$RES/tiled_probe_build.txt" | sed 's/^/  /'; fail=1
fi

echo "== msaa_texbench: tiled pool default vs NVMTL_TILED_POOL=0 (live churn + tiled pattern) =="
if xcrun clang -arch x86_64 -fobjc-arc -O2 -framework Foundation -framework Metal \
     -o "$ROOT/tmp/msaa_texbench" "$ROOT/scripts/msaa_texbench.m" > "$RES/msaa_build.txt" 2>&1; then
  codesign -s - -f "$ROOT/tmp/msaa_texbench" >/dev/null 2>&1 || true
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/tiled-msaa-default.log" "$RUN_TIMEOUT" 180 "$ROOT/tmp/msaa_texbench" > "$RES/tiled-msaa-default.txt" 2>&1
  rmd=$?
  NVMTL_TILED_POOL=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/tiled-msaa-linearpool.log" "$RUN_TIMEOUT" 180 "$ROOT/tmp/msaa_texbench" > "$RES/tiled-msaa-linearpool.txt" 2>&1
  rmc=$?
  grep -aE "^msaa pool pixel|^large pool pixel|^live churn|^tiled pool pattern|^RESULT" "$RES/tiled-msaa-default.txt" | sed 's/^/  default: /'
  grep -aE "^msaa pool pixel|^large pool pixel|^live churn|^tiled pool pattern|^RESULT" "$RES/tiled-msaa-linearpool.txt" | sed 's/^/  linear:  /'
  if [ "$rmd" != 0 ] || [ "$rmc" != 0 ]; then echo "FAIL: msaa_texbench rc=$rmd/$rmc"; fail=1; fi
  if "$PY" - "$RES" <<'PYMS'
import os, re, sys
res = sys.argv[1]
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
def read(n):
    try: return open(os.path.join(res, n), errors="replace").read()
    except OSError: return ""
txt = read("tiled-msaa-default.txt"); log = read("tiled-msaa-default.log")
ctxt = read("tiled-msaa-linearpool.txt"); clog = read("tiled-msaa-linearpool.log")
for name, t in (("default", txt), ("linearpool", ctxt)):
    chk("RESULT OK" in t, "%s: RESULT OK" % name)
    chk("msaa pool pixel" in t and "PASS" in t and "FAIL" not in t, "%s: pooled multisample clear+resolve pixels PASS" % name)
    chk("large pool pixel" in t and "PASS" in t, "%s: pooled large single-sample clear+readback pixels PASS" % name)
    chk("tiled pool pattern" in t and "PASS" in t and "bad1=0 bad2=0" in t, "%s: non-uniform tiled pool pattern PASS" % name)
def live(t):
    m = re.search(r"live churn (\d+) generations \((\d+) s=1 targets per generation, every generation held alive\): steady median ([0-9.]+) ms/gen, max ([0-9.]+) ms/gen, nulls=(\d+)", t)
    return (int(m.group(1)), int(m.group(2)), float(m.group(3)), float(m.group(4)), int(m.group(5))) if m else None
la, lc = live(txt), live(ctxt)
chk(la is not None and lc is not None, "live churn lines parsed in both runs")
if la and lc:
    chk(la[4] == 0 and lc[4] == 0, "live churn no null textures (default %d, control %d)" % (la[4], lc[4]))
    print("  live churn median: default %.2f ms/gen | linear-pool control %.2f ms/gen" % (la[2], lc[2]))
    chk(la[2] <= 3.0, "live churn default median <= 3 ms/gen (%.2f ms)" % la[2])
    chk(lc[2] > 0 and la[2] <= 0.20 * lc[2], "live churn default <= 0.20x linear-pool control (%.2f vs %.2f ms/gen)" % (la[2], lc[2]))
    chk(lc[2] >= 2.0, "linear-pool control pays the per-image VA allocations the tiled pool removes (%.2f ms/gen >= 2)" % lc[2])
chk("vk: image pool blocks are allocated as tiled VA" in log, "default log shows tiled pool blocks")
chk("vk: tiled pool block " in log, "default log shows a tile-allocated pool block")
chk("(NVK fill through the tiled VA)" in log, "default log shows pool blocks cleared through their VA")
chk("image pool blocks stay linear" not in log, "default log has no linear-block fallback")
chk("vk: image pool blocks stay linear (NVMTL_TILED_POOL=0)" in clog, "control log shows linear pool blocks (NVMTL_TILED_POOL=0)")
chk("vk: tiled pool block " not in clog, "control log has no tiled pool block")
chk("(GPU fill)" in clog, "control log clears its linear blocks with the buffer fill")
errs = lambda s: len(re.findall(r"FAILED|REFUSED|DEVICE_LOST|UNDERSIZED", s))
chk(errs(txt + "\n" + log) == 0 and errs(ctxt + "\n" + clog) == 0, "no plugin errors in either run (default %d, control %d)" % (errs(txt + log), errs(ctxt + clog)))
sys.exit(0 if ok else 1)
PYMS
  then :; else fail=1; fi
else
  echo "FAIL: msaa_texbench build"; head -10 "$RES/msaa_build.txt" | sed 's/^/  /'; fail=1
fi

echo "RESULT $([ "$fail" = 0 ] && echo OK || echo FAIL)"
exit "$fail"
