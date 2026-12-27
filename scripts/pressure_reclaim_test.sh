#!/bin/bash
# test165 (s4): VRAM-pressure reclaim of parked cache for Private buffers (NVMTLDriver plugin).
# Release-safe regression for the installed plugin (no build/install/reboot, no sudo, no network, no TCC, no GUI).
#
# Before this change a Private buffer allocation that the soft VRAM gate refused or the RM refused went straight to
# system memory: res3 stable-address buffers (>= 1 MiB) silently fell back to a system-memory sparse backing, and
# plain private buffers (< 1 MiB) were handed to the caller for a system-memory placement. Parked empty image-pool
# blocks (up to 64/192/256 MB per kind) and parked device-local Private buffers in the buffer park were left alone.
# Now the driver frees that parked cache and retries the VRAM allocation once before falling back.
#
# Each case parks cache in the main probe process (three 2048x2048 private RGBA8 textures -> a parked 32 MiB large
# image pool block; a 3 MiB private MTLBuffer -> a parked Private buffer), then a second process fills VRAM with
# private textures until the driver refuses one (each case gets a fresh fill so the card is full when the target is
# created). The main probe then creates its target Private buffer; as soon as the target exists the fill process
# drops its two smallest held textures (<holdfile>.release -> RELEASED -> <holdfile>.released, test166) so the
# tiny device-local submission metadata of the verification blit can be allocated deterministically even when VRAM
# was completely full; the main probe then blits into the target:
#  1) sparse:  2 MiB res3 stable-address buffer -> MUST be reclaimed + retried into VRAM (no REFUSED VRAM fallback)
#  2) plain:   512 KiB ordinary private buffer -> MUST be reclaimed + retried into VRAM (no VRAM-refused placement)
#  3) control_sparse (NVMTL_NO_PRESSURE_RECLAIM=1): 2 MiB res3 -> MUST show no reclaim and the old system-memory
#               fallback marker (proves the test exercises the new path)
#  4) control_plain  (NVMTL_NO_PRESSURE_RECLAIM=1): 512 KiB -> MUST show no reclaim and the old system-memory placement
#  5) no device-lost / fault / panic markers, no new Kernel panic report, and no leftover probe processes
# test167 note: both probe processes run with NVMTL_NO_XPROC_RECLAIM=1 so this script isolates the LOCAL reclaim path;
# the fill process reaching the VRAM wall must not ask the main process to release its parked cache through the
# cross-process notification (scripts/xproc_reclaim_test.sh covers that path with a three-process arrangement).
# A panic/hang leaves auto/state/pressure_reclaim_inflight behind, so the next run refuses the probes instead of looping.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
WORK="$ROOT/tmp/pressure_reclaim_test"
BIN="$WORK/pressure_reclaim_probe"
SRC="$ROOT/scripts/pressure_reclaim_probe.m"
mkdir -p "$RES" "$WORK" "$ROOT/tmp"
fail=0
ok() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
FAULT_RE='channel FAULTED|MMU fault|VK_ERROR_DEVICE_LOST|device lost|fault context|panicked at'
# nvk-reason lines are checked separately: W ... OUT_OF_DEVICE_MEMORY / NV_STATUS 0x51 is the expected RM refusal
# under pressure; any other E/W nvk-reason line is a failure.
fault_scan() { # files...
  local f bad=0
  for f in "$@"; do
    [ -f "$f" ] || continue
    if grep -aEq "$FAULT_RE" "$f"; then grep -aE "$FAULT_RE" "$f" | head -3 | sed 's/^/  /'; bad=1; fi
    if grep -aE 'nvk-reason: [EW] ' "$f" | grep -avqE 'OUT_OF_DEVICE_MEMORY|NV_STATUS 0x51'; then
      grep -aE 'nvk-reason: [EW] ' "$f" | grep -avE 'OUT_OF_DEVICE_MEMORY|NV_STATUS 0x51' | head -3 | sed 's/^/  /'; bad=1
    fi
  done
  return $bad
}

echo "== 1) installed NVMTL plugin + test165 markers =="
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
STR="$RES/pressure_reclaim_plugin_strings.txt"; strings -a "$MB" > "$STR" || true
for pat in "NVMTL_FLAVOR=release" "Microsoft PowerPoint" "NVMTL_NO_PRESSURE_RECLAIM" \
           "vk: pressure reclaim: freed %llu MB (%zu MB parked empty pool blocks, %u parked Private buffers) for a %zu-byte %s" \
           "vk: pressure reclaim: %zu-byte sparse private buffer retried into VRAM after freeing parked cache (%llu MB freed, %u parked buffers)" \
           "vk: pressure reclaim: %zu-byte private buffer retried into VRAM after freeing parked cache (%llu MB freed, %u parked buffers)" \
           "vk: pressure reclaim: %zu-byte sparse private buffer still refused after freeing parked cache (%llu MB, %d) - falling back to system memory" \
           "vk: pressure reclaim: %zu-byte private buffer still refused after freeing parked cache (%llu MB, %d) - falling back to system memory" \
           "vk: reclaimed %llu MB from parked empty pool blocks and %u parked Private buffers for a %llu MB %s image -> %s"; do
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

