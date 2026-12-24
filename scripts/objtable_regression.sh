#!/bin/bash
# Post-boot regression for NVRMLegacy dynamic object/resource tables (test40; extended in test75):
#   1) vacount 0/1500/9000: dynamic per-connection object table (>1024, >8192) and dynamic service-wide fVirts
#      table (>4096, the old fixed ring silently evicted the oldest records; virtHighWater must reach 9000)
#   2) after-free re-allocation: the 387 RM needs the 0x20000 VA flag bit for class 0x50a0 (flags 0xa0300 succeed,
#      0x80100 returns 0x1f), so the old "after free all status=0x1f" was the probe's flag choice, not the kext
#   3) hostmem_probe: NVOS02 host import path stays healthy and hostMemHighWater reflects live imports
#   4) ioreg diagnostics: objCount/objCap/objHighWater/objConns/objGrowFails, virtCount/virtCap/virtHighWater/
#      virtGrowFails, dmaCount/dmaCap/dmaHighWater/dmaGrowFails, mapCount/mapHighWater,
#      hostMemCount/hostMemHighWater/hostMemAllocs (test99: objGrowFails must be published as 0 from boot, not
#      omitted until the first failure)
#   5) mtlprobe still passes on NVMTL/NVK (and populates the DMA / map tables)
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
VAC="$ROOT/tmp/nvrml_vacount"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0

diag() {
  ioreg -c NVRMLegacy -l -w 0 2>/dev/null | grep -E '"(objCount|objCap|objHighWater|objGrowFails|objConns|virtCount|virtCap|virtHighWater|virtGrowFails|dmaCount|dmaCap|dmaHighWater|dmaGrowFails|mapCount|mapHighWater|hostMemCount|hostMemHighWater|hostMemAllocs)"' || true
}
num() { printf '%s\n' "$1" | sed -n "s/.*\"$2\" = \([0-9][0-9]*\).*/\1/p" | head -1; }
check_ge() {  # $1 = diag text, $2 key, $3 min, $4 label
  local v; v=$(num "$1" "$2")
  if [ -z "$v" ] || [ "$v" -lt "$3" ]; then echo "FAIL: $4 expected >= $3 (got ${v:-missing})"; fail=1
  else echo "PASS: $4=$v >= $3"; fi
}
check_eq0() {  # $1 = diag text, $2 key, $3 label
  local v; v=$(num "$1" "$2")
  if [ -n "$v" ] && [ "$v" != 0 ]; then echo "FAIL: $3 expected 0 (got $v)"; fail=1
  else echo "PASS: $3=${v:-absent(0)}"; fi
}
check_present0() {  # $1 = diag text, $2 key, $3 label: key must be published (not omitted) and equal 0
  local v; v=$(num "$1" "$2")
  if [ -n "$v" ] && [ "$v" = 0 ]; then echo "PASS: $3=$v (published)"
  else echo "FAIL: $3 expected published 0 (got ${v:-missing})"; fail=1; fi
}

echo "== installed NVRMLegacy =="
shasum -a 256 /Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy || fail=1
if codesign --verify --strict /Library/Extensions/NVRMLegacy.kext; then echo "codesign: ok"; else echo "FAIL: codesign"; fail=1; fi

echo "== vacount 0 (connection open/close; after-free re-alloc with 0xa0300 flags) =="
"$RUN_TIMEOUT" 60 "$VAC" 0 > "$RES/vacount0.txt" 2>&1 || { echo "FAIL: vacount 0 rc=$?"; fail=1; }
cat "$RES/vacount0.txt"
grep -q "after free all: status=0x0" "$RES/vacount0.txt" || { echo "FAIL: vacount 0 after-free alloc not status 0"; fail=1; }
grep -q "^RESULT OK" "$RES/vacount0.txt" || { echo "FAIL: vacount 0 no RESULT OK"; fail=1; }
D0=$(diag); printf '%s\n' "$D0" > "$RES/ioreg-diag-baseline.txt"
LIVE0=$(num "$D0" objCount); CONNS0=$(num "$D0" objConns)
echo "baseline: objCount=${LIVE0:-?} objConns=${CONNS0:-?}"
check_present0 "$D0" objGrowFails "objGrowFails published at boot"

