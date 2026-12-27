#!/bin/bash
# test163 (s4): long-time / multi-process stress regression for the installed known-good stack.
# Release-safe, test-only (no build/install/reboot, no sudo, no network, no TCC, no GUI automation).
# It never kills, relaunches or touches running applications (PowerPoint / settings app may be open).
#
# Uses only the reviewed Metal probes (scripts/mtlprobe.m -> tmp/mtlprobe, scripts/hostimport_probe.m -> tmp/nvmtltest):
#   1) installed NVRMLegacy carries the test163 table diagnostics (high-water alert + limit-hit log markers); the
#      service map / host-import tables grow on demand (kMapInit=1024 -> kMaxMaps=16384, kHostInit=256 ->
#      kMaxHostMem=4096): ioreg publishes mapCap/hostMemCap/mapLimitHits/hostMemLimitHits/mapGrowFails/
#      hostMemGrowFails from boot, capacity is a power of two inside those bounds, occupancy stays within capacity,
#      and grow/limit/status keys are 0
#   2) sequential launch/exit rounds: 3 x mtlprobe + 3 x nvmtltest, each RESULT OK, expected PASS markers, no FAIL
#      line and no device-lost / fault / VRAM-refusal / spill marker in output or NVMTL log
#   3) two concurrent waves of 4 processes (2 x mtlprobe + 2 x nvmtltest each): all 8 RESULT OK, same checks
#   4) after each stage the service tables return to the pre-probe baseline: objConns <= baseline+1,
#      objCount/mapCount/hostMemCount/virtCount/dmaCount <= baseline+16, all grow/limit/status keys 0; if desktop
#      client churn breaks the tolerance the stage re-baselines and runs one more mtlprobe+nvmtltest pair to
#      distinguish drift from a real leak
#   5) session safety: no Kernel-*.panic report newer than the current boot, no new probe/PowerPoint crash report
#      (.ips/.crash), and every Microsoft PowerPoint process present before the run is still alive afterwards
# A panic/hang leaves auto/state/core_stress_inflight behind, so the next run refuses the probes instead of looping.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
WORK="$ROOT/tmp/core_stress_test"
mkdir -p "$RES" "$WORK" "$ROOT/tmp"
fail=0
ok() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
chk() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
num() { printf '%s\n' "$1" | sed -n "s/.*\"$2\" = \([0-9][0-9]*\).*/\1/p" | head -1; }
diag() { ioreg -r -c NVRMLegacy -l -w 0 2>/dev/null | grep -E '"(objCount|objCap|objHighWater|objGrowFails|objConns|virtCount|virtCap|virtHighWater|virtGrowFails|dmaCount|dmaCap|dmaHighWater|dmaGrowFails|mapCount|mapCap|mapHighWater|hostMemCount|hostMemCap|hostMemHighWater|hostMemAllocs|mapLimitHits|hostMemLimitHits|mapGrowFails|hostMemGrowFails|hostRoRmErr|hostRoOutErr|ctxStatus|chanStatus|tsgStatus|memStatus|vaStatus|cdV0|cdV1)"' || true; }
FAULT_RE='VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|NVK_DEVICE_LOST|REFUSED VRAM|SPILLED to system memory|image create FAILED|nvk-reason: [EW] |Internal compiler error in NAK|panicked at'
ZERO_KEYS="objGrowFails virtGrowFails dmaGrowFails mapGrowFails hostMemGrowFails mapLimitHits hostMemLimitHits ctxStatus chanStatus tsgStatus memStatus vaStatus cdV0 cdV1 hostRoRmErr hostRoOutErr"

echo "== 1) installed NVRMLegacy (test163 table diagnostics) =="
KEXT=/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy
if [ -f "$KEXT" ]; then
  strings -a "$KEXT" > "$RES/core_stress_kext_strings.txt" 2>/dev/null || true
  for pat in "table high-water alert:" "table limit hit:" "ordinary-user quota"; do
    if grep -Fq "$pat" "$RES/core_stress_kext_strings.txt"; then ok "NVRMLegacy marker: $pat"; else bad "NVRMLegacy missing marker: $pat"; fi
  done
else
  bad "missing $KEXT"
fi