MARK="$ROOT/auto/state/pressure_reclaim_inflight"
if [ -f "$MARK" ]; then
  bad "previous pressure reclaim probe did not finish (GPU hang or panic?); skipping probes to avoid a loop"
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
  for p in $KPIDS; do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

if [ "$SKIP" = 0 ]; then
  if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
    xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal \
      -o "$BIN" "$SRC" 2> "$WORK/build.err" \
      && codesign -s - -f "$BIN" >/dev/null 2>&1 \
      || { bad "pressure_reclaim_probe build failed (see $WORK/build.err)"; cat "$WORK/build.err" 2>/dev/null | head -5 | sed 's/^/  /'; SKIP=1; }
  fi
fi

# run_case <tag> <sparse|plain> <extra_env or "">
run_case() {
  local tag=$1 mode=$2 extra=$3
  local d="$WORK/$tag"; rm -rf "$d"; mkdir -p "$d"
  local hold="$d/hold"
  RC=99; MAIN_LOG="$d/main.log"; FILL_LOG="$d/fill.log"; D="$d"
  if [ "$SKIP" != 0 ] || [ ! -x "$BIN" ]; then return; fi
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$MAIN_LOG" NVMTL_POOL_IDLE_S=120 NVMTL_NO_XPROC_RECLAIM=1 $extra "$RUN_TIMEOUT" 30 "$BIN" main "$hold" "$mode" \
    > "$d/main.out" 2> "$d/main.err" &
  local mpid=$!
  KPIDS="$KPIDS $mpid"
  local parked=0
  for i in $(seq 1 200); do
    if grep -q '^PARKED' "$d/main.out" 2>/dev/null; then parked=1; break; fi
    kill -0 "$mpid" 2>/dev/null || break
    sleep 0.05
  done
  if [ "$parked" = 1 ]; then
    env NVMTL_LARGE_IMG_POOL=0 NVMTL_IMAGE_POOL=0 NVMTL_NO_XPROC_RECLAIM=1 NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$FILL_LOG" \
      "$BIN" fill 30 "$hold" > "$d/fill.out" 2> "$d/fill.err" &
    local fpid=$!
    KPIDS="$KPIDS $fpid"
    local ready=0
    for i in $(seq 1 800); do
      if grep -q '^FILL_READY' "$d/fill.out" 2>/dev/null; then ready=1; break; fi
      kill -0 "$fpid" 2>/dev/null || break
      sleep 0.05
    done
    if [ "$ready" = 1 ]; then touch "$hold"; else echo "  fill did not reach FILL_READY"; fi
    wait "$mpid"; RC=$?
    kill "$fpid" 2>/dev/null; wait "$fpid" 2>/dev/null
    KPIDS=$(echo "$KPIDS" | sed -E "s/ $mpid//; s/ $fpid//")
  else
    echo "  main probe did not reach PARKED"
    kill "$mpid" 2>/dev/null; wait "$mpid" 2>/dev/null
    KPIDS=$(echo "$KPIDS" | sed -E "s/ $mpid//")
  fi
  cp -f "$d/main.out" "$RES/pressure_reclaim_${tag}_main.out" 2>/dev/null || true
  cp -f "$d/main.err" "$RES/pressure_reclaim_${tag}_main.err" 2>/dev/null || true
  cp -f "$d/main.log" "$RES/pressure_reclaim_${tag}_main.log" 2>/dev/null || true
  cp -f "$d/fill.out" "$RES/pressure_reclaim_${tag}_fill.out" 2>/dev/null || true
  cp -f "$d/fill.err" "$RES/pressure_reclaim_${tag}_fill.err" 2>/dev/null || true
  cp -f "$d/fill.log" "$RES/pressure_reclaim_${tag}_fill.log" 2>/dev/null || true
}

