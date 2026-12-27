#!/bin/bash
# test164 (s4): background idle reaper for parked empty image-pool blocks (NVMTLDriver plugin).
# Release-safe regression for the installed plugin (no build/install/reboot, no sudo, no network, no TCC, no GUI).
#
# Before this change an emptied image-pool block (optimal / multisample / large single-sample, up to the per-kind caps
# 64/192/256 MB) was only reaped on the process's NEXT pool take/release after NVMTL_POOL_IDLE_S (default 30 s). An app
# that parked targets and then went idle held that VRAM for its whole life and no other process could release it.
# Now a background thread wakes at the earliest empty-block deadline and frees blocks past the idle timeout, logging
# what it released and what is still parked.
#
# Checks:
#  1) installed plugin sha matches staging (or the known-good manifest for a test-only rerun), codesign, release markers
#     and the new idle-reaper log markers are present in the binary
#  2) recharge run (NVMTL_POOL_IDLE_S=1, sleep 3 s): probe RESULT OK; the log shows the reaper thread started, a
#     "pool idle reaper: freed N parked empty blocks (>=1 MB)" line, and TWO "large image pool: <N> MiB block" lines -
#     the 16 MB target's 32 MiB block was freed while the process was idle and a fresh block was allocated for the
#     second texture
#  3) control run (NVMTL_POOL_IDLE_S=0, sleep 2 s): probe RESULT OK; no idle-reaper marker and only ONE block line -
#     the parked block is reused by the second texture
#  4) default-deadline run (NVMTL_POOL_IDLE_S unset = 30 s, sleep 1.5 s): probe RESULT OK; the reaper thread started
#     but did NOT free the block before its 30 s deadline (no "freed" line) and the second texture reused the block
#     (ONE block line)
#  5) no device-lost / fault / VRAM-refusal / spill markers in any probe output or log, and no new panic report
# A panic/hang leaves auto/state/pool_idle_inflight behind, so the next run refuses the probe instead of looping.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
WORK="$ROOT/tmp/pool_idle_test"
mkdir -p "$RES" "$WORK" "$ROOT/tmp"
fail=0
ok() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
FAULT_RE='channel FAULTED|MMU fault|VK_ERROR_DEVICE_LOST|device lost|REFUSED VRAM|SPILLED to system memory|image create FAILED|nvk-reason: [EW] |panicked at'

echo "== 1) installed NVMTL plugin + test164 markers =="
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
STR="$RES/pool_idle_plugin_strings.txt"; strings -a "$MB" > "$STR" || true
for pat in "NVMTL_FLAVOR=release" "Microsoft PowerPoint" \
           "vk: pool idle reaper: background thread started (reaps parked empty pool blocks after %llu s idle)" \
           "vk: pool idle reaper: freed %u parked empty blocks (%zu MB) after %llu s idle; %u blocks (%zu MB) still parked; ever %llu blocks (%llu MB) in %llu run(s)" \
           "vk: empty pool blocks stay parked up to their kind's cap (%u MB large images, %u MB multisample, %u MB optimal images; %llu s idle then freed; NVMTL_POOL_RETAIN=0 keeps only %d per kind)" \
           "NVMTL_POOL_IDLE_S"; do
  if grep -F -q -- "$pat" "$STR"; then ok "plugin marker: $pat"; else bad "plugin marker missing: $pat"; fi
done