echo "== boot / session safety snapshot =="
BOOT=$(sysctl -n kern.boottime 2>/dev/null | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
if [ -n "$BOOT" ]; then
  newpanic=0
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f"; fi
  done
  chk "$newpanic" "no Kernel-*.panic report newer than the current boot"
else
  bad "cannot read kern.boottime"
fi
PPT_PIDS=$(pgrep -x "Microsoft PowerPoint" 2>/dev/null | sort | tr '\n' ' ')
echo "  PowerPoint pids before: ${PPT_PIDS:-none}"
DR="$HOME/Library/Logs/DiagnosticReports"
ls "$DR" 2>/dev/null | sort > "$RES/core_stress_ips_before.txt"

D0=$(diag); printf '%s\n' "$D0" > "$RES/core_stress_ioreg_before.txt"
if [ -z "$D0" ]; then bad "NVRMLegacy ioreg node not found"; fi
miss=""
for key in objCount objCap objConns virtCount virtCap dmaCount dmaCap mapCount mapCap mapHighWater hostMemCount hostMemCap hostMemHighWater hostMemAllocs mapLimitHits hostMemLimitHits mapGrowFails hostMemGrowFails; do
  v=$(num "$D0" "$key"); [ -n "$v" ] || miss="$miss $key"
done
if [ -z "$miss" ]; then ok "NVRMLegacy table diagnostics published (test163 mapCap/hostMemCap/limit/grow keys)"; else bad "NVRMLegacy ioreg keys missing:$miss"; fi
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

MARK="$ROOT/auto/state/core_stress_inflight"
SKIP=0
if [ -f "$MARK" ]; then
  bad "previous core stress did not complete (GPU hang or panic?); skipping probes to avoid a panic loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  SKIP=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
fi

if [ "$SKIP" = 0 ]; then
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

run_one() { # tag binary timeout  -> prints rc; files in $WORK/$tag.{out,err,log}
  local tag=$1 bin=$2 tmo=${3:-150}
  rm -f "$WORK/$tag.out" "$WORK/$tag.err" "$WORK/$tag.log"
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$WORK/$tag.log" "$RUN_TIMEOUT" "$tmo" "$bin" \
    > "$WORK/$tag.out" 2> "$WORK/$tag.err"
  echo $?
}

check_common() { # tag rc kind(mtl|nvmtl)
  local tag=$1 rc=$2 kind=$3
  local out="$WORK/$tag.out" err="$WORK/$tag.err" log="$WORK/$tag.log" good=0 why=""
  [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
  grep -q '^RESULT OK' "$out" || { good=1; why="$why no-RESULT-OK"; }
  if grep -qE '^FAIL ' "$out"; then good=1; why="$why FAIL-line"; fi
  if [ "$kind" = mtl ]; then
    grep -qF 'PASS compute fill' "$out" || { good=1; why="$why no-compute-fill"; }
    grep -qF 'PASS render clear + blit readback' "$out" || { good=1; why="$why no-render-blit"; }
  else
    local nf; nf=$(grep -c '^PASS fusion:' "$out" 2>/dev/null || true); nf=${nf:-0}
    [ "$nf" -ge 3 ] || { good=1; why="$why fusion=$nf"; }
  fi
  if grep -aqE "$FAULT_RE" "$out" "$err" "$log" 2>/dev/null; then good=1; why="$why fault-marker"; fi
  if [ "$good" = 0 ]; then
    echo "PASS $tag"
  else
    bad "$tag ($why)"
    grep -aE '^FAIL |RESULT|MISMATCH' "$out" 2>/dev/null | head -3 | sed 's/^/  /'
    grep -aE "$FAULT_RE" "$out" "$err" "$log" 2>/dev/null | head -3 | sed 's/^/  /'
  fi
}

run_mtl() { # tag
  local rc; rc=$(run_one "$1" "$ROOT/tmp/mtlprobe" 90)
  check_common "$1" "$rc" mtl
}
run_nvmtl() { # tag
  local rc; rc=$(run_one "$1" "$ROOT/tmp/nvmtltest" 150)
  check_common "$1" "$rc" nvmtl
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
  printf '%s\n' "$D" > "$RES/core_stress_ioreg_after_${label}.txt"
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
  printf '%s\n' "$D" > "$RES/core_stress_ioreg_after_${label}_rebaseline.txt"
  echo "  after re-baseline pair: conn=${C:-?} obj=${O:-?} map=${M:-?} hostmem=${H:-?} virt=${V:-?} dma=${X:-?} (new base conn=$BASE_CONN obj=$BASE_OBJ map=$BASE_MAP hostmem=$BASE_HM virt=$BASE_VIRT dma=$BASE_DMA)"
  if [ "$good2" = 0 ]; then ok "$label: probe pair returned to the post-drift baseline"; else bad "$label: counters drift or leak beyond tolerance after re-run"; fi
}

if [ "$SKIP" = 0 ]; then
  if [ ! -x "$ROOT/tmp/mtlprobe" ] || [ ! -x "$ROOT/tmp/nvmtltest" ]; then
    bad "probes unavailable; skipping stress rounds"
  else
    echo "== 2) sequential launch/exit rounds (3 x mtlprobe + 3 x nvmtltest) =="
    for r in 1 2 3; do
      run_mtl "seq_mtl_$r"
      run_nvmtl "seq_nvmtl_$r"
    done
    check_leak sequential

    echo "== 3) concurrent waves (2 x mtlprobe + 2 x nvmtltest each, 2 waves) =="
    run_wave() { # wave_name
      local wave=$1 bins=("$ROOT/tmp/mtlprobe" "$ROOT/tmp/nvmtltest" "$ROOT/tmp/mtlprobe" "$ROOT/tmp/nvmtltest")
      local i=0 b name tag
      for b in "${bins[@]}"; do
        name=$(basename "$b")
        tag="${wave}_${name}_$i"
        rm -f "$WORK/$tag.out" "$WORK/$tag.err" "$WORK/$tag.log" "$WORK/$tag.rc"
        ( env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$WORK/$tag.log" "$RUN_TIMEOUT" 180 "$b" \
            > "$WORK/$tag.out" 2> "$WORK/$tag.err"; echo $? > "$WORK/$tag.rc" ) &
        i=$((i + 1))
      done
      wait
      i=0
      for b in "${bins[@]}"; do
        name=$(basename "$b"); tag="${wave}_${name}_$i"
        local rc; rc=$(cat "$WORK/$tag.rc" 2>/dev/null || echo 99)
        if [ "$name" = mtlprobe ]; then check_common "$tag" "$rc" mtl; else check_common "$tag" "$rc" nvmtl; fi
        i=$((i + 1))
      done
    }
    run_wave wave1
    run_wave wave2
    check_leak concurrent
  fi
else
  echo "== 2-3) skipped: inflight marker from a previous incomplete run =="
fi

echo "== 4) final session safety =="
if [ -n "$BOOT" ]; then
  newpanic=0
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f"; fi
  done
  chk "$newpanic" "no Kernel-*.panic report appeared during the stress run"
fi
ls "$DR" 2>/dev/null | sort > "$RES/core_stress_ips_after.txt"
NEWIPS=$(comm -13 "$RES/core_stress_ips_before.txt" "$RES/core_stress_ips_after.txt" 2>/dev/null | grep -E 'PowerPoint|mtlprobe|nvmtltest|probe' || true)
if [ -z "$NEWIPS" ]; then ok "no new PowerPoint/probe crash report (.ips) during the run"; else bad "new crash report(s): $NEWIPS"; fi
if [ -n "$PPT_PIDS" ]; then
  dead=""
  for p in $PPT_PIDS; do kill -0 "$p" 2>/dev/null || dead="$dead $p"; done
  if [ -z "$dead" ]; then ok "PowerPoint process(es) still alive: $PPT_PIDS"; else bad "PowerPoint process(es) exited during the run:$dead"; fi
else
  echo "  note: PowerPoint not running before this run; nothing to preserve"
fi
DFAULTS=$(ls "$WORK"/nvmtl-fault-*.txt 2>/dev/null | head -3 || true)
if [ -z "$DFAULTS" ]; then ok "no NVMTL fault dump written"; else bad "NVMTL fault dump: $DFAULTS"; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