check_common() { # tag rc
  local tag=$1 rc=$2 d="$WORK/$1" good=0 why=""
  [ "$rc" = 0 ] || { good=1; why="rc=$rc"; }
  grep -q '^RESULT OK' "$d/main.out" 2>/dev/null || { good=1; why="$why no-RESULT-OK"; }
  if grep -qE '^FAIL ' "$d/main.out" "$d/main.err" 2>/dev/null; then good=1; why="$why FAIL-line"; fi
  grep -q 'target blit status=4' "$d/main.out" 2>/dev/null || { good=1; why="$why no-completed-blit"; }
  if ! fault_scan "$d/main.out" "$d/main.err" "$d/main.log" "$d/fill.out" "$d/fill.err" "$d/fill.log"; then
    good=1; why="$why fault-marker"
  fi
  if [ "$good" = 0 ]; then ok "$tag probe RESULT OK, target blit completed, no fault markers"; else bad "$tag ($why)"; grep -aE '^FAIL |RESULT|target blit' "$d/main.out" 2>/dev/null | head -3 | sed 's/^/  /'; fi
  # parked cache actually existed in the main process
  grep -aq 'large image pool: 32 MiB block, memory type 0' "$d/main.log" 2>/dev/null \
    && grep -aq 'large image pool: [0-9][0-9]* placed images (16 MB in a 32 MiB block' "$d/main.log" 2>/dev/null \
    && ok "$tag parked a 32 MiB large image pool block" \
    || { bad "$tag did not park a 32 MiB large image pool block"; grep -a 'large image pool' "$d/main.log" 2>/dev/null | head -4 | sed 's/^/  /'; }
  grep -aEq 'buffer park \(park\): 1 parked.*1 held, 3145728 bytes' "$d/main.log" 2>/dev/null \
    && ok "$tag parked the 3 MiB Private buffer" \
    || { bad "$tag did not park the 3 MiB Private buffer"; grep -a 'buffer park' "$d/main.log" 2>/dev/null | head -4 | sed 's/^/  /'; }
  # the fill process actually reached the VRAM wall
  if grep -q '^FILL_READY' "$d/fill.out" 2>/dev/null && grep -aEq 'image: VRAM full|soft VRAM gate' "$d/fill.log" 2>/dev/null; then
    ok "$tag fill process reached the VRAM wall ($(grep -a '^FILL_READY' "$d/fill.out" | tail -1))"
  else
    bad "$tag fill process did not reach the VRAM wall"; tail -2 "$d/fill.out" 2>/dev/null | sed 's/^/  /'; grep -a 'REFUSED\|gate' "$d/fill.log" 2>/dev/null | tail -2 | sed 's/^/  /'
  fi
  if grep -q '^RELEASED' "$d/fill.out" 2>/dev/null; then
    ok "$tag fill released held textures for the verification blit ($(grep -a '^RELEASED' "$d/fill.out" | tail -1))"
  else
    bad "$tag fill did not release held textures for the verification blit"; tail -2 "$d/fill.out" 2>/dev/null | sed 's/^/  /'
  fi
}

echo "== 2) reclaim: 2 MiB sparse res3 Private buffer under VRAM pressure =="
run_case reclaim_sparse sparse ""
echo "  rc=$RC $(grep -aE 'PARKED|created target|target blit|RESULT' "$WORK/reclaim_sparse/main.out" 2>/dev/null | tr '\n' ' ')"
check_common reclaim_sparse "$RC"
L="$WORK/reclaim_sparse/main.log"
if [ -f "$L" ]; then
  /usr/bin/python3 - "$L" <<'PY' && ok "reclaim_sparse: pressure reclaim freed >= 32 MB pool block + parked buffer and retried into VRAM" || bad "reclaim_sparse: pressure reclaim marker missing or wrong"
import re, sys
log = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r"vk: pressure reclaim: freed (\d+) MB \((\d+) MB parked empty pool blocks, (\d+) parked Private buffers\) for a 2097152-byte sparse private buffer", log)
if not m:
    print("  no reclaim marker for the 2 MiB sparse buffer"); sys.exit(1)
total, pool, park = map(int, m.groups())
if pool < 32 or park < 1:
    print("  reclaim counts too small: total=%d pool=%d park=%d" % (total, pool, park)); sys.exit(1)
if "vk: pressure reclaim: 2097152-byte sparse private buffer retried into VRAM after freeing parked cache" not in log:
    print("  retry-into-VRAM marker missing"); sys.exit(1)
if re.search(r"private buffer of 2097152 bytes REFUSED VRAM", log):
    print("  the 2 MiB sparse buffer still logged REFUSED VRAM"); sys.exit(1)
print("  reclaim marker: %s" % m.group(0))
PY
  if grep -aq 'private buffer of 2097152 bytes REFUSED VRAM' "$L"; then bad "reclaim_sparse: target fell back to system memory"; else ok "reclaim_sparse: no system-memory fallback marker for the 2 MiB target"; fi
fi