BOOT=$(sysctl -n kern.boottime 2>/dev/null | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
newpanic=0
if [ -n "$BOOT" ]; then
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f"; fi
  done
  if [ "$newpanic" = 0 ]; then ok "no Kernel-*.panic report newer than the current boot"; else bad "a Kernel-*.panic report is newer than the current boot"; fi
else
  bad "cannot read kern.boottime"
fi

MARK="$ROOT/auto/state/pool_idle_inflight"
if [ -f "$MARK" ]; then
  bad "previous pool idle probe did not finish (GPU hang or panic?); skipping probes to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  SKIP=1
else
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
  SKIP=0
fi

if [ "$SKIP" = 0 ]; then
  if [ ! -x "$ROOT/tmp/pool_idle_probe" ] || [ "$ROOT/scripts/pool_idle_probe.m" -nt "$ROOT/tmp/pool_idle_probe" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
      -o "$ROOT/tmp/pool_idle_probe" "$ROOT/scripts/pool_idle_probe.m" 2> "$WORK/build.err" \
      || { bad "pool_idle_probe build failed (see $WORK/build.err)"; cat "$WORK/build.err" 2>/dev/null | head -5 | sed 's/^/  /'; }
  fi
fi

run_case() { # tag sleep_s extra_env(optional, "" for none) -> sets RC
  local tag=$1 slp=$2 envs=$3
  local out="$WORK/$tag.out" err="$WORK/$tag.err" log="$WORK/$tag.log"
  rm -f "$out" "$err" "$log"
  if [ "$SKIP" != 0 ] || [ ! -x "$ROOT/tmp/pool_idle_probe" ]; then RC=99; return; fi
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" $envs "$RUN_TIMEOUT" 30 "$ROOT/tmp/pool_idle_probe" "$slp" \
    > "$out" 2> "$err"
  RC=$?
  cp -f "$out" "$RES/pool_idle_$tag.out" 2>/dev/null || true
  cp -f "$err" "$RES/pool_idle_$tag.err" 2>/dev/null || true
  cp -f "$log" "$RES/pool_idle_$tag.log" 2>/dev/null || true
}

check_common() { # tag rc
  local tag=$1 rc=$2 out="$WORK/$1.out" err="$WORK/$1.err" log="$WORK/$1.log" good=0 why=""
  [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
  grep -q '^RESULT OK' "$out" || { good=1; why="$why no-RESULT-OK"; }
  if grep -qE '^FAIL ' "$out"; then good=1; why="$why FAIL-line"; fi
  if grep -aqE "$FAULT_RE" "$out" "$err" "$log" 2>/dev/null; then good=1; why="$why fault-marker"; fi
  if grep -aq 'large image pool: [0-9][0-9]* placed images' "$log" 2>/dev/null; then :; else good=1; why="$why no-placed-image-line"; fi
  if [ "$good" = 0 ]; then ok "$tag probe RESULT OK and no fault markers"; else bad "$tag ($why)"; grep -aE '^FAIL |RESULT|fault' "$out" 2>/dev/null | head -3 | sed 's/^/  /'; grep -aE "$FAULT_RE" "$out" "$err" "$log" 2>/dev/null | head -3 | sed 's/^/  /'; fi
}
count_blocks() { # tag -> prints number of pool block-creation lines
  local log="$WORK/$1.log"
  grep -a -c "large image pool: [0-9][0-9]* MiB block, memory type" "$log" 2>/dev/null || true
}

echo "== 2) reaper run: NVMTL_POOL_IDLE_S=1, sleep 3 s without Metal calls =="
run_case reap 3 "NVMTL_POOL_IDLE_S=1"; rc=$RC
echo "  rc=$rc $(grep -aE 'created |dropped |slept |RESULT' "$WORK/reap.out" 2>/dev/null | tr '\n' ' ')"
check_common reap "$rc"
L="$WORK/reap.log"
if grep -aq "vk: pool idle reaper: background thread started (reaps parked empty pool blocks after 1 s idle)" "$L"; then
  ok "reap log shows the reaper thread started with the 1 s env idle"
else bad "reap log missing reaper thread start marker (or wrong idle)"; grep -a "pool idle reaper" "$L" | head -3 | sed 's/^/  /'; fi
if grep -aEq "vk: pool idle reaper: freed [0-9]+ parked empty blocks \([1-9][0-9]* MB\) after 1 s idle" "$L"; then
  ok "reap log shows the reaper freed parked empty blocks while the process was idle"
else bad "reap log missing idle-reaper freed marker"; grep -a "pool idle reaper" "$L" | head -5 | sed 's/^/  /'; fi
n=$(count_blocks reap); n=${n:-0}
if [ "$n" -eq 2 ]; then ok "reap: the 32 MiB block was reallocated after reaping ($n block-creation lines)"; else bad "reap: expected 2 pool block-creation lines, got $n"; grep -a "large image pool" "$L" | head -5 | sed 's/^/  /'; fi

echo "== 3) control run: NVMTL_POOL_IDLE_S=0, sleep 2 s (parked block reused, no reaper) =="
run_case control 2 "NVMTL_POOL_IDLE_S=0"; rc=$RC
echo "  rc=$rc $(grep -aE 'created |dropped |slept |RESULT' "$WORK/control.out" 2>/dev/null | tr '\n' ' ')"
check_common control "$rc"
L="$WORK/control.log"
if grep -aq "pool idle reaper" "$L"; then bad "control log unexpectedly mentions the pool idle reaper"; grep -a "pool idle reaper" "$L" | head -3 | sed 's/^/  /'; else ok "control log has no pool idle reaper lines"; fi
n=$(count_blocks control); n=${n:-0}
if [ "$n" -eq 1 ]; then ok "control: the parked 32 MiB block was reused ($n block-creation line)"; else bad "control: expected 1 pool block-creation line, got $n"; grep -a "large image pool" "$L" | head -5 | sed 's/^/  /'; fi

echo "== 4) default deadline run: NVMTL_POOL_IDLE_S unset (30 s), sleep 1.5 s =="
run_case default 1.5 ""; rc=$RC
echo "  rc=$rc $(grep -aE 'created |dropped |slept |RESULT' "$WORK/default.out" 2>/dev/null | tr '\n' ' ')"
check_common default "$rc"
L="$WORK/default.log"
if grep -aq "vk: pool idle reaper: background thread started (reaps parked empty pool blocks after 30 s idle)" "$L"; then
  ok "default run log shows the reaper thread started with the 30 s default idle"
else bad "default run log missing 30 s reaper thread start marker"; grep -a "pool idle reaper" "$L" | head -3 | sed 's/^/  /'; fi
if grep -aq "pool idle reaper: freed" "$L"; then bad "default run reaped before the 30 s deadline"; grep -a "pool idle reaper: freed" "$L" | head -3 | sed 's/^/  /'; else ok "default run did not reap before its 30 s deadline"; fi
n=$(count_blocks default); n=${n:-0}
if [ "$n" -eq 1 ]; then ok "default: the parked 32 MiB block was reused ($n block-creation line)"; else bad "default: expected 1 pool block-creation line, got $n"; grep -a "large image pool" "$L" | head -5 | sed 's/^/  /'; fi

echo "== 5) session safety =="
newpanic=0
if [ -n "$BOOT" ]; then
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f"; fi
  done
fi
if [ "$newpanic" = 0 ]; then ok "no Kernel-*.panic report appeared during the probe runs"; else bad "a Kernel-*.panic report appeared during the probe runs"; fi
if ls "$WORK"/nvmtl-fault-*.txt >/dev/null 2>&1; then bad "NVMTL fault dump written"; ls -l "$WORK"/nvmtl-fault-*.txt | tail -2; else ok "no NVMTL fault dump written"; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
