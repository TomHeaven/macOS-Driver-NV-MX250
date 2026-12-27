#!/bin/bash
# test169 (s4): concurrent Metal object-lifecycle stress + abnormal-exit (SIGKILL/SIGTERM) cleanup regression.
# Release-safe, test-only (no build/install/reboot, no sudo, no network, no TCC, no GUI, never touches user apps).
#
# Covers the s4 items "VA cache / binding / object lifecycle concurrency stress" and "abnormal exit cleanup":
#  1) installed NVMTLDriver matches staging (or the known-good manifest for a test-only rerun), codesign,
#     release markers; the installed NVRMLegacy carries the test163 table diagnostics
#  2) build scripts/lifecycle_stress_probe.m (pure public Metal API, ad-hoc codesigned) and run it in stress mode:
#     4 worker threads each compile their OWN unique shader library from source (concurrent translator/AIR->SPIR-V
#     + pipeline creation), then run 6 rounds of create/use/destroy per thread over shared/private buffers of
#     varying sizes (4 KiB .. 3 MiB, crossing the >=1 MiB res3 sparse threshold), a 64x64 shared render target,
#     a 512x512 private texture, a 4x MSAA target with resolve, a fresh compute pipeline per round, and compute /
#     blit / render encoders; every round validates GPU readbacks (compute fill, private-buffer blit fill, shared
#     and private render pixels, MSAA resolve pixel) before releasing everything. Requires 4 PASS thread lines,
#     threads=4 rounds_requested=24 rounds_completed=24 fails=0, RESULT OK, no fault markers, plugin log present.
#  3) concurrent multi-process wave: 4 probe processes at once (2 threads x 4 rounds each, 8 unique shaders
#     total) -> all RESULT OK, no fault markers
#  3b) repeated start/exit: 6 sequential probe processes (2 threads x 2 rounds each, 12 unique shader compiles,
#     each creating/destroying its VkDevice/RM connections) -> all RESULT OK, no leak
#  4) VA-cache concurrent free/bind stress (existing reviewed scripts/va_race_stress.c, Vulkan API on the NVK
#     ICD): 3000 iterations, 3 free + 3 use threads -> alloc_fail=0 bind_fail=0 create_fail=0, RESULT OK
#  5) abnormal exit: 4 rounds of a spin-mode probe (continuous compute command buffers, up to 4 in flight) that is
#     signalled once "READY" and "QUEUED" (>= 2 command buffers queued) have been printed: 3x SIGKILL at different delays / buffer sizes and
#     1x SIGTERM. Each round must show the probe was alive and had GPU work submitted before the signal, die within
#     5 s with the expected wait status (137/143), leave no fault markers, and have the NVRMLegacy connection
#     count return to the pre-run baseline (+<=1) within 5 s - proving clientClose freed the killed process's RM
#     client/objects without leaking connections. No Kernel-*.panic report may appear.
#  6) after the kills, mtlprobe and nvmtltest still RESULT OK, and NVRMLegacy service tables return to baseline
#     (objConns <= base+1, objCount/mapCount/hostMemCount/virtCount/dmaCount <= base+16, grow/limit/status keys 0;
#     if desktop client churn breaks the tolerance the check re-baselines and runs one more mtlprobe+nvmtltest pair,
#     like core_stress_test.sh)
#  7) session safety: no Kernel-*.panic newer than boot, no new PowerPoint/probe .ips crash report, every Microsoft
#     PowerPoint process present before the run is still alive, no leftover lifecycle_stress_probe process, and no
#     NVMTL fault dump written.
# A panic/hang leaves auto/state/lifecycle_stress_inflight behind, so the next run refuses the probes instead of looping.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
WORK="$ROOT/tmp/lifecycle_stress_test"
BIN="$WORK/lifecycle_stress_probe"
SRC="$ROOT/scripts/lifecycle_stress_probe.m"
mkdir -p "$RES" "$WORK" "$ROOT/tmp"
fail=0
ok() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
chk() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
num() { printf '%s\n' "$1" | sed -n "s/.*\"$2\" = \([0-9][0-9]*\).*/\1/p" | head -1; }
diag() { ioreg -r -c NVRMLegacy -l -w 0 2>/dev/null | grep -E '"(objCount|objCap|objHighWater|objGrowFails|objConns|virtCount|virtCap|virtHighWater|virtGrowFails|dmaCount|dmaCap|dmaHighWater|dmaGrowFails|mapCount|mapCap|mapHighWater|hostMemCount|hostMemCap|hostMemHighWater|hostMemAllocs|mapLimitHits|hostMemLimitHits|mapGrowFails|hostMemGrowFails|hostRoRmErr|hostRoOutErr|ctxStatus|chanStatus|tsgStatus|memStatus|vaStatus|cdV0|cdV1)"' || true; }
FAULT_RE='VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|NVK_DEVICE_LOST|REFUSED VRAM|SPILLED to system memory|image create FAILED|nvk-reason: [EW] |Internal compiler error in NAK|panicked at'
ZERO_KEYS="objGrowFails virtGrowFails dmaGrowFails mapGrowFails hostMemGrowFails mapLimitHits hostMemLimitHits ctxStatus chanStatus tsgStatus memStatus vaStatus cdV0 cdV1 hostRoRmErr hostRoOutErr"
fault_scan() { # files...
  local f had=0
  for f in "$@"; do
    [ -f "$f" ] || continue
    if grep -aqE "$FAULT_RE" "$f"; then
      grep -aE "$FAULT_RE" "$f" | head -3 | sed 's/^/  /'
      had=1
    fi
  done
  [ "$had" = 1 ]; return $?   # 0 = fault found (like grep), 1 = clean
}

