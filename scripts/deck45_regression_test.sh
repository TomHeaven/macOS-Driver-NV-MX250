#!/bin/bash
# test90: NVK VA-cache stale-binding / free-vs-bind race fix + full 45-slide PowerPoint deck regression.
#
# Problem found while playing the user's 45-slide deck under the installed test89 build (scripts/deck_slideshow_probe.py
# on a marker-instrumented tmp ppsx copy): in a heavy slide transition PowerPoint logged
#   nvk-reason: W nvkmd_nvrm_va.c:526: nvRmApiUnmapMemoryDma(VA ...) -> NV_STATUS 0x57 (VK_ERROR_UNKNOWN)
#   vk: vkAllocateMemory(image) -> -13 ; newTextureWithDescriptor: FAILED   (5-7 textures per run, intermittent)
# and with NVK_VA_CACHE=0 the same deck played 45/45 slides with 0 errors. Root cause: the VA cache parked ranges
# with their old binding record, and nvkmd_nvrm_va_forget_mem (called from a G-SUB deferred memory free, which runs on
# whichever thread reaps completions) only walked the *parked* list while bind_mem popped a range from the cache and
# unbound its old memory outside the cache lock. A memory freed between the pop and the bind left the range naming a
# dead RM handle -> NV_ERR_OBJECT_NOT_FOUND (0x57) on the next unbind; the failed bind parked the same poisoned range
# back, so every later allocation of that size kept failing. A live range whose memory is freed first (e.g. a heap
# backing freed while placed images are still alive) parks with the same stale record (scripts/va_stale_probe.c
# case 2 reproduced this deterministically).
#
# Fix (nvk/nvk-va-cache.patch): every VA range (parked or live) is linked in a global registry under the cache lock;
# alloc pop, bind_mem's whole binding transition (unbind old + MapMemoryDma + record) and unbind are serialised by
# that lock; nvkmd_nvrm_va_forget_mem walks the whole registry, unmaps and clears the single binding of every matching
# range (live ranges lose the stale record, parked ranges stay parked unbound, a parked range whose unmap fails is
# evicted); drop_dev drops every range of the device; a rebinding whose old-memory unmap fails clears the stale record
# and maps the new memory instead of failing the allocation. NVK_VA_CACHE=0 is unchanged (no cache, no reuse).
# Markers: "nvk: va cache: stale binding on VA %#llx (unmap %#x) - clearing it and mapping the new memory",
# "nvk: va cache: memory %#x freed while VA %#llx stayed bound (unmap %#x) - clearing the stale binding".
#
# Checks:
#  1) installed legacy NVK sanity: sha equals staging (or the known-good manifest in a test-only job), codesign,
#     VA-cache markers (old + new); installed NVMTL plugin sanity (sha/codesign/release markers)
#  2) hostmem_probe + mtlprobe regression (scripts/hostmem_test.sh)
#  3) tmp/va_stale_probe: normal order and memory-freed-before-image both rebind OK, RESULT OK
#  4) tmp/va_race_stress 1500 2 2: concurrent free/bind threads, 0 alloc/bind/create failures, RESULT OK
#  5) tmp/vk_va_cache_test 8 5 default vs NVK_VA_CACHE=0: RESULT OK + pixel PASS on both, cached create <= 0.25x
#     the cache-off control; tmp/vk_va_multibind_test default and NVK_VA_CACHE=0: sparse multi-bind regions intact
#  6) full 45-slide deck (tmp copy of test/01 数据结构与算法绪论_02.pptx, rebuilt with per-slide 6-bit markers and
#     advTm=2000 ms, source file sha checked unchanged): PowerPoint plays 45/45 slides in order under NVMTL/NVK,
#     NVMTL log has 0 real errors (the designed res3 private-buffer fallback to system memory under a stable GPU
#     address is counted separately as benign; image spills/refusals and all other buffer/heap refusals still fail),
#     no newTextureWithDescriptor FAILED / UnmapMemoryDma lines, no new PowerPoint .ips, process alive, NVDEC not
#     registered, video census advancing, fused readback logged.
#     Locked console / missing Screen Recording -> RESULT SKIP (rc 3).
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
NVK_LIB=/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib
fail=0
visible_skip=0
mkdir -p "$RES"
export VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json
export VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json

