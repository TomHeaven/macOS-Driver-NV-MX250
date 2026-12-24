#!/bin/bash
# test72: NVMTL large single-sample image pool (NVMTL_LARGE_IMG_POOL, default ON) -> PowerPoint slide-switch resolve
# targets stop paying a 387 RM VkDeviceMemory alloc/free per texture (on top of the test70 multisample pool and the
# test71 NVK VA cache).
#
# test70 installed the NVMTL multisample image pool (NVMTL_MS_POOL, default ON): a slide switch's ~50 repeated 8-sample
# render targets go into shared VRAM blocks instead of one VkDeviceMemory each. Measured with tmp/pages_timing_probe
# (dealloc swizzle removed) on the test70 plugin: create+free still dominated by NVK's per-image RM VA range
# (nvkmd_nvrm_alloc_va -> NV50_MEMORY_VIRTUAL ~0.24 ms/MB on alloc AND on nvkmd_nvrm_va_free; MapMemoryDma on bind):
# 3000x1689 8-sample create ~90-120 ms, 2131x695 ~14-24 ms, repeated ~50 times per slide; dwell median 1450 ms
# (switch 1200 ms) vs 2405 ms control (NVMTL_MS_POOL=0).
#
# NVK patch nvk/nvk-va-cache.patch (scripts/build_legacy_nvk.sh NVK_EXTRA_PATCHES): freed NV50_MEMORY_VIRTUAL ranges are
# parked in a 128-entry / 2 GiB cache keyed by (device, flags, pte kind, size, alignment); an alloc of the same key
# reuses the RM range, and a bind with the identical (memory, offsets, range, map flags) skips MapMemoryDma. Ranges are
# unmapped and parked when their memory is freed, and dropped when their device is destroyed. NVK_VA_CACHE=0 restores
# an RM alloc/free per VA (A/B control). Markers: "nvk: va cache ON"/"nvk: va cache OFF" (stderr).
#
# test72 plugin: PowerPoint's slideshow also resolves every 8-sample target into its own single-sample shared-storage
# texture (t70_timing: 345 s=1 creates / 13 s, 1073 MB, ~126 MB per slide switch). NVK's VA cache removes only the VA
# half; each one still allocates/frees its own VkDeviceMemory through the RM (~0.25 ms/MB). nvmtl_limg_pool_bind()
# (pool kind 5, same 32..256 MiB blocks) places plain 2D single-layer single-mip private colour images >= 4 MiB at an
# offset in a shared block, so create/free costs no RM allocation. NVMTL_LARGE_IMG_POOL=0 is the A/B control.
# Markers: "vk: large image pool ON"/"vk: large image pool OFF"/"vk: large image pool: N placed images".
#
# test81 plugin: the pools also place small targets (>= 64 KiB) in 8 MiB blocks (a slide switch creates dozens of small
# s=1 Managed resolve + s=8 MSAA targets per slide), pool_take_vram_sz picks the best-fit (smallest) block, and empty
# pool blocks stay parked across slides under a per-kind byte cap (large 256 MB, multisample 192 MB, optimal 64 MB)
# for up to 30 s idle instead of being freed past two per kind (NVMTL_POOL_RETAIN=0 restores the old keep-2 policy).
# Markers: "vk: image pools also place small targets (from 64 KiB in 8 MiB blocks)",
# "vk: empty pool blocks stay parked up to their kind's cap". Probe: msaa_texbench "small churn" line.
#
# test82 (plugin + NVK): the image pool blocks (kinds 3..5) are allocated as tiled VA (pte_kind 0xfe, 64 KiB) through
# NVK's nvmtl_nvk_alloc_tiled_memory_v1 / nvmtl_nvk_zero_memory_v1, and NVK places an image at its 64 KiB-aligned
# offset inside that VA (nvk_image_plane_bind) instead of allocating, mapping and freeing an NV50_MEMORY_VIRTUAL range
# per image (measured 4.0 ms vs 0.001 ms per 2131x695 create while the previous images are alive). NVMTL_TILED_POOL=0
# restores linear blocks (A/B control). Markers: "vk: image pool blocks are allocated as tiled VA",
# "vk: image pool blocks stay linear (NVMTL_TILED_POOL=0)", "vk: tiled pool block %llu", "NVK fill through the tiled VA".
# The cache-off, large-pool-off and pool-off controls keep NVMTL_TILED_POOL=0 where they compare against the old
# per-image VA path; msaa_texbench also reports "live churn" and "tiled pool pattern".
# Checks:
#  1) installed plugin sha equals staged + codesign + release/multisample-pool/large-image-pool markers; installed NVK
#     codesign + VA cache markers
#  2) hostmem_probe + mtlprobe regression; host unit tests
#  3) tmp/msaa_texbench in four configs: default (both pools + VA cache), NVK_VA_CACHE=0 (cache-off control),
#     NVMTL_LARGE_IMG_POOL=0 (large-pool-off control), and NVMTL_MS_POOL=0 NVMTL_LARGE_IMG_POOL=0 NVK_VA_CACHE=0
#     (pool-off control): msaa + large-pool pixel PASS all four; reused creates fast vs pool-off; repeated same-size
#     create/free loops: s=8 <= 0.35x cache-off, s=1 <= 0.35x large-pool-off and fast; slide churn default vs controls;
#     log markers match each config
#  4) PowerPoint full-screen slide-switch latency (pages_probe.py, automatic advTm timings, marker colour capture)
#     default vs NVK_VA_CACHE=0 when the console is unlocked: dwell median <= 1000 ms and <= 0.6x control;
#     TCC_SKIP(3) / LOCKED_SKIP(4) tolerated
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
NVK_LIB=/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib
fail=0
mkdir -p "$RES"