echo "== 3) reclaim: 512 KiB plain Private buffer under VRAM pressure =="
run_case reclaim_plain plain ""
echo "  rc=$RC $(grep -aE 'PARKED|created target|target blit|RESULT' "$WORK/reclaim_plain/main.out" 2>/dev/null | tr '\n' ' ')"
check_common reclaim_plain "$RC"
L="$WORK/reclaim_plain/main.log"
if [ -f "$L" ]; then
  /usr/bin/python3 - "$L" <<'PY' && ok "reclaim_plain: pressure reclaim freed >= 32 MB pool block + parked buffer and retried into VRAM" || bad "reclaim_plain: pressure reclaim marker missing or wrong"
import re, sys
log = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r"vk: pressure reclaim: freed (\d+) MB \((\d+) MB parked empty pool blocks, (\d+) parked Private buffers\) for a 524288-byte private buffer", log)
if not m:
    print("  no reclaim marker for the 512 KiB plain buffer"); sys.exit(1)
total, pool, park = map(int, m.groups())
if pool < 32 or park < 1:
    print("  reclaim counts too small: total=%d pool=%d park=%d" % (total, pool, park)); sys.exit(1)
if "vk: pressure reclaim: 524288-byte private buffer retried into VRAM after freeing parked cache" not in log:
    print("  retry-into-VRAM marker missing"); sys.exit(1)
if re.search(r"private buffer of 524288 bytes REFUSED VRAM", log):
    print("  the 512 KiB buffer still logged REFUSED VRAM"); sys.exit(1)
print("  reclaim marker: %s" % m.group(0))
PY
  if grep -aq 'newBufferWithLength:524288 private: VRAM refused' "$L"; then bad "reclaim_plain: target fell back to system memory"; else ok "reclaim_plain: no system-memory placement marker for the 512 KiB target"; fi
fi

echo "== 4) control: NVMTL_NO_PRESSURE_RECLAIM=1, 2 MiB sparse (old fallback, no reclaim) =="
run_case control_sparse sparse "NVMTL_NO_PRESSURE_RECLAIM=1"
echo "  rc=$RC $(grep -aE 'PARKED|created target|target blit|RESULT' "$WORK/control_sparse/main.out" 2>/dev/null | tr '\n' ' ')"
check_common control_sparse "$RC"
L="$WORK/control_sparse/main.log"
if [ -f "$L" ]; then
  if grep -aq 'vk: pressure reclaim:' "$L"; then bad "control_sparse: reclaim ran despite NVMTL_NO_PRESSURE_RECLAIM=1"; grep -a 'pressure reclaim' "$L" | head -2 | sed 's/^/  /'; else ok "control_sparse: no pressure reclaim lines with the kill switch"; fi
  if grep -aq 'private buffer of 2097152 bytes REFUSED VRAM' "$L"; then ok "control_sparse: old system-memory fallback marker present"; else bad "control_sparse: expected REFUSED VRAM fallback marker for the 2 MiB target"; grep -a 'private buffer' "$L" | head -3 | sed 's/^/  /'; fi
fi

echo "== 5) control: NVMTL_NO_PRESSURE_RECLAIM=1, 512 KiB plain (old placement, no reclaim) =="
run_case control_plain plain "NVMTL_NO_PRESSURE_RECLAIM=1"
echo "  rc=$RC $(grep -aE 'PARKED|created target|target blit|RESULT' "$WORK/control_plain/main.out" 2>/dev/null | tr '\n' ' ')"
check_common control_plain "$RC"
L="$WORK/control_plain/main.log"
if [ -f "$L" ]; then
  if grep -aq 'vk: pressure reclaim:' "$L"; then bad "control_plain: reclaim ran despite NVMTL_NO_PRESSURE_RECLAIM=1"; grep -a 'pressure reclaim' "$L" | head -2 | sed 's/^/  /'; else ok "control_plain: no pressure reclaim lines with the kill switch"; fi
  if grep -aq 'private buffer of 524288 bytes REFUSED VRAM' "$L"; then ok "control_plain: old VRAM-refused marker present"; else bad "control_plain: expected REFUSED VRAM marker for the 512 KiB target"; grep -a 'private buffer' "$L" | head -3 | sed 's/^/  /'; fi
  if grep -aq 'newBufferWithLength:524288 private: VRAM refused' "$L"; then ok "control_plain: old system-memory placement marker present"; else bad "control_plain: expected newBufferWithLength private VRAM-refused placement marker"; fi
fi

echo "== 6) session safety =="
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
if pgrep -f "$BIN" >/dev/null 2>&1; then bad "a pressure_reclaim_probe process is still running"; pgrep -lf "$BIN" | sed 's/^/  /'; else ok "no leftover pressure_reclaim_probe process"; fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