for n in 1500 9000; do
  echo "== vacount $n =="
  "$RUN_TIMEOUT" 300 "$VAC" "$n" > "$RES/vacount$n.txt" 2>&1 || { echo "FAIL: vacount $n rc=$?"; fail=1; }
  cat "$RES/vacount$n.txt"
  grep -q "allocated $n VA objects, first failure at i=0 status=0x0" "$RES/vacount$n.txt" || { echo "FAIL: vacount $n did not allocate $n objects"; fail=1; }
  grep -q "after free all: status=0x0" "$RES/vacount$n.txt" || { echo "FAIL: vacount $n after-free alloc not status 0"; fail=1; }
  grep -q "^RESULT OK" "$RES/vacount$n.txt" || { echo "FAIL: vacount $n no RESULT OK"; fail=1; }
done

echo "== ioreg NVRMLegacy diagnostics after vacount 9000 =="
D=$(diag); printf '%s\n' "$D"
check_ge "$D" objCap 16384 "objCap"
check_ge "$D" objHighWater 9002 "objHighWater"
check_present0 "$D" objGrowFails "objGrowFails"
check_ge "$D" virtCap 16384 "virtCap"
check_ge "$D" virtHighWater 9000 "virtHighWater"
check_eq0 "$D" virtGrowFails "virtGrowFails"
check_eq0 "$D" dmaGrowFails "dmaGrowFails"
# objCount is the service-wide aggregate over all live connections, so other clients (WindowServer/background
# GUI clients) drift while the probe runs (test75: +769 with objConns unchanged). A leaked 9002-record probe
# connection would push objCount to >= 9002 = objHighWater (the per-connection high-water mark), so the robust
# invariant is objCount < objHighWater after close (plus objConns back to the baseline count). Re-read after a
# short settle because IOConnect teardown can complete just after the probe process exits.
LIVE1=$(num "$D" objCount); CONNS1=$(num "$D" objConns); HIGH=$(num "$D" objHighWater)
for _ in 1 2 3 4 5 6 7 8; do
  if [ -n "$LIVE1" ] && [ -n "$HIGH" ] && [ "$LIVE1" -lt "$HIGH" ] && \
     { [ -z "$CONNS0" ] || [ -z "$CONNS1" ] || [ "$CONNS1" -le $((CONNS0 + 2)) ]; }; then break; fi
  sleep 0.25
  D=$(diag); LIVE1=$(num "$D" objCount); CONNS1=$(num "$D" objConns); HIGH=$(num "$D" objHighWater)
done
if [ -n "$LIVE1" ] && [ -n "$HIGH" ] && [ "$LIVE1" -lt "$HIGH" ]; then
  echo "PASS: objCount after close=$LIVE1 < objHighWater=$HIGH (9002-record probe connection dropped; other clients drift vs baseline $LIVE0)"
else
  echo "FAIL: objCount after close is ${LIVE1:-?} (baseline ${LIVE0:-?}, objHighWater ${HIGH:-?}; the 9002 test records were not dropped?)"
  fail=1
fi
if [ -n "$CONNS1" ] && [ -n "$CONNS0" ] && [ "$CONNS1" -le $((CONNS0 + 2)) ]; then
  echo "PASS: objConns after close=$CONNS1 (baseline $CONNS0)"
else echo "FAIL: objConns after close is ${CONNS1:-?} (baseline ${CONNS0:-?})"; fail=1; fi

echo "== hostmem_probe (NVOS02 host import) =="
if [ -x "$ROOT/tmp/hostmem_probe" ]; then
  "$RUN_TIMEOUT" 60 "$ROOT/tmp/hostmem_probe" > "$RES/hostmem_probe.txt" 2>&1 || { echo "FAIL: hostmem_probe rc=$?"; fail=1; }
  cat "$RES/hostmem_probe.txt"
  grep -q "^RESULT OK" "$RES/hostmem_probe.txt" || { echo "FAIL: hostmem_probe did not pass"; fail=1; }
  D1=$(diag)
  check_ge "$D1" hostMemHighWater 2 "hostMemHighWater"
  check_ge "$D1" hostMemAllocs 1 "hostMemAllocs"
else
  echo "FAIL: tmp/hostmem_probe missing"; fail=1
fi

echo "== mtlprobe sanity on new NVRMLegacy =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
  rm -f "$RES/nvmtl-probe.log"
  NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
    "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
  if grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
  D2=$(diag); printf '%s\n' "$D2" > "$RES/ioreg-diag-final.txt"
  check_ge "$D2" dmaCap 256 "dmaCap"
  check_ge "$D2" dmaHighWater 1 "dmaHighWater"
  check_ge "$D2" mapHighWater 1 "mapHighWater"
  check_eq0 "$D2" dmaGrowFails "dmaGrowFails (final)"
else
  echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