echo "== installed NVK sanity =="
ninst=$(shasum -a 256 "$NVK_LIB" 2>/dev/null | awk '{print $1}')
nstg=""
[ -f "$ROOT/auto/staging/nvmtl/libvulkan_nouveau.dylib" ] && nstg=$(shasum -a 256 "$ROOT/auto/staging/nvmtl/libvulkan_nouveau.dylib" | awk '{print $1}')
nkg=$(awk '$2 == "./GPUBundles/nvmtl/libvulkan_nouveau.dylib" {print $1; exit}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null)
echo "installed NVK sha256: ${ninst:-?}"
echo "staged    NVK sha256: ${nstg:-?}"
echo "known-good NVK sha256: ${nkg:-?}"
if [ -n "$nstg" ]; then
  if [ -n "$ninst" ] && [ "$ninst" = "$nstg" ]; then echo "PASS: installed NVK matches the staged build"
  else echo "FAIL: installed NVK sha differs from staging ($ninst vs $nstg)"; fail=1; fi
elif [ -n "$nkg" ]; then
  if [ -n "$ninst" ] && [ "$ninst" = "$nkg" ]; then echo "PASS: no staged NVK in this test-only job; installed NVK matches the known-good manifest ($ninst)"
  else echo "FAIL: no staged NVK and installed sha differs from the known-good manifest ($ninst vs $nkg)"; fail=1; fi
else
  echo "FAIL: cannot verify installed NVK (no staged sha and no known-good manifest)"; fail=1
fi
if codesign --verify --strict "$NVK_LIB"; then echo "PASS: NVK codesign"; else echo "FAIL: NVK codesign"; fail=1; fi
NSTR="$RES/nvk-strings.txt"
strings -a "$NVK_LIB" > "$NSTR" || true
for pat in "nvk: va cache ON" "nvk: va cache OFF (NVK_VA_CACHE=0)" \
           "nvk: va cache: stale binding on VA %#llx (unmap %#x) - clearing it and mapping the new memory" \
           "nvk: va cache: memory %#x freed while VA %#llx stayed bound (unmap %#x) - clearing the stale binding"; do
  if grep -F "$pat" "$NSTR" >/dev/null; then echo "  marker: $pat"; else echo "FAIL: NVK marker missing: $pat"; fail=1; fi
done

echo "== installed NVMTL plugin sanity =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
pinst=$(shasum -a 256 "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null | awk '{print $1}')
pstg=""
[ -f "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" ] && pstg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256")
pkg=$(awk '$2 == "./GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" {print $1; exit}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null)
echo "installed plugin sha256: ${pinst:-?}"
if [ -n "$pstg" ]; then
  if [ -n "$pinst" ] && [ "$pinst" = "$pstg" ]; then echo "PASS: installed plugin matches the staged build"
  else echo "FAIL: installed plugin sha differs from staging"; fail=1; fi
elif [ -n "$pkg" ]; then
  if [ -n "$pinst" ] && [ "$pinst" = "$pkg" ]; then echo "PASS: installed plugin matches the known-good manifest ($pinst)"
  else echo "FAIL: installed plugin sha differs from the known-good manifest"; fail=1; fi
else
  echo "FAIL: cannot verify installed plugin"; fail=1
fi
if codesign --verify --strict "$PL"; then echo "PASS: plugin codesign"; else echo "FAIL: plugin codesign"; fail=1; fi
pstr=$(strings -a "$PL/Contents/MacOS/NVMTLDriver" 2>/dev/null)
case "$pstr" in *"NVMTL_FLAVOR=release"*) echo "PASS: plugin release build markers";; *) echo "FAIL: plugin release markers"; fail=1;; esac

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== build Vulkan probes =="
INC="$ROOT/src/mesa-git/include"
build_probe() { # name source extra-flags...
  local name=$1 src=$2; shift 2
  if xcrun clang -arch x86_64 -O2 -I "$INC" "$@" -o "$ROOT/tmp/$name" "$ROOT/scripts/$src" > "$RES/${name}.build.txt" 2>&1; then
    codesign --force -s - "$ROOT/tmp/$name" >/dev/null 2>&1 || true
    echo "PASS: tmp/$name built"
  else
    echo "FAIL: $name build"; head -10 "$RES/${name}.build.txt" | sed 's/^/  /'; fail=1
  fi
}
build_probe va_stale_probe va_stale_probe.c
build_probe va_race_stress va_race_stress.c -pthread
build_probe vk_va_cache_test vk_va_cache_test.c
build_probe vk_va_multibind_test vk_va_multibind_test.c

echo "== VA-cache stale-binding probe (normal order + memory freed before the image) =="
if [ -x "$ROOT/tmp/va_stale_probe" ]; then
  "$RUN_TIMEOUT" 60 "$ROOT/tmp/va_stale_probe" > "$RES/va_stale.txt" 2>&1; rc=$?
  grep -E "image req|reuse bind|RESULT" "$RES/va_stale.txt" | sed 's/^/  /' || true
  if [ "$rc" = 0 ] && grep -q "^RESULT OK" "$RES/va_stale.txt" &&
     [ "$(grep -c 'reuse bind OK' "$RES/va_stale.txt")" = 2 ]; then
    echo "PASS: both stale-binding cases rebind successfully"
  else
    echo "FAIL: va_stale_probe rc=$rc"; tail -12 "$RES/va_stale.txt" | sed 's/^/  /'; fail=1
  fi
else
  echo "FAIL: tmp/va_stale_probe missing"; fail=1
fi

echo "== VA-cache multi-threaded free/bind race stress (1500 iters, 2+2 threads) =="
if [ -x "$ROOT/tmp/va_race_stress" ]; then
  "$RUN_TIMEOUT" 150 "$ROOT/tmp/va_race_stress" 1500 2 2 > "$RES/va_race_stress.txt" 2>&1; rc=$?
  grep -E "iters=|alloc_fail|RESULT" "$RES/va_race_stress.txt" | sed 's/^/  /' || true
  if [ "$rc" = 0 ] && grep -q "^RESULT OK" "$RES/va_race_stress.txt" && grep -q "alloc_fail=0 bind_fail=0 create_fail=0" "$RES/va_race_stress.txt"; then
    echo "PASS: concurrent free/bind stress has zero failures"
  else
    echo "FAIL: va_race_stress rc=$rc"; tail -12 "$RES/va_race_stress.txt" | sed 's/^/  /'; fail=1
  fi
else
  echo "FAIL: tmp/va_race_stress missing"; fail=1
fi

echo "== VA cache timing + pixel checks (default vs NVK_VA_CACHE=0) =="
if [ -x "$ROOT/tmp/vk_va_cache_test" ]; then
  "$RUN_TIMEOUT" 120 "$ROOT/tmp/vk_va_cache_test" 8 5 > "$RES/vk_va_default.txt" 2>&1; rcd=$?
  NVK_VA_CACHE=0 "$RUN_TIMEOUT" 120 "$ROOT/tmp/vk_va_cache_test" 8 5 > "$RES/vk_va_cacheoff.txt" 2>&1; rco=$?
  grep -E "^loop |^pixel check|^RESULT" "$RES/vk_va_default.txt" | sed 's/^/  default: /' || true
  grep -E "^loop |^pixel check|^RESULT" "$RES/vk_va_cacheoff.txt" | sed 's/^/  cacheoff:/' || true
  if [ "$rcd" = 0 ] && [ "$rco" = 0 ] && grep -q "^RESULT OK" "$RES/vk_va_default.txt" && grep -q "^RESULT OK" "$RES/vk_va_cacheoff.txt" &&
     [ "$(grep -c 'pixel check .*PASS' "$RES/vk_va_default.txt")" = 2 ] && [ "$(grep -c 'pixel check .*PASS' "$RES/vk_va_cacheoff.txt")" = 2 ]; then
    echo "PASS: VA cache and cache-off controls both RESULT OK with pixel checks"
  else
    echo "FAIL: vk_va_cache_test rc=$rcd/$rco"; fail=1
  fi
  "$PY" - "$RES/vk_va_default.txt" "$RES/vk_va_cacheoff.txt" <<'PYCHK'
import re, sys
def loops(p):
    s = open(p, errors="replace").read()
    return [float(m.group(1)) for m in re.finditer(r"avg ([0-9.]+) ms/iter", s)]
d, c = loops(sys.argv[1]), loops(sys.argv[2])
ok = True
def chk(cond, msg):
    global ok
    print(("PASS: " if cond else "FAIL: ") + msg)
    if not cond: ok = False
if len(d) != 3 or len(c) != 3:
    print("FAIL: expected 3 loop lines each (default %s ctrl %s)" % (d, c)); sys.exit(1)
chk(d[0] <= 1.0 and (c[0] <= 0 or d[0] <= 0.25 * c[0]),
    "cached 2131x695 s=8 create %.2f ms/iter vs cache-off %.2f (<= 0.25x, <= 1 ms)" % (d[0], c[0]))
chk(d[1] <= 1.0 and (c[1] <= 0 or d[1] <= 0.25 * c[1]),
    "cached 3000x1689 s=8 create %.2f ms/iter vs cache-off %.2f (<= 0.25x, <= 1 ms)" % (d[1], c[1]))
sys.exit(0 if ok else 1)
PYCHK
  [ $? = 0 ] || fail=1
else
  echo "FAIL: tmp/vk_va_cache_test missing"; fail=1
fi

echo "== sparse multi-bind regression (default + NVK_VA_CACHE=0) =="
if [ -x "$ROOT/tmp/vk_va_multibind_test" ]; then
  "$RUN_TIMEOUT" 90 "$ROOT/tmp/vk_va_multibind_test" > "$RES/vk_multibind_default.txt" 2>&1; rcd=$?
  NVK_VA_CACHE=0 "$RUN_TIMEOUT" 90 "$ROOT/tmp/vk_va_multibind_test" > "$RES/vk_multibind_cacheoff.txt" 2>&1; rco=$?
  grep -E "multi-bind copy|^RESULT" "$RES/vk_multibind_default.txt" | sed 's/^/  default: /' || true
  grep -E "multi-bind copy|^RESULT" "$RES/vk_multibind_cacheoff.txt" | sed 's/^/  cacheoff:/' || true
  if [ "$rcd" = 0 ] && [ "$rco" = 0 ] &&
     grep -q "region0 bad=0 region1 bad=0 region2 bad=0" "$RES/vk_multibind_default.txt" &&
     grep -q "region0 bad=0 region1 bad=0 region2 bad=0" "$RES/vk_multibind_cacheoff.txt"; then
    echo "PASS: sparse multi-bind copy intact in both configs"
  else
    echo "FAIL: vk_va_multibind_test rc=$rcd/$rco"; fail=1
  fi
else
  echo "FAIL: tmp/vk_va_multibind_test missing"; fail=1
fi

echo "== full 45-slide deck playthrough (marker capture, NVMTL) =="
DECK_SRC="$ROOT/test/01 数据结构与算法绪论_02.pptx"
DECK_PPSX="$ROOT/tmp/ppt_deck45_autoplay.ppsx"
if [ ! -s "$DECK_SRC" ]; then
  echo "FAIL: source deck missing: $DECK_SRC"; fail=1
else
  sha_before=$(shasum -a 256 "$DECK_SRC" | awk '{print $1}')
  if "$PY" "$ROOT/scripts/make_deck_autoplay_ppsx.py" --src "$DECK_SRC" --out "$DECK_PPSX" --adv-ms 2000 --force > "$RES/deck45-build.txt" 2>&1; then
    tail -1 "$RES/deck45-build.txt" | sed 's/^/  /'
    if "$PY" - "$DECK_PPSX" <<'PYZIP'
import sys, zipfile, re
z = zipfile.ZipFile(sys.argv[1])
names = set(z.namelist())
if z.testzip() is not None: sys.exit(1)
ct = z.read("[Content_Types].xml").decode()
if "presentationml.slideshow.main+xml" not in ct: sys.exit(1)
if "ppt/slides/slide45.xml" not in names: sys.exit(1)
for i in range(1, 46):
    s = z.read("ppt/slides/slide%d.xml" % i).decode()
    if '<p:transition advTm="2000"/>' not in s or s.count("nm_board") != 1 or 'name="nm_bit0"' not in s:
        sys.exit(1)
sys.exit(0)
PYZIP
    then echo "PASS: 45-slide autoplay ppsx built (slideshow content type, advTm=2000, markers on all 45 slides)"
    else echo "FAIL: built ppsx fails integrity/transition/marker checks"; fail=1; fi
  else
    echo "FAIL: make_deck_autoplay_ppsx.py"; tail -5 "$RES/deck45-build.txt" | sed 's/^/  /'; fail=1
  fi
  sha_after=$(shasum -a 256 "$DECK_SRC" | awk '{print $1}')
  if [ "$sha_before" = "$sha_after" ]; then echo "PASS: source deck untouched ($sha_after)"
  else echo "FAIL: source deck changed during build ($sha_before -> $sha_after)"; fail=1; fi

  if [ -s "$DECK_PPSX" ]; then
    rm -rf "$RES/deck45"
    env NVMTL_PROCESS_ENV=1 "$RUN_TIMEOUT" 300 "$PY" "$ROOT/scripts/deck_slideshow_probe.py" \
        --ppsx "$DECK_PPSX" --outdir "$RES/deck45" --fps 12 --attempts 1 \
        --settle-timeout 120 --load-threshold 16 > "$RES/deck45-probe.txt" 2>&1
    rc=$?
    tail -4 "$RES/deck45-probe.txt" | sed 's/^/  /'
    if [ "$rc" = 3 ] || [ "$rc" = 4 ]; then
      echo "SKIP: visible deck capture unavailable (rc=$rc LOCKED/TCC; unlocked session + Screen Recording required)"
      visible_skip=1
    elif [ "$rc" != 0 ]; then
      echo "FAIL: deck_slideshow_probe rc=$rc"; tail -25 "$RES/deck45-probe.txt" | sed 's/^/  /'; fail=1
    else
      "$PY" - "$RES/deck45/summary.json" "$RES/deck45/attempt_1/nvmtl.log" "$ROOT/scripts" <<'PYCHK'
import json, os, re, sys
summary, logp, scripts_dir = sys.argv[1], sys.argv[2], sys.argv[3]
sys.path.insert(0, scripts_dir)
import video_pace_bench as vpb
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
if not os.path.exists(summary):
    print("FAIL: no deck summary at %s" % summary); sys.exit(1)
s = json.load(open(summary))
nv = s.get("nvmtl") or {}
st = s.get("stderr_stats") or {}
seen = s.get("slides_seen") or []
print("  slides seen: %d/%d, in_order=%s, dwell median %s ms max %s ms, nvmtl lines %s census %s, errors %s, host_import_refused %s, res3_buf_sysmem %s, new_ips %s, alive %s" % (
    len(set(seen)), s.get("slides_expected", 45), s.get("in_order"), s.get("dwell_median_ms"), s.get("dwell_max_ms"),
    nv.get("lines"), nv.get("video_census_lines"), nv.get("errors"), nv.get("host_import_refused"),
    nv.get("private_buf_sysmem_res3"), s.get("new_ips"), s.get("alive_after_capture")))
chk(s.get("slides_expected") == 45, "deck has 45 slides (%s)" % s.get("slides_expected"))
chk(seen == list(range(1, 46)), "all 45 slides displayed in order (missing %s, dupes %s)" % (s.get("missing_slides"), s.get("duplicate_slides")))
chk(s.get("alive_after_capture") is True, "PowerPoint stayed alive through the whole show")
chk(not s.get("new_ips"), "no new PowerPoint crash report (%s)" % s.get("new_ips"))
chk(nv.get("errors") == 0, "NVMTL log has no real errors (%s; benign refused imports %s, benign res3 buffer fallbacks %s)" % (
    nv.get("errors"), nv.get("host_import_refused"), nv.get("private_buf_sysmem_res3")))
chk(st.get("nvd264") == 0 and st.get("start_session_fail") == 0, "PowerPoint stderr has no NVDEC failure lines (%s)" % st)
chk((nv.get("nvdec_not_registered") or 0) >= 1, "NVMTL log shows NVDEC decoder not registered (Apple decode path)")
chk((nv.get("video_census_lines") or 0) >= 30, "video census advanced through the show (%s windows)" % nv.get("video_census_lines"))
chk((nv.get("fused_readback_log") or 0) >= 1, "fused blit->surface readback path logged (%s)" % nv.get("fused_readback_log"))
log = open(logp, errors="replace").read() if os.path.exists(logp) else ""
chk(bool(log), "NVMTL attempt log present")
chk("newTextureWithDescriptor: FAILED" not in log, "no newTextureWithDescriptor: FAILED lines")
chk("nvRmApiUnmapMemoryDma" not in log, "no nvRmApiUnmapMemoryDma error lines")
chk("nvRmApiMapMemoryDma" not in log, "no nvRmApiMapMemoryDma error lines")
stale = len(re.findall(r"stale binding on VA", log))
live = len(re.findall(r"freed while VA .* stayed bound", log))
cap = len(re.findall(r"optimal image pool at its cap", log))
print("  va cache: stale_binding_clears=%d live_memory_clear_ons=%d host_import_refused=%d" % (stale, live, nv.get("host_import_refused") or 0))
print("  optimal image pool: ON marker %s, cap fallbacks logged %d" % ("vk: optimal image pool ON" in log, cap))
chk("vk: optimal image pool ON" in log and "capped at 256 MB" in log, "optimal image pool ON (default, bounded by NVMTL_IMAGE_POOL_MB=256)")
spill_lines = vpb.nvmtl_spill_or_refusal_lines(log)
if spill_lines:
    print("  first refusal/spill line: " + spill_lines[0][:240])
chk(not spill_lines, "no real VRAM refusal / spill lines through the 45-slide deck (%s benign res3 buffer fallbacks allowed)" % (nv.get("private_buf_sysmem_res3") or 0))
chk("device lost" not in log and "NVRM channel faulted" not in log, "no device loss / channel fault through the 45-slide deck")
garb = re.findall(r"vc bucket: n=[0-9]{7,}\b", log)
chk(not garb, "no garbage vc bucket census lines (%s)" % garb[:2])
sys.exit(0 if ok else 1)
PYCHK
      [ $? = 0 ] || fail=1
    fi
  else
    echo "FAIL: 45-slide ppsx missing"; fail=1
  fi
fi

if [ "$visible_skip" = 1 ] && [ "$fail" = 0 ]; then
  echo "RESULT SKIP"
  exit 3
fi
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