echo "== installed NVMTL plugin =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
inst=$(shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" 2>/dev/null)
echo "installed sha256: ${inst:-?}"
echo "staged    sha256: ${stg:-?}"
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then echo "PASS: installed plugin matches the staged build"; else echo "FAIL: installed plugin sha differs from staging"; fail=1; fi
else
  echo "SKIP: no staged plugin in this job (plugin unchanged; installed sha ${inst:-?})"
fi
if codesign --verify --strict "$PL"; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi
STR="$RES/plugin-strings.txt"; strings -a "$PL/Contents/MacOS/NVMTLDriver" > "$STR" || true
for pat in "vk: multisample image pool ON (NVMTL_MS_POOL=%s): large multisample targets share VRAM blocks (32..256 MiB)" \
           "vk: multisample image pool OFF (NVMTL_MS_POOL=0): every multisample target allocates its own VRAM" \
           "vk: multisample image pool: %llu placed images (%u MB in a %zu MiB block, %zu blocks total)" \
           "vk: large image pool ON (NVMTL_LARGE_IMG_POOL=%s): large single-sample colour targets share VRAM blocks (32..256 MiB)" \
           "vk: large image pool OFF (NVMTL_LARGE_IMG_POOL=0): every single-sample target allocates its own VRAM" \
           "vk: large image pool: %llu placed images (%u MB in a %zu MiB block, %zu blocks total)" \
           "vk: image pools also place small targets (from %u KiB in 8 MiB blocks)" \
           "vk: empty pool blocks stay parked up to their kind's cap (%u MB large images, %u MB multisample, %u MB optimal images; %llu s idle then freed; NVMTL_POOL_RETAIN=0 keeps only %d per kind)" \
           "vk: empty pool blocks are freed beyond %d per kind (NVMTL_POOL_RETAIN=0)" \
           "vk: image pool blocks are allocated as tiled VA (pte_kind 0xfe, 64 KiB; NVMTL_TILED_POOL=%s): pooled images reuse the block VA instead of a per-image RM VA alloc/map" \
           "vk: image pool blocks stay linear (NVMTL_TILED_POOL=0): pooled images keep their own NV50_MEMORY_VIRTUAL VA" \
           "vk: image pool blocks stay linear (the NVK in use has no tiled-block allocator; NVMTL_TILED_POOL=%s)" \
           "vk: tiled pool block %llu: %zu MiB, memory type %u, VA pte kind 0xfe, allocated in %.2f ms" \
           "NVK fill through the tiled VA" "NVMTL_TILED_POOL" \
           "NVMTL_POOL_RETAIN" "NVMTL_POOL_IDLE_S" \
           "NVMTL_MS_POOL" "NVMTL_LARGE_IMG_POOL" "Microsoft PowerPoint"; do
  if grep -F -q -- "$pat" "$STR"; then echo "PASS: plugin carries marker: $pat"; else echo "FAIL: plugin marker missing: $pat"; fail=1; fi
done
if grep -q "NVMTL_FLAVOR=release" "$STR" && ! grep -q "nvmtl-passtime-request" "$STR"; then echo "PASS: release build markers"; else echo "FAIL: release markers"; fail=1; fi

echo "== installed NVK VA cache =="
if [ -f "$NVK_LIB" ]; then
  shasum -a 256 "$NVK_LIB" || fail=1
  if [ -f "$ROOT/auto/staging/nvmtl/libvulkan_nouveau.dylib" ]; then
    nstg=$(shasum -a 256 "$ROOT/auto/staging/nvmtl/libvulkan_nouveau.dylib" | awk '{print $1}')
    ninst=$(shasum -a 256 "$NVK_LIB" | awk '{print $1}')
    if [ "$nstg" = "$ninst" ]; then echo "PASS: installed NVK matches the staged build"; else echo "FAIL: installed NVK sha differs from staging ($ninst vs $nstg)"; fail=1; fi
  fi
  if codesign --verify --strict "$NVK_LIB" 2>/dev/null; then echo "PASS: NVK codesign"; else echo "FAIL: NVK codesign"; fail=1; fi
  NVK_STR="$RES/nvk-strings.txt"; strings -a "$NVK_LIB" > "$NVK_STR" || true
  for pat in "nvk: va cache ON (%u VA ranges, %llu MB of VA kept parked)" "nvk: va cache OFF (NVK_VA_CACHE=0)" "NVK_VA_CACHE" "no NVAccel, NVRM or NVRMLegacy service"; do
    if grep -F -q -- "$pat" "$NVK_STR"; then echo "PASS: NVK carries marker: $pat"; else echo "FAIL: NVK marker missing: $pat"; fail=1; fi
  done
  NMSO=$(nm -gU "$NVK_LIB" 2>/dev/null)
  for sym in _nvmtl_nvk_alloc_tiled_memory_v1 _nvmtl_nvk_zero_memory_v1; do
    if printf '%s\n' "$NMSO" | grep -q " $sym\$"; then echo "PASS: NVK exports $sym"; else echo "FAIL: NVK export missing: $sym"; fail=1; fi
  done
else
  echo "FAIL: $NVK_LIB missing"; fail=1
fi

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

echo "== NVK VA cache direct test (Vulkan loader + installed NVK, default vs NVK_VA_CACHE=0) =="
if xcrun clang -arch x86_64 -O2 -I "$ROOT/src/mesa-git/include" -o "$ROOT/tmp/vk_va_cache_test" "$ROOT/scripts/vk_va_cache_test.c" > "$RES/vk_va_build.txt" 2>&1; then
  VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/vk_va_cache_test" 8 5 > "$RES/vk_va-default.txt" 2>&1
  rvd=$?
  NVK_VA_CACHE=0 VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json \
    "$RUN_TIMEOUT" 120 "$ROOT/tmp/vk_va_cache_test" 8 5 > "$RES/vk_va-cacheoff.txt" 2>&1
  rvc=$?
  grep -E "^device:|^block:|^loop |^pixel |^RESULT" "$RES/vk_va-default.txt" | sed 's/^/  default: /'
  grep -E "^loop |^pixel |^RESULT" "$RES/vk_va-cacheoff.txt" | sed 's/^/  cacheoff:/'
  if [ "$rvd" != 0 ] || [ "$rvc" != 0 ]; then echo "FAIL: vk_va_cache_test rc=$rvd/$rvc"; fail=1; fi
  if "$PY" - "$RES" <<'PY2'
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
da, dc = read("vk_va-default.txt"), read("vk_va-cacheoff.txt")
chk("RESULT OK" in da and "RESULT OK" in dc, "both Vulkan VA cache runs print RESULT OK")
chk(da.count("pixel check") == 2 and "FAIL" not in da and "PASS" in da, "default pixel checks PASS at both bind offsets")
chk(dc.count("pixel check") == 2 and "FAIL" not in dc and "PASS" in dc, "cache-off pixel checks PASS at both bind offsets")
def loops(txt):
    out = {}
    for m in re.finditer(r"loop (\d+x\d+) s=(\d+): \d+ iters, create ([0-9.]+) ms, free ([0-9.]+) ms, avg ([0-9.]+) ms/iter, bad=(\d+)", txt):
        out[(m.group(1), int(m.group(2)))] = (float(m.group(5)), int(m.group(6)))
    return out
la, lc = loops(da), loops(dc)
keys = (("2131x695", 8), ("3000x1689", 8), ("2131x695", 1))
chk(all(k in la and k in lc for k in keys), "loop lines parsed in both Vulkan runs")
for k in keys:
    if k in la and k in lc:
        a, bada = la[k]; c, badc = lc[k]
        chk(bada == 0 and badc == 0, "vk loop %s s=%d: no create/bind failures (default %d, control %d)" % (k[0], k[1], bada, badc))
        chk(a <= 0.25 * c if c > 0 else a <= 10.0, "vk loop %s s=%d: VA cache avg <= 0.25x control (%.2f vs %.2f ms/iter)" % (k[0], k[1], a, c))
chk("nvk: va cache ON" in da, "default Vulkan run shows the VA cache ON")
chk("nvk: va cache OFF" in dc, "control Vulkan run shows the VA cache OFF")
sys.exit(0 if ok else 1)
PY2
  then :; else fail=1; fi
else
  echo "FAIL: vk_va_cache_test build"; head -10 "$RES/vk_va_build.txt" | sed 's/^/  /'; fail=1
fi

echo "== NVK VA multi-bind regression (sparse buffer: 3 regions on one VA; default vs NVK_VA_CACHE=0) =="
if xcrun clang -arch x86_64 -O2 -I "$ROOT/src/mesa-git/include" -o "$ROOT/tmp/vk_va_multibind_test" "$ROOT/scripts/vk_va_multibind_test.c" > "$RES/vk_multibind_build.txt" 2>&1; then
  VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json \
    "$RUN_TIMEOUT" 60 "$ROOT/tmp/vk_va_multibind_test" > "$RES/vk_multibind-default.txt" 2>&1
  rmd=$?
  NVK_VA_CACHE=0 VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json \
    "$RUN_TIMEOUT" 60 "$ROOT/tmp/vk_va_multibind_test" > "$RES/vk_multibind-cacheoff.txt" 2>&1
  rmc=$?
  grep -E "^device:|^sparse buffer:|^sparse multi-bind|^RESULT" "$RES/vk_multibind-default.txt" | sed 's/^/  default: /'
  grep -E "^sparse multi-bind|^RESULT" "$RES/vk_multibind-cacheoff.txt" | sed 's/^/  cacheoff:/'
  if [ "$rmd" != 0 ] || [ "$rmc" != 0 ]; then echo "FAIL: vk_va_multibind_test rc=$rmd/$rmc"; fail=1; fi
  if "$PY" - "$RES" <<'PYMB'
import os, sys
res = sys.argv[1]
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
def read(n):
    try: return open(os.path.join(res, n), errors="replace").read()
    except OSError: return ""
da, dc = read("vk_multibind-default.txt"), read("vk_multibind-cacheoff.txt")
chk("RESULT OK" in da, "default: 3 sparse regions on one VA copy back correctly (no earlier region unmapped)")
chk("RESULT OK" in dc, "cache-off: 3 sparse regions on one VA copy back correctly")
chk("region0 bad=0 region1 bad=0 region2 bad=0" in da and "region0 bad=0 region1 bad=0 region2 bad=0" in dc, "all three regions verified in both runs")
chk(da.count("channel FAULTED") == 0 and dc.count("channel FAULTED") == 0, "no channel fault in either run")
chk("nvk: va cache ON" in da, "default run shows the VA cache ON")
chk("nvk: va cache OFF" in dc, "control run shows the VA cache OFF")
sys.exit(0 if ok else 1)
PYMB
  then :; else fail=1; fi
else
  echo "FAIL: vk_va_multibind_test build"; head -10 "$RES/vk_multibind_build.txt" | sed 's/^/  /'; fail=1
fi

MARK="$ROOT/auto/state/va_cache_inflight"
SKIP_REST=0
if [ -f "$MARK" ]; then
  echo "FAIL: the previous VA cache probe did not finish (GPU hang or panic); skipping PowerPoint tests to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_REST=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi

echo "== msaa_texbench: pools + VA cache create/free loops (default vs cache-off vs large-pool-off vs pool-off) =="
if [ "$SKIP_REST" = 0 ]; then
  xcrun clang -arch x86_64 -fobjc-arc -O2 -framework Foundation -framework Metal \
    -o "$ROOT/tmp/msaa_texbench" "$ROOT/scripts/msaa_texbench.m" > "$RES/msaa_build.txt" 2>&1 || { echo "FAIL: msaa_texbench build"; cat "$RES/msaa_build.txt" | head -10 | sed 's/^/  /'; fail=1; SKIP_REST=1; }
  codesign -s - -f "$ROOT/tmp/msaa_texbench" >/dev/null 2>&1 || true
fi
if [ "$SKIP_REST" = 0 ]; then
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/msaa-default.log" "$RUN_TIMEOUT" 180 "$ROOT/tmp/msaa_texbench" > "$RES/msaa-default.txt" 2>&1 || { echo "FAIL: msaa_texbench default rc=$?"; fail=1; }
  NVK_VA_CACHE=0 NVMTL_TILED_POOL=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/msaa-cacheoff.log" "$RUN_TIMEOUT" 180 "$ROOT/tmp/msaa_texbench" > "$RES/msaa-cacheoff.txt" 2>&1 || { echo "FAIL: msaa_texbench cacheoff rc=$?"; fail=1; }
  NVMTL_LARGE_IMG_POOL=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/msaa-limgoff.log" "$RUN_TIMEOUT" 180 "$ROOT/tmp/msaa_texbench" > "$RES/msaa-limgoff.txt" 2>&1 || { echo "FAIL: msaa_texbench limgoff rc=$?"; fail=1; }
  NVMTL_MS_POOL=0 NVMTL_LARGE_IMG_POOL=0 NVK_VA_CACHE=0 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/msaa-off.log" "$RUN_TIMEOUT" 180 "$ROOT/tmp/msaa_texbench" > "$RES/msaa-off.txt" 2>&1 || { echo "FAIL: msaa_texbench off rc=$?"; fail=1; }
  grep -E "^msaa |^loop |^slide churn |^small churn " "$RES/msaa-default.txt" | sed 's/^/  default: /'
  grep -E "^msaa |^loop |^slide churn |^small churn " "$RES/msaa-cacheoff.txt" | sed 's/^/  cacheoff:/'
  grep -E "^msaa |^loop |^slide churn |^small churn " "$RES/msaa-limgoff.txt" | sed 's/^/  limgoff:/'
  grep -E "^msaa |^loop |^slide churn |^small churn " "$RES/msaa-off.txt" | sed 's/^/  off:     /'
  if "$PY" - "$RES" <<'PY'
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
runs = {
    "default": (read("msaa-default.txt"), read("msaa-default.log")),
    "cacheoff": (read("msaa-cacheoff.txt"), read("msaa-cacheoff.log")),
    "limgoff": (read("msaa-limgoff.txt"), read("msaa-limgoff.log")),
    "off": (read("msaa-off.txt"), read("msaa-off.log")),
}
for k, (t, l) in runs.items():
    chk("RESULT OK" in t, "%s: RESULT OK" % k)
    chk("msaa pool pixel" in t and "PASS" in t, "%s: pooled multisample clear+resolve pixels PASS" % k)
    chk("large pool pixel" in t and "PASS" in t, "%s: pooled large single-sample clear+readback pixels PASS" % k)
def times(txt):
    out = {}
    for m in re.finditer(r"msaa (\d+x\d+): first create ([0-9.]+) ms free ([0-9.]+) ms; second create ([0-9.]+) ms free ([0-9.]+) ms", txt):
        out[m.group(1)] = tuple(float(m.group(k)) for k in (2,3,4,5))
    return out
def loops(txt):
    out = {}
    for m in re.finditer(r"loop (\d+x\d+) s=(\d+): \d+ iters, create ([0-9.]+) ms, free ([0-9.]+) ms, avg ([0-9.]+) ms/iter", txt):
        out[(m.group(1), int(m.group(2)))] = (float(m.group(3)), float(m.group(4)), float(m.group(5)))
    return out
def churn(txt):
    m = re.search(r"slide churn (\d+) slides \((\d+) s=8 \+ (\d+) s=1 targets per slide\): first ([0-9.]+) ms, steady avg ([0-9.]+) ms/slide(?:, steady median ([0-9.]+) ms/slide)?(?:, steady max ([0-9.]+) ms/slide)?, nulls=(\d+)", txt)
    if not m: return None
    avg = float(m.group(5)); med = float(m.group(6)) if m.group(6) else avg; mx = float(m.group(7)) if m.group(7) else avg
    return (int(m.group(1)), float(m.group(4)), avg, med, mx, int(m.group(8)))
def smallchurn(txt):
    m = re.search(r"small churn (\d+) slides \((\d+) small pairs \+ (\d+) mid s=1 targets per slide\): first ([0-9.]+) ms, steady avg ([0-9.]+) ms/slide(?:, steady median ([0-9.]+) ms/slide)?(?:, steady max ([0-9.]+) ms/slide)?, nulls=(\d+)", txt)
    if not m: return None
    avg = float(m.group(5)); med = float(m.group(6)) if m.group(6) else avg; mx = float(m.group(7)) if m.group(7) else avg
    return (int(m.group(1)), float(m.group(4)), avg, med, mx, int(m.group(8)))
ta, tc, to = times(runs["default"][0]), times(runs["cacheoff"][0]), times(runs["off"][0])
la, lc, lg = loops(runs["default"][0]), loops(runs["cacheoff"][0]), loops(runs["limgoff"][0])
chk(all(k in ta and k in tc and k in to for k in ("2131x695", "3000x1689")), "timing lines parsed in default, cache-off and pool-off runs")
if all(k in ta and k in tc and k in to for k in ("2131x695", "3000x1689")):
    print("  default default : 2131x695 second create %.1f free %.1f | 3000x1689 second create %.1f free %.1f" % (ta["2131x695"][2], ta["2131x695"][3], ta["3000x1689"][2], ta["3000x1689"][3]))
    print("  cacheoff        : 2131x695 second create %.1f free %.1f | 3000x1689 second create %.1f free %.1f" % (tc["2131x695"][2], tc["2131x695"][3], tc["3000x1689"][2], tc["3000x1689"][3]))
    print("  pool-off+cacheoff: 2131x695 second create %.1f free %.1f | 3000x1689 second create %.1f free %.1f" % (to["2131x695"][2], to["2131x695"][3], to["3000x1689"][2], to["3000x1689"][3]))
    a_s, a_b, o_s, o_b = ta["2131x695"][2], ta["3000x1689"][2], to["2131x695"][2], to["3000x1689"][2]
    chk(a_s <= 8.0 and (o_s <= 0 or a_s <= 0.30 * o_s), "default reused 2131x695 create is fast and <= 0.30x pool-off control (%.2f ms vs %.2f ms)" % (a_s, o_s))
    chk(a_b <= 15.0 and (o_b <= 0 or a_b <= 0.30 * o_b), "default reused 3000x1689 create is fast and <= 0.30x pool-off control (%.2f ms vs %.2f ms)" % (a_b, o_b))
    chk(ta["2131x695"][3] <= 10.0 and ta["3000x1689"][3] <= 20.0, "default reused frees are fast (%.2f / %.2f ms)" % (ta["2131x695"][3], ta["3000x1689"][3]))
keys = (("2131x695", 8), ("3000x1689", 8))
chk(all(k in la and k in lc for k in keys), "s=8 loop lines parsed in default and cache-off runs")
for k, lim in ((("2131x695", 8), 15.0), (("3000x1689", 8), 30.0)):
    if k in la and k in lc:
        da, dc = la[k][2], lc[k][2]
        lw, lh = (int(v) for v in k[0].split("x"))
        chk(da <= lim and (dc <= 0 or da <= 0.35 * dc), "VA cache loop %dx%d s=%d avg fast and <= 0.35x cache-off (%.2f vs %.2f ms/iter)" % (lw, lh, k[1], da, dc))
    else:
        chk(False, "VA cache loop %s s=%d lines present" % k)
key1 = (("2131x695", 1), ("3000x1689", 1))
chk(all(k in la and k in lg for k in key1), "s=1 loop lines parsed in default and large-pool-off runs")
for k, lim in ((("2131x695", 1), 1.0), (("3000x1689", 1), 2.0)):
    if k in la and k in lg:
        da, dg = la[k][2], lg[k][2]
        lw, lh = (int(v) for v in k[0].split("x"))
        chk(da <= lim and (dg <= 0 or da <= 0.35 * dg), "large image pool loop %dx%d s=%d avg fast and <= 0.35x large-pool-off (%.2f vs %.2f ms/iter)" % (lw, lh, k[1], da, dg))
    else:
        chk(False, "large image pool loop %s s=1 lines present" % k)
ca, cc, cg, co = churn(runs["default"][0]), churn(runs["cacheoff"][0]), churn(runs["limgoff"][0]), churn(runs["off"][0])
chk(all(c and c[5] == 0 for c in (ca, cc, cg, co)), "slide churn lines parsed with no null textures in all four runs")
if ca and cc and cg and co:
    # Median of the steady slides: one background stall can skew the 5-slide average (test73: avg 20.74 ms while the
    # floor stayed ~3 ms; a local rerun gave 2.99/2.99/3.67 ms), the median ignores a single slow slide. The absolute
    # bound is loose because post-boot Spotlight/mediaanalysisd/apfsd CPU contention inflates wall time (loaded local
    # runs: median 8.6-39 ms vs 3 ms idle); the pool/VA-cache regression signal is the ratio to the controls (an
    # MS-pool or VA-cache regression costs ~150-600 ms/slide, and the pool-off control is measured in the same window).
    ma, mc, mg, mo = ca[3], cc[3], cg[3], co[3]
    print("  slide churn steady median: default %.2f ms (avg %.2f, max %.2f) | cacheoff %.2f | limgoff %.2f | off %.2f" % (ma, ca[2], ca[4], mc, mg, mo))
    chk(ma <= 60.0, "slide churn default steady median <= 60 ms/slide (%.2f ms, avg %.2f)" % (ma, ca[2]))
    chk(mc <= 0 or ma <= 0.35 * mc, "slide churn default median <= 0.35x cache-off (%.2f vs %.2f ms/slide)" % (ma, mc))
    chk(mg <= 0 or ma <= 0.60 * mg, "slide churn default median <= 0.60x large-pool-off (%.2f vs %.2f ms/slide)" % (ma, mg))
sa, sc2, sg, so = smallchurn(runs["default"][0]), smallchurn(runs["cacheoff"][0]), smallchurn(runs["limgoff"][0]), smallchurn(runs["off"][0])
chk(all(s and s[5] == 0 for s in (sa, sc2, sg, so)), "small churn lines parsed with no null textures in all four runs")
if sa and sg and so:
    print("  small churn steady median: default %.2f ms (avg %.2f, max %.2f) | cacheoff %.2f | limgoff %.2f | off %.2f" % (
        sa[3], sa[2], sa[4], sc2[3] if sc2 else -1, sg[3], so[3]))
    chk(sa[3] <= 80.0, "small churn default steady median <= 80 ms/slide (%.2f ms, avg %.2f)" % (sa[3], sa[2]))
    chk(so[3] <= 0 or sa[3] <= 0.50 * so[3], "small churn default median <= 0.50x pool-off (%.2f vs %.2f ms/slide)" % (sa[3], so[3]))
    chk(sg[3] <= 0 or sa[3] <= 0.70 * sg[3], "small churn default median <= 0.70x large-pool-off (%.2f vs %.2f ms/slide)" % (sa[3], sg[3]))
chk("vk: multisample image pool ON" in runs["default"][1] and "vk: multisample image pool ON" in runs["cacheoff"][1] and "vk: multisample image pool ON" in runs["limgoff"][1], "multisample pool ON marker in default, cache-off and large-pool-off plugin logs")
chk("vk: multisample image pool OFF" in runs["off"][1], "multisample pool OFF marker in pool-off plugin log")
chk("vk: large image pool ON" in runs["default"][1] and "vk: large image pool ON" in runs["cacheoff"][1], "large image pool ON marker in default and cache-off plugin logs")
chk("vk: large image pool OFF" in runs["limgoff"][1] and "vk: large image pool OFF" in runs["off"][1], "large image pool OFF marker in large-pool-off and pool-off plugin logs")
chk("vk: large image pool: " in runs["default"][1], "default log shows placed large-pool images")
chk("vk: multisample image pool: " in runs["default"][1], "default log shows placed multisample-pool images")
chk("vk: image pools also place small targets (from 64 KiB in 8 MiB blocks)" in runs["default"][1], "default log shows small targets placed in the image pools")
chk("vk: image pools also place small targets (from 64 KiB in 8 MiB blocks)" in runs["limgoff"][1], "large-pool-off log shows small multisample targets placed in the MS pool")
chk("vk: image pools also place small targets (from 64 KiB in 8 MiB blocks)" not in runs["off"][1], "pool-off log shows no small-target pool placement")
chk("vk: empty pool blocks stay parked up to their kind's cap" in runs["default"][1], "default log shows empty pool blocks parked across slides")
chk("vk: image pool blocks are allocated as tiled VA" in runs["default"][1] and "vk: tiled pool block " in runs["default"][1], "default log shows tiled pool blocks")
chk("vk: image pool blocks are allocated as tiled VA" in runs["limgoff"][1], "large-pool-off log shows tiled multisample pool blocks")
chk("vk: image pool blocks stay linear (NVMTL_TILED_POOL=0)" in runs["cacheoff"][1] and "vk: tiled pool block " not in runs["cacheoff"][1], "cache-off control log shows linear pool blocks (NVMTL_TILED_POOL=0)")
chk("vk: image pool blocks are allocated as tiled VA" not in runs["off"][1] and "vk: tiled pool block " not in runs["off"][1], "pool-off log shows no tiled pool blocks")
chk("(NVK fill through the tiled VA)" in runs["default"][1], "default log shows tiled pool blocks cleared through their VA")
def allout(k): return runs[k][0] + "\n" + runs[k][1]
chk("nvk: va cache ON" in allout("default"), "default log shows the VA cache ON")
chk("nvk: va cache OFF" in allout("cacheoff") and "nvk: va cache OFF" in allout("off"), "cache-off logs show the VA cache OFF")
errs = lambda s: len(re.findall(r"FAILED|REFUSED|DEVICE_LOST|UNDERSIZED", s))
chk(all(errs(allout(k)) == 0 for k in runs), "no plugin errors in the probe logs (%s)" % ", ".join("%s %d" % (k, errs(allout(k))) for k in runs))
sys.exit(0 if ok else 1)
PY
  then :; else fail=1; fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== PowerPoint slide-show GPU fault regression (locked-safe: default vs NVK_VA_CACHE=0) =="
  rm -rf "$RES/ppt_fault"
  "$PY" "$ROOT/scripts/ppt_slide_fault_test.py" --name ppfault --outdir "$RES/ppt_fault/default" --seconds 14 --attempts 2 \
    --settle-timeout 60 --load-threshold 25 > "$RES/ppt_fault-default.txt" 2>&1
  rfa=$?
  tail -5 "$RES/ppt_fault-default.txt" | sed 's/^/  /'
  "$PY" "$ROOT/scripts/ppt_slide_fault_test.py" --name ppfault_off --outdir "$RES/ppt_fault/cacheoff" --seconds 14 --attempts 2 \
    --settle-timeout 60 --load-threshold 25 --env NVK_VA_CACHE=0 > "$RES/ppt_fault-cacheoff.txt" 2>&1
  rfb=$?
  tail -5 "$RES/ppt_fault-cacheoff.txt" | sed 's/^/  /'
  if [ "$rfa" != 0 ] || [ "$rfb" != 0 ]; then echo "FAIL: ppt_slide_fault_test rc=$rfa/$rfb"; fail=1; fi
  if "$PY" - "$RES" "$rfa" "$rfb" <<'PYPF'
import json, os, sys
res, rfa, rfb = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
def read(p):
    try: return open(p, errors="replace").read()
    except OSError: return ""
chk(rfa == 0, "default PowerPoint slide run exited 0 (no GPU fault, slideshow progressed)")
chk(rfb == 0, "NVK_VA_CACHE=0 PowerPoint slide run exited 0")
for name, on in (("default", True), ("cacheoff", False)):
    d = os.path.join(res, "ppt_fault", name)
    sp = os.path.join(d, "summary.json")
    s = json.load(open(sp)) if os.path.exists(sp) else None
    chk(s is not None, "%s: produced a summary" % name)
    if not s: continue
    chk(s.get("pass") is True, "%s: test passed (fault=%s started=%s census=%s morph=%s)" % (
        name, s.get("fault"), s.get("started"), s.get("census_count"), s.get("morph_reached")))
    chk(s.get("fault") is False, "%s: no device loss / channel fault during the slideshow" % name)
    chk(s.get("morph_reached") is True, "%s: slideshow passed the shape set that used to fault (2368x515/3000x251/3000x2000)" % name)
    chk((s.get("census_count") or 0) >= 2, "%s: slideshow kept rendering for >= 2 census windows (%s)" % (name, s.get("census_count")))
    att = os.path.join(d, "attempt_%d" % int(s.get("attempt") or 1))
    log = read(os.path.join(att, "nvmtl.log")); err = read(os.path.join(att, "ppt-stderr.txt"))
    chk("device lost" not in log and "channel FAULTED" not in err and "MMU fault" not in err,
        "%s: NVMTL log / PowerPoint stderr contain no fault lines" % name)
    chk(("nvk: va cache ON" in err) if on else ("nvk: va cache OFF" in err),
        "%s: PowerPoint stderr shows the VA cache %s" % (name, "ON" if on else "OFF"))
sys.exit(0 if ok else 1)
PYPF
  then :; else fail=1; fi
fi

if [ "$SKIP_REST" = 0 ]; then
  echo "== PowerPoint slide-switch latency: pages_probe default vs NVK_VA_CACHE=0 =="
  "$PY" "$ROOT/scripts/make_pages_probe_ppsx.py" --adv-ms 250 --slides 10 --force > "$RES/pages_ppsx.txt" 2>&1 || { echo "FAIL: make_pages_probe_ppsx"; fail=1; }
  mkdir -p "$RES/pages"
  rm -rf "$RES/pages/vacache" "$RES/pages/vacache_off"
  "$PY" "$ROOT/scripts/pages_probe.py" --name vacache --outdir "$RES/pages/vacache" --seconds 16 --attempts 2 --settle-timeout 120 --load-threshold 16 > "$RES/pages-default.txt" 2>&1
  rca=$?
  tail -6 "$RES/pages-default.txt" | sed 's/^/  /'
  "$PY" "$ROOT/scripts/pages_probe.py" --name vacache_off --outdir "$RES/pages/vacache_off" --seconds 16 --attempts 2 --settle-timeout 120 --load-threshold 16 --env NVK_VA_CACHE=0 --env NVMTL_TILED_POOL=0 > "$RES/pages-control.txt" 2>&1
  rcb=$?
  tail -6 "$RES/pages-control.txt" | sed 's/^/  /'
  if [ "$rca" = 3 ] || [ "$rca" = 4 ] || [ "$rcb" = 3 ] || [ "$rcb" = 4 ]; then
    echo "pages: skipped (TCC_DENIED / LOCKED_SKIP rc=$rca/$rcb; msaa_texbench above stands)"
  elif [ "$rca" != 0 ] || [ "$rcb" != 0 ]; then
    echo "FAIL: pages_probe rc=$rca/$rcb"; fail=1
  else
    if "$PY" - "$RES/pages/vacache" "$RES/pages/vacache_off" <<'PY'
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
    sw_a, sw_b = a.get("switch_median_ms"), b.get("switch_median_ms")
    chk(a.get("n_transitions", 0) >= 4 and b.get("n_transitions", 0) >= 4,
        "both runs observed >= 4 slide transitions (default %s, control %s)" % (a.get("n_transitions"), b.get("n_transitions")))
    print("  dwell median: default %s ms (switch %s ms, max %s) | control %s ms (switch %s ms, max %s)" % (
        dm_a, sw_a, a.get("switch_max_ms"), dm_b, sw_b, b.get("switch_max_ms")))
    if dm_a is not None and dm_b is not None:
        chk(dm_a <= 1000.0, "default slide dwell median <= 1000 ms (%.1f ms)" % dm_a)
        chk(dm_a <= 0.6 * dm_b, "default slide dwell median <= 0.6x control (%.3fx: %.1f vs %.1f ms)" % (dm_a / dm_b, dm_a, dm_b))
    chk("vk: multisample image pool ON" in alog and "vk: multisample image pool ON" in blog, "both PowerPoint plugin logs show pool ON")
    chk("multisample image pool: " in alog, "default PowerPoint plugin log shows placed images")
    chk("vk: large image pool ON" in alog and "vk: large image pool ON" in blog, "both PowerPoint plugin logs show large image pool ON")
    chk("vk: large image pool: " in alog, "default PowerPoint plugin log shows placed large-pool images")
    chk("vk: image pools also place small targets (from 64 KiB in 8 MiB blocks)" in alog, "default PowerPoint plugin log shows small targets placed in the image pools")
    chk("vk: empty pool blocks stay parked up to their kind's cap" in alog, "default PowerPoint plugin log shows empty pool blocks parked across slides")
    chk("vk: image pool blocks are allocated as tiled VA" in alog and "vk: tiled pool block " in alog, "default PowerPoint plugin log shows tiled pool blocks")
    chk("vk: image pool blocks stay linear (NVMTL_TILED_POOL=0)" in blog and "vk: tiled pool block " not in blog, "control PowerPoint plugin log shows linear pool blocks (NVMTL_TILED_POOL=0)")
    chk("nvk: va cache ON" in aerr, "default PowerPoint stderr shows the VA cache ON")
    chk("nvk: va cache OFF" in berr, "control PowerPoint stderr shows the VA cache OFF")
sys.exit(0 if ok else 1)
PY
    then :; else fail=1; fi
  fi
fi

echo "RESULT $([ "$fail" = 0 ] && echo OK || echo FAIL)"
exit "$fail"