echo "== 1) installed stack + probe source =="
PL=/Library/GPUBundles/NVMTLDriver.bundle
MB="$PL/Contents/MacOS/NVMTLDriver"
inst=$(shasum -a 256 "$MB" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" 2>/dev/null)
kg=$(awk '$2 == "./GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" {print $1; exit}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null)
echo "installed sha256: ${inst:-?}"
echo "staged    sha256: ${stg:-?}"
echo "known-good sha256: ${kg:-?}"
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then ok "installed plugin matches the staged build"; else bad "installed plugin sha differs from staging ($inst vs $stg)"; fi
elif [ -n "$kg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$kg" ]; then ok "no staged plugin in this test-only job; installed plugin matches the known-good manifest"; else bad "no staged plugin and installed sha differs from known-good ($inst vs $kg)"; fi
else
  bad "cannot verify installed plugin (no staged sha and no known-good manifest)"
fi
if codesign --verify --deep --strict "$PL"; then ok "plugin codesign"; else bad "plugin codesign"; fi
STR="$RES/lifecycle_stress_plugin_strings.txt"; strings -a "$MB" > "$STR" || true
for pat in "NVMTL_FLAVOR=release" "Microsoft PowerPoint" "vk: optimal image pool ON" "vk: large image pool ON" \
           "vk: multisample image pool ON" "vk: pool idle reaper: background thread started" \
           "vk: cross-process pressure reclaim: ON (Darwin notifications"; do
  if grep -F -q -- "$pat" "$STR"; then ok "plugin marker: $pat"; else bad "plugin marker missing: $pat"; fi
done
KEXT=/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy
if [ -f "$KEXT" ]; then
  strings -a "$KEXT" > "$RES/lifecycle_stress_kext_strings.txt" 2>/dev/null || true
  for pat in "table high-water alert:" "table limit hit:" "ordinary-user quota"; do
    if grep -Fq "$pat" "$RES/lifecycle_stress_kext_strings.txt"; then ok "NVRMLegacy marker: $pat"; else bad "NVRMLegacy missing marker: $pat"; fi
  done
else
  bad "missing $KEXT"
fi
if [ -f "$SRC" ] && grep -q "lifecycle_stress_probe" "$SRC" && grep -q "newLibraryWithSource" "$SRC" && grep -q "MTLCommandBufferStatusCompleted" "$SRC"; then
  ok "probe source present (concurrent unique shader compile + status validation markers)"
else
  bad "probe source missing expected markers"
fi

echo "== boot / session safety snapshot =="
BOOT=$(sysctl -n kern.boottime 2>/dev/null | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
check_panic() { # label
  local label=$1 newpanic=0 f m
  if [ -z "$BOOT" ]; then bad "$label: cannot read kern.boottime"; return; fi
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f"; fi
  done
  if [ "$newpanic" = 0 ]; then ok "$label: no Kernel-*.panic report newer than the current boot"; else bad "$label: a Kernel-*.panic report is newer than the current boot"; fi
}
check_panic snapshot
PPT_PIDS=$(pgrep -x "Microsoft PowerPoint" 2>/dev/null | sort | tr '\n' ' ')
echo "  PowerPoint pids before: ${PPT_PIDS:-none}"
DR="$HOME/Library/Logs/DiagnosticReports"
ls "$DR" 2>/dev/null | sort > "$RES/lifecycle_stress_ips_before.txt"

D0=$(diag); printf '%s\n' "$D0" > "$RES/lifecycle_stress_ioreg_before.txt"
if [ -z "$D0" ]; then bad "NVRMLegacy ioreg node not found"; fi
miss=""
for key in objCount objCap objConns virtCount virtCap dmaCount dmaCap mapCount mapCap mapHighWater hostMemCount hostMemCap hostMemHighWater hostMemAllocs mapLimitHits hostMemLimitHits mapGrowFails hostMemGrowFails; do
  v=$(num "$D0" "$key"); [ -n "$v" ] || miss="$miss $key"
done
if [ -z "$miss" ]; then ok "NVRMLegacy table diagnostics published"; else bad "NVRMLegacy ioreg keys missing:$miss"; fi
for key in $ZERO_KEYS; do
  v=$(num "$D0" "$key")
  if [ "$v" = "0" ]; then ok "ioreg $key=0"; else bad "ioreg $key=${v:-missing} (expected 0)"; fi
done
MC=$(num "$D0" mapCount); HM=$(num "$D0" hostMemCount)
MCAP=$(num "$D0" mapCap); HCAP=$(num "$D0" hostMemCap)
if [ -n "$MCAP" ] && [ "$MCAP" -ge 1024 ] && [ "$MCAP" -le 16384 ] && [ $((MCAP & (MCAP - 1))) = 0 ]; then
  ok "mapCap=${MCAP} in [kMapInit 1024, kMaxMaps 16384] (power of two)"
else bad "mapCap=${MCAP:-?} outside 1024..16384 or not a power of two"; fi
if [ -n "$HCAP" ] && [ "$HCAP" -ge 256 ] && [ "$HCAP" -le 4096 ] && [ $((HCAP & (HCAP - 1))) = 0 ]; then
  ok "hostMemCap=${HCAP} in [kHostInit 256, kMaxHostMem 4096] (power of two)"
else bad "hostMemCap=${HCAP:-?} outside 256..4096 or not a power of two"; fi
if [ -n "$MC" ] && [ -n "$MCAP" ] && [ "$MC" -le "$MCAP" ]; then ok "mapCount=${MC} <= mapCap ${MCAP}"; else bad "mapCount=${MC:-?} exceeds mapCap ${MCAP:-?}"; fi
if [ -n "$HM" ] && [ -n "$HCAP" ] && [ "$HM" -le "$HCAP" ]; then ok "hostMemCount=${HM} <= hostMemCap ${HCAP}"; else bad "hostMemCount=${HM:-?} exceeds hostMemCap ${HCAP:-?}"; fi
echo "  tables: $(printf '%s\n' "$D0" | tr -d ' "' | tr '\n' ' ')"

BASE_OBJ=$(num "$D0" objCount); BASE_CONN=$(num "$D0" objConns)
BASE_MAP=$(num "$D0" mapCount); BASE_HM=$(num "$D0" hostMemCount)
BASE_VIRT=$(num "$D0" virtCount); BASE_DMA=$(num "$D0" dmaCount)

MARK="$ROOT/auto/state/lifecycle_stress_inflight"
SKIP=0
if [ -f "$MARK" ]; then
  bad "previous lifecycle stress did not complete (GPU hang or panic?); skipping probes to avoid a panic loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  SKIP=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  SKIP=0
fi
KPIDS=""
cleanup() {
  rm -f "$MARK" 2>/dev/null || true
  for p in $KPIDS; do kill -9 "$p" 2>/dev/null || true; done
  pkill -f "$BIN" 2>/dev/null || true
}
trap cleanup EXIT

if [ "$SKIP" = 0 ]; then
  if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
      -o "$BIN" "$SRC" 2> "$WORK/build.err" \
      && codesign -s - -f "$BIN" >/dev/null 2>&1 \
      || { bad "lifecycle_stress_probe build failed (see $WORK/build.err)"; cat "$WORK/build.err" 2>/dev/null | head -5 | sed 's/^/  /'; SKIP=1; }
  fi
  SDK="$(xcrun --show-sdk-path)"
  if [ ! -x "$ROOT/tmp/mtlprobe" ]; then
    xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc \
      -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/mtlprobe" "$ROOT/scripts/mtlprobe.m" 2> "$WORK/mtlprobe.build.err" \
      || bad "mtlprobe build failed (see $WORK/mtlprobe.build.err)"
  fi
  if [ ! -x "$ROOT/tmp/nvmtltest" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
      -o "$ROOT/tmp/nvmtltest" "$ROOT/scripts/hostimport_probe.m" 2> "$WORK/nvmtltest.build.err" \
      || bad "nvmtltest build failed (see $WORK/nvmtltest.build.err)"
  fi
fi

run_mtl() { # tag
  local tag=$1 out="$WORK/$1.out" err="$WORK/$1.err" log="$WORK/$1.log" rc
  rm -f "$out" "$err" "$log"
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "$out" 2> "$err"; rc=$?
  local good=0 why=""
  [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
  grep -q '^RESULT OK' "$out" || { good=1; why="$why no-RESULT-OK"; }
  grep -qE '^FAIL ' "$out" && { good=1; why="$why FAIL-line"; }
  grep -qF 'PASS compute fill' "$out" || { good=1; why="$why no-compute-fill"; }
  grep -qF 'PASS render clear + blit readback' "$out" || { good=1; why="$why no-render-blit"; }
  fault_scan "$out" "$err" "$log" && { good=1; why="$why fault-marker"; }
  if [ "$good" = 0 ]; then ok "$tag"; else bad "$tag ($why)"; grep -aE '^FAIL |RESULT' "$out" | head -3 | sed 's/^/  /'; grep -aE "$FAULT_RE" "$out" "$err" "$log" | head -3 | sed 's/^/  /'; fi
}
run_nvmtl() { # tag
  local tag=$1 out="$WORK/$1.out" err="$WORK/$1.err" log="$WORK/$1.log" rc nf
  rm -f "$out" "$err" "$log"
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$RUN_TIMEOUT" 150 "$ROOT/tmp/nvmtltest" > "$out" 2> "$err"; rc=$?
  local good=0 why=""
  [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
  grep -q '^RESULT OK' "$out" || { good=1; why="$why no-RESULT-OK"; }
  grep -qE '^FAIL ' "$out" && { good=1; why="$why FAIL-line"; }
  nf=$(grep -c '^PASS fusion:' "$out" 2>/dev/null || true); nf=${nf:-0}
  [ "$nf" -ge 3 ] || { good=1; why="$why fusion=$nf"; }
  fault_scan "$out" "$err" "$log" && { good=1; why="$why fault-marker"; }
  if [ "$good" = 0 ]; then ok "$tag"; else bad "$tag ($why)"; grep -aE '^FAIL |RESULT' "$out" | head -3 | sed 's/^/  /'; grep -aE "$FAULT_RE" "$out" "$err" "$log" | head -3 | sed 's/^/  /'; fi
}

check_leak() { # label
  local label=$1 D C O M H V X good=1 k v
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    D=$(diag)
    C=$(num "$D" objConns); O=$(num "$D" objCount); M=$(num "$D" mapCount)
    H=$(num "$D" hostMemCount); V=$(num "$D" virtCount); X=$(num "$D" dmaCount)
    good=0
    [ -n "$C" ] && [ "$C" -le $((BASE_CONN + 1)) ] || good=1
    [ -n "$O" ] && [ "$O" -le $((BASE_OBJ + 16)) ] || good=1
    [ -n "$M" ] && [ "$M" -le $((BASE_MAP + 16)) ] || good=1
    [ -n "$H" ] && [ "$H" -le $((BASE_HM + 16)) ] || good=1
    [ -n "$V" ] && [ "$V" -le $((BASE_VIRT + 16)) ] || good=1
    [ -n "$X" ] && [ "$X" -le $((BASE_DMA + 16)) ] || good=1
    for k in $ZERO_KEYS; do v=$(num "$D" "$k"); if [ -n "$v" ] && [ "$v" != "0" ]; then good=1; fi; done
    [ "$good" = 0 ] && break
    sleep 0.25
  done
  printf '%s\n' "$D" > "$RES/lifecycle_stress_ioreg_after_${label}.txt"
  echo "  after $label: conn=${C:-?} obj=${O:-?} map=${M:-?} hostmem=${H:-?} virt=${V:-?} dma=${X:-?} (base conn=$BASE_CONN obj=$BASE_OBJ map=$BASE_MAP hostmem=$BASE_HM virt=$BASE_VIRT dma=$BASE_DMA)"
  if [ "$good" = 0 ]; then
    ok "$label: service tables returned to baseline (conn <= +1, counts <= +16) and grow/limit/status keys 0"
    return
  fi
  echo "  note: counters drifted beyond baseline tolerance (other desktop clients can churn the shared tables);"
  echo "        re-baselining and running one more mtlprobe+nvmtltest pair to distinguish drift from a leak"
  BASE_CONN=${C:-0}; BASE_OBJ=${O:-0}; BASE_MAP=${M:-0}; BASE_HM=${H:-0}; BASE_VIRT=${V:-0}; BASE_DMA=${X:-0}
  run_mtl "${label}_re_mtl"
  run_nvmtl "${label}_re_nvmtl"
  local good2=1
  for _ in 1 2 3 4 5 6 7 8; do
    D=$(diag)
    C=$(num "$D" objConns); O=$(num "$D" objCount); M=$(num "$D" mapCount)
    H=$(num "$D" hostMemCount); V=$(num "$D" virtCount); X=$(num "$D" dmaCount)
    good2=0
    [ -n "$C" ] && [ "$C" -le $((BASE_CONN + 1)) ] || good2=1
    [ -n "$O" ] && [ "$O" -le $((BASE_OBJ + 16)) ] || good2=1
    [ -n "$M" ] && [ "$M" -le $((BASE_MAP + 16)) ] || good2=1
    [ -n "$H" ] && [ "$H" -le $((BASE_HM + 16)) ] || good2=1
    [ -n "$V" ] && [ "$V" -le $((BASE_VIRT + 16)) ] || good2=1
    [ -n "$X" ] && [ "$X" -le $((BASE_DMA + 16)) ] || good2=1
    for k in $ZERO_KEYS; do v=$(num "$D" "$k"); if [ -n "$v" ] && [ "$v" != "0" ]; then good2=1; fi; done
    [ "$good2" = 0 ] && break
    sleep 0.25
  done
  printf '%s\n' "$D" > "$RES/lifecycle_stress_ioreg_after_${label}_rebaseline.txt"
  echo "  after re-baseline pair: conn=${C:-?} obj=${O:-?} map=${M:-?} hostmem=${H:-?} virt=${V:-?} dma=${X:-?} (new base conn=$BASE_CONN obj=$BASE_OBJ map=$BASE_MAP hostmem=$BASE_HM virt=$BASE_VIRT dma=$BASE_DMA)"
  if [ "$good2" = 0 ]; then ok "$label: probe pair returned to the post-drift baseline"; else bad "$label: counters drift or leak beyond tolerance after re-run"; fi
}

check_stress_result() { # tag threads rounds rc
  local tag=$1 threads=$2 rounds=$3 rc=$4
  local out="$WORK/$tag.out" err="$WORK/$tag.err" log="$WORK/$tag.log"
  local req=$((threads * rounds)) good=0 why="" n
  [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
  grep -q '^RESULT OK' "$out" || { good=1; why="$why no-RESULT-OK"; }
  grep -qE '^FAIL ' "$out" && { good=1; why="$why FAIL-line"; }
  n=$(grep -c '^PASS thread [0-9]* completed ' "$out" 2>/dev/null || true); n=${n:-0}
  [ "$n" = "$threads" ] || { good=1; why="$why pass-threads=$n/$threads"; }
  n=$(grep -c ': unique shader compiled and pipeline ready' "$out" 2>/dev/null || true); n=${n:-0}
  [ "$n" = "$threads" ] || { good=1; why="$why unique-shaders=$n/$threads"; }
  grep -q "^threads=$threads rounds_requested=$req rounds_completed=$req fails=0$" "$out" || { good=1; why="$why summary-line"; }
  grep -aq 'NVMTL:' "$log" 2>/dev/null || { good=1; why="$why no-plugin-log"; }
  fault_scan "$out" "$err" "$log" && { good=1; why="$why fault-marker"; }
  if [ "$good" = 0 ]; then
    ok "$tag: $threads threads x $rounds rounds RESULT OK, concurrent unique shader compile, no fault markers"
  else
    bad "$tag ($why)"
    grep -aE '^FAIL |^RESULT|^threads=' "$out" 2>/dev/null | head -4 | sed 's/^/  /'
    grep -aE "$FAULT_RE" "$out" "$err" "$log" 2>/dev/null | head -3 | sed 's/^/  /'
  fi
}

if [ "$SKIP" = 0 ]; then
  echo "== 2) concurrent lifecycle stress (4 threads x 6 rounds; unique shader per thread) =="
  rm -f "$WORK/stress.out" "$WORK/stress.err" "$WORK/stress.log"
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$WORK/stress.log" \
    "$RUN_TIMEOUT" 150 "$BIN" stress 4 6 > "$WORK/stress.out" 2> "$WORK/stress.err"; rc=$?
  cp -f "$WORK/stress.out" "$RES/lifecycle_stress.out" 2>/dev/null || true
  cp -f "$WORK/stress.err" "$RES/lifecycle_stress.err" 2>/dev/null || true
  cp -f "$WORK/stress.log" "$RES/lifecycle_stress.log" 2>/dev/null || true
  sed -n 's/^/  /p' "$WORK/stress.out" | head -14
  check_stress_result stress 4 6 "$rc"
  check_leak stress

  echo "== 3) concurrent multi-process wave (4 processes x 2 threads x 4 rounds) =="
  i=0
  for b in 0 1 2 3; do
    tag="wave_$b"
    rm -f "$WORK/$tag.out" "$WORK/$tag.err" "$WORK/$tag.log" "$WORK/$tag.rc"
    ( env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$WORK/$tag.log" "$RUN_TIMEOUT" 150 "$BIN" stress 2 4 \
        > "$WORK/$tag.out" 2> "$WORK/$tag.err"; echo $? > "$WORK/$tag.rc" ) &
    i=$((i + 1))
  done
  wait
  for b in 0 1 2 3; do
    tag="wave_$b"
    rc=$(cat "$WORK/$tag.rc" 2>/dev/null || echo 99)
    cp -f "$WORK/$tag.out" "$RES/lifecycle_${tag}.out" 2>/dev/null || true
    cp -f "$WORK/$tag.err" "$RES/lifecycle_${tag}.err" 2>/dev/null || true
    cp -f "$WORK/$tag.log" "$RES/lifecycle_${tag}.log" 2>/dev/null || true
    check_stress_result "$tag" 2 4 "$rc"
  done
  check_leak wave

  echo "== 3b) repeated start/exit rounds (6 x lifecycle_stress_probe stress 2 2) =="
  for r in 1 2 3 4 5 6; do
    tag="repeat_$r"
    rm -f "$WORK/$tag.out" "$WORK/$tag.err" "$WORK/$tag.log"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$WORK/$tag.log" "$RUN_TIMEOUT" 120 "$BIN" stress 2 2 \
      > "$WORK/$tag.out" 2> "$WORK/$tag.err"; rc=$?
    cp -f "$WORK/$tag.out" "$RES/lifecycle_${tag}.out" 2>/dev/null || true
    cp -f "$WORK/$tag.err" "$RES/lifecycle_${tag}.err" 2>/dev/null || true
    cp -f "$WORK/$tag.log" "$RES/lifecycle_${tag}.log" 2>/dev/null || true
    check_stress_result "$tag" 2 2 "$rc"
  done
  check_leak repeat

  echo "== 4) VA-cache concurrent free/bind stress (3000 iters, 3+3 threads) =="
  VA_BIN="$ROOT/tmp/va_race_stress"
  if [ ! -x "$VA_BIN" ] || [ "$ROOT/scripts/va_race_stress.c" -nt "$VA_BIN" ]; then
    if [ -d "$ROOT/src/mesa-git/include" ]; then
      xcrun clang -arch x86_64 -O2 -I "$ROOT/src/mesa-git/include" -pthread \
        -o "$VA_BIN" "$ROOT/scripts/va_race_stress.c" > "$WORK/va_race_build.txt" 2>&1 \
        && codesign --force -s - "$VA_BIN" >/dev/null 2>&1 \
        || bad "va_race_stress build failed (see $WORK/va_race_build.txt)"
    else
      bad "cannot build va_race_stress: src/mesa-git/include missing"
    fi
  fi
  rm -f "$WORK/va_race.out" "$WORK/va_race.err"
  if [ -x "$VA_BIN" ]; then
    VK_ICD_FILENAMES=/Library/GPUBundles/nvmtl/nvk_icd.json VK_DRIVER_FILES=/Library/GPUBundles/nvmtl/nvk_icd.json \
      "$RUN_TIMEOUT" 180 "$VA_BIN" 3000 3 3 > "$WORK/va_race.out" 2> "$WORK/va_race.err"; rc=$?
    cp -f "$WORK/va_race.out" "$RES/lifecycle_va_race.out" 2>/dev/null || true
    cp -f "$WORK/va_race.err" "$RES/lifecycle_va_race.err" 2>/dev/null || true
    grep -aE 'iters=|alloc_fail|RESULT' "$WORK/va_race.out" | sed 's/^/  /' || true
    good=0; why=""
    [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
    grep -q '^RESULT OK' "$WORK/va_race.out" || { good=1; why="$why no-RESULT-OK"; }
    grep -q 'alloc_fail=0 bind_fail=0 create_fail=0' "$WORK/va_race.out" || { good=1; why="$why failures"; }
    fault_scan "$WORK/va_race.out" "$WORK/va_race.err" && { good=1; why="$why fault-marker"; }
    if [ "$good" = 0 ]; then ok "va_race_stress 3000 3 3: RESULT OK, zero alloc/bind/create failures"; else bad "va_race_stress ($why)"; grep -aE '^FAIL|RESULT|alloc_fail|nvk-reason' "$WORK/va_race.out" "$WORK/va_race.err" | head -4 | sed 's/^/  /'; fi
  fi

  echo "== 5) abnormal exit rounds (SIGKILL / SIGTERM while compute work is in flight) =="
  wait_file_line() { # file pattern max_tenths proc
    local f=$1 pat=$2 n=$3 p=$4 i
    for i in $(seq 1 "$n"); do
      grep -q "$pat" "$f" 2>/dev/null && return 0
      if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then return 1; fi
      sleep 0.05
    done
    return 1
  }
  kill_round() { # tag signal words delay_s wait_inflight
    local tag=$1 sig=$2 words=$3 delay=$4 want=$5
    local out="$WORK/$tag.out" err="$WORK/$tag.err" log="$WORK/$tag.log" rc pid alive i C n
    rm -f "$out" "$err" "$log"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$BIN" spin "$words" 0 > "$out" 2> "$err" &
    pid=$!
    KPIDS="$KPIDS $pid"
    if ! wait_file_line "$out" "READY pid=" 200 "$pid"; then
      bad "$tag: probe never reached READY (rc/err: $(head -1 "$out" 2>/dev/null) $(head -1 "$err" 2>/dev/null))"
      kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return
    fi
    if ! wait_file_line "$out" "^QUEUED " 200 "$pid"; then
      bad "$tag: probe never queued multiple in-flight batches before the signal"
      kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return
    fi
    sleep "$delay"
    if ! kill -0 "$pid" 2>/dev/null; then
      bad "$tag: probe exited before the signal (delay $delay)"
      wait "$pid" 2>/dev/null; return
    fi
    kill -"$sig" "$pid" 2>/dev/null || bad "$tag: kill -SIG$sname failed"
    for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.05; done
    alive=0; kill -0 "$pid" 2>/dev/null && alive=1
    wait "$pid" 2>/dev/null; rc=$?
    local expect=137 sname=${sig#SIG}
    case "$sig" in TERM|SIGTERM) expect=143 ;; esac
    local good=0 why=""
    [ "$alive" = 0 ] || { good=1; why="still alive 5 s after SIG$sig"; }
    [ "$rc" = "$expect" ] || { good=1; why="$why wait=$rc (expected $expect)"; }
    n=$(grep -c '^inflight ' "$out" 2>/dev/null || true); n=${n:-0}
    [ "$n" -ge 1 ] || { good=1; why="$why inflight-lines=$n"; }
    grep -q '^QUEUED ' "$out" || { good=1; why="$why no-QUEUED-line"; }
    fault_scan "$out" "$err" "$log" && { good=1; why="$why fault-marker"; }
    cp -f "$out" "$RES/lifecycle_${tag}.out" 2>/dev/null || true
    cp -f "$err" "$RES/lifecycle_${tag}.err" 2>/dev/null || true
    cp -f "$log" "$RES/lifecycle_${tag}.log" 2>/dev/null || true
    if [ "$good" = 0 ]; then ok "$tag: SIG$sname with >=2 in-flight batches (delay ${delay}s, ${words} words) -> exited rc=$rc, no fault"; else bad "$tag ($why)"; grep -aE '^FAIL|^RESULT|^READY' "$out" | head -3 | sed 's/^/  /'; fi
    # NVRMLegacy must release the killed process's connections: strict conn baseline within 5 s.
    C=""
    good=1
    for i in $(seq 1 20); do
      C=$(num "$(diag)" objConns)
      if [ -n "$C" ] && [ "$C" -le $((BASE_CONN + 1)) ]; then good=0; break; fi
      sleep 0.25
    done
    if [ "$good" = 0 ]; then ok "$tag: NVRMLegacy connections returned to baseline (conn=$C <= base $BASE_CONN +1)"; else bad "$tag: NVRMLegacy connections stuck at ${C:-?} after SIG$sname (base $BASE_CONN)"; fi
    check_panic "$tag"
  }
  kill_round kill_a SIGKILL 65536 0.05 2
  kill_round kill_b SIGKILL 262144 0.15 2
  kill_round kill_c SIGTERM 262144 0.10 2
  kill_round kill_d SIGKILL 65536 0.30 2

  echo "== 6) post-kill health + table leak check =="
  run_mtl post_kill_mtl
  run_nvmtl post_kill_nvmtltest
  check_leak abnormal_exit
else
  echo "== 2-6) skipped: inflight marker from a previous incomplete run =="
fi

echo "== 7) final session safety =="
check_panic final
ls "$DR" 2>/dev/null | sort > "$RES/lifecycle_stress_ips_after.txt"
NEWIPS=$(comm -13 "$RES/lifecycle_stress_ips_before.txt" "$RES/lifecycle_stress_ips_after.txt" 2>/dev/null | grep -E 'PowerPoint|lifecycle_stress_probe|mtlprobe|nvmtltest|probe' || true)
if [ -z "$NEWIPS" ]; then ok "no new PowerPoint/probe crash report (.ips) during the run"; else bad "new crash report(s): $NEWIPS"; fi
if [ -n "$PPT_PIDS" ]; then
  dead=""
  for p in $PPT_PIDS; do kill -0 "$p" 2>/dev/null || dead="$dead $p"; done
  if [ -z "$dead" ]; then ok "PowerPoint process(es) still alive: $PPT_PIDS"; else bad "PowerPoint process(es) exited during the run:$dead"; fi
else
  echo "  note: PowerPoint not running before this run; nothing to preserve"
fi
LEFT=$(pgrep -f "$BIN" 2>/dev/null | tr '\n' ' ')
if [ -z "$LEFT" ]; then ok "no leftover lifecycle_stress_probe process"; else bad "leftover lifecycle_stress_probe pid(s): $LEFT"; fi
DFAULTS=$(ls "$WORK"/nvmtl-fault-*.txt "$ROOT"/nvmtl-fault-*.txt 2>/dev/null | head -3 || true)
if [ -z "$DFAULTS" ]; then ok "no NVMTL fault dump written"; else bad "NVMTL fault dump: $DFAULTS"; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
