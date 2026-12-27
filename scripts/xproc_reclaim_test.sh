#!/bin/bash
# test167 (s4): cross-process VRAM-pressure reclaim of parked cache (NVMTLDriver plugin).
# Release-safe regression for the installed plugin (no build/install/reboot, no sudo, no network, no TCC, no GUI).
#
# Before this change, when a process hit the VRAM wall and had no parked cache of its own, an allocation either
# fell back to system memory (res3 sparse buffer / plain Private buffer placement) or failed (images), even while
# another NVMTL process (e.g. an idle app) was sitting on hundreds of MB of parked empty pool blocks and parked
# Private buffers in its buffer park. Now the allocating process broadcasts a Darwin notification
# (com.nullmoth.nvmtl.vram.pressure); every other NVMTL process frees its parked cache and acknowledges on
# ...pressure.ack with the freed byte count, and the allocating process retries once into VRAM.
#
# Three processes per case (the target process must create its Metal/Vulkan device BEFORE VRAM is full, because
# vkCreateDevice itself allocates 192 KiB of device-local memory):
#   target  (device created early, waits for <go>)        - waits for <go>, creates the Private buffer target
#                                                           (sparse: 2 MiB res3 stable-address; plain: 512 KiB),
#                                                           waits for <blit>, then blits into it
#   park    (waits for <exit>)                            - holds a parked 32 MiB large-image-pool block plus a
#                                                           parked 3 MiB Private buffer in the buffer park
#   fill    (NVMTL_LARGE_IMG_POOL=0 NVMTL_IMAGE_POOL=0    - fills VRAM with private textures up to the wall and
#            NVMTL_NO_XPROC_RECLAIM=1)                       holds them; <hold>.release drops its two smallest
#                                                           textures (RELEASED) so the verification blit has
#                                                           device-local submission metadata even when VRAM was full
# Cases:
#  1) sparse (NVMTL_XPROC_RECLAIM default): target 2 MiB res3 -> the park process frees 35 MB (32 MB pool block +
#     1 parked Private buffer) through the cross-process notification; target retries into VRAM, no REFUSED marker.
#  2) plain  (default): target 512 KiB -> same cross-process reclaim and retry into VRAM, no fallback marker.
#  3) control_sparse (NVMTL_NO_XPROC_RECLAIM=1 in park + target): no notification handling, no cross-process lines,
#     target shows the old res3 system-memory fallback (proves the test exercises the new path).
#  4) control_plain  (NVMTL_NO_XPROC_RECLAIM=1): no cross-process lines, old VRAM-refused fallback markers.
#  5) no device-lost / fault / panic markers, no new Kernel panic report, no leftover probe processes.
# A panic/hang leaves auto/state/xproc_reclaim_inflight behind, so the next run refuses the probes instead of looping.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
WORK="$ROOT/tmp/xproc_reclaim_test"
BIN="$WORK/pressure_reclaim_probe"
SRC="$ROOT/scripts/pressure_reclaim_probe.m"
mkdir -p "$RES" "$WORK" "$ROOT/tmp"
fail=0
ok() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
FAULT_RE='channel FAULTED|MMU fault|VK_ERROR_DEVICE_LOST|device lost|fault context|panicked at'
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

echo "== 1) installed NVMTL plugin + test167 markers =="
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
STR="$RES/xproc_reclaim_plugin_strings.txt"; strings -a "$MB" > "$STR" || true
for pat in "NVMTL_FLAVOR=release" "Microsoft PowerPoint" "NVMTL_NO_XPROC_RECLAIM" "NVMTL_XPROC_WAIT_MS" "NVMTL_XPROC_COOLDOWN_MS" \
           "vk: cross-process pressure reclaim: ON (Darwin notifications %s + .ack; a process at the VRAM wall asks other NVMTL processes for their parked cache; wait %llu ms, cooldown %llu ms; NVMTL_NO_XPROC_RECLAIM=1 turns it off)" \
           "vk: cross-process pressure reclaim: OFF (NVMTL_NO_XPROC_RECLAIM=1 or NVMTL_NO_PRESSURE_RECLAIM=1)" \
           "vk: cross-process pressure reclaim: another NVMTL process is at the VRAM wall - freed %llu MB (%zu MB parked empty pool blocks, %u parked Private buffers)" \
           "vk: cross-process pressure reclaim: signaled other NVMTL processes; freed %llu MB in another process after %llu ms for a %zu-byte %s" \
           "vk: pressure reclaim: %zu-byte sparse private buffer retried into VRAM after freeing parked cache (%llu MB freed, %u parked buffers)" \
           "vk: pressure reclaim: %zu-byte private buffer retried into VRAM after freeing parked cache (%llu MB freed, %u parked buffers)"; do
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

MARK="$ROOT/auto/state/xproc_reclaim_inflight"
if [ -f "$MARK" ]; then
  bad "previous xproc reclaim probe did not finish (GPU hang or panic?); skipping probes to avoid a loop"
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
  pkill -f "$BIN" 2>/dev/null || true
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

wait_file_line() { # file pattern max_tenths proc
  local f=$1 pat=$2 n=$3 p=$4 i
  for i in $(seq 1 "$n"); do
    grep -q "$pat" "$f" 2>/dev/null && return 0
    if [ -n "$p" ] && ! kill -0 "$p" 2>/dev/null; then return 1; fi
    sleep 0.05
  done
  return 1
}

# run_case <tag> <sparse|plain> <extra_env_for park+target>
run_case() {
  local tag=$1 mode=$2 extra=$3
  local d="$WORK/$tag"; rm -rf "$d"; mkdir -p "$d"
  local hold="$d/hold" go="$d/go" blit="$d/blit" pexit="$d/park.exit"
  TARGET_RC=99; CREATED=0; FILL_RELEASED=0
  if [ "$SKIP" != 0 ] || [ ! -x "$BIN" ]; then return; fi
  # 1) target process creates its Metal/Vulkan device while VRAM is still free, then waits for <go>
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$d/target.log" NVMTL_POOL_IDLE_S=120 $extra "$RUN_TIMEOUT" 90 \
    "$BIN" target "$go" "$blit" "$mode" > "$d/target.out" 2> "$d/target.err" &
  local tpid=$!; KPIDS="$KPIDS $tpid"
  local ready=0
  wait_file_line "$d/target.out" '^device:' 200 "$tpid" && ready=1
  # 2) park process holds parked cache (32 MiB large-image-pool block + 3 MiB parked Private buffer)
  env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$d/park.log" NVMTL_POOL_IDLE_S=120 $extra "$RUN_TIMEOUT" 90 \
    "$BIN" park "$pexit" > "$d/park.out" 2> "$d/park.err" &
  local ppid=$!; KPIDS="$KPIDS $ppid"
  local parked=0
  wait_file_line "$d/park.out" '^PARKED' 400 "$ppid" && parked=1
  # 3) fill process fills VRAM up to the wall and holds it; cross-process disabled so its own wall refusals stay local
  env NVMTL_LARGE_IMG_POOL=0 NVMTL_IMAGE_POOL=0 NVMTL_NO_XPROC_RECLAIM=1 NVMTL_PROCESS_ENV=1 \
    NVMTL_LOG_PATH="$d/fill.log" "$BIN" fill 30 "$hold" > "$d/fill.out" 2> "$d/fill.err" &
  local fpid=$!; KPIDS="$KPIDS $fpid"
  local fillready=0
  wait_file_line "$d/fill.out" '^FILL_READY' 800 "$fpid" && fillready=1
  if [ "$ready" = 1 ] && [ "$parked" = 1 ] && [ "$fillready" = 1 ]; then
    touch "$go"
    wait_file_line "$d/target.out" '^created target' 400 "$tpid" && CREATED=1
    # release two small fill textures so the verification blit's 64 KiB device-local metadata is deterministic
    touch "$hold.release"
    for _ in $(seq 1 400); do [ -f "$hold.released" ] && { FILL_RELEASED=1; break; }; sleep 0.05; done
    touch "$blit"
  else
    echo "  setup incomplete: target_ready=$ready park=$parked fill=$fillready"
  fi
  wait "$tpid"; TARGET_RC=$?
  touch "$pexit"
  for _ in $(seq 1 100); do kill -0 "$ppid" 2>/dev/null || break; sleep 0.05; done
  kill "$ppid" 2>/dev/null || true
  kill "$fpid" 2>/dev/null || true
  for _ in $(seq 1 40); do kill -0 "$fpid" 2>/dev/null || break; sleep 0.05; done
  wait "$tpid" 2>/dev/null || true; wait "$ppid" 2>/dev/null || true; wait "$fpid" 2>/dev/null || true
  sleep 0.2   # let the killed fill process's RM frees land before the next case starts
  KPIDS=$(echo "$KPIDS" | sed -E "s/ $tpid//; s/ $ppid//; s/ $fpid//")
  for kind in park fill target; do
    for ext in out err log; do
      cp -f "$d/$kind.$ext" "$RES/xproc_reclaim_${tag}_${kind}.$ext" 2>/dev/null || true
    done
  done
}

check_common() { # tag
  local tag=$1 d="$WORK/$1" good=0 why=""
  [ "$TARGET_RC" = 0 ] || { good=1; why="rc=$TARGET_RC"; }
  grep -q '^RESULT OK' "$d/target.out" 2>/dev/null || { good=1; why="$why no-RESULT-OK"; }
  if grep -qE '^FAIL ' "$d/target.out" "$d/park.out" "$d/fill.out" "$d/target.err" "$d/park.err" "$d/fill.err" 2>/dev/null; then good=1; why="$why FAIL-line"; fi
  grep -q 'target blit status=4' "$d/target.out" 2>/dev/null || { good=1; why="$why no-completed-blit"; }
  if ! fault_scan "$d/target.out" "$d/target.err" "$d/target.log" "$d/park.out" "$d/park.err" "$d/park.log" \
                  "$d/fill.out" "$d/fill.err" "$d/fill.log"; then good=1; why="$why fault-marker"; fi
  if [ "$good" = 0 ]; then ok "$tag probe RESULT OK, target blit completed, no fault markers"; else bad "$tag ($why)"; grep -aE '^FAIL |RESULT|target blit' "$d/target.out" 2>/dev/null | head -3 | sed 's/^/  /'; fi
  grep -aq 'large image pool: 32 MiB block, memory type 0' "$d/park.log" 2>/dev/null \
    && grep -aq 'large image pool: [0-9][0-9]* placed images (16 MB in a 32 MiB block' "$d/park.log" 2>/dev/null \
    && ok "$tag park process parked a 32 MiB large image pool block" \
    || { bad "$tag park process did not park a 32 MiB large image pool block"; grep -a 'large image pool' "$d/park.log" 2>/dev/null | head -4 | sed 's/^/  /'; }
  grep -aEq 'buffer park \(park\): 1 parked.*1 held, 3145728 bytes' "$d/park.log" 2>/dev/null \
    && ok "$tag park process parked the 3 MiB Private buffer" \
    || { bad "$tag park process did not park the 3 MiB Private buffer"; grep -a 'buffer park' "$d/park.log" 2>/dev/null | head -4 | sed 's/^/  /'; }
  if grep -q '^FILL_READY' "$d/fill.out" 2>/dev/null && grep -aEq 'image: VRAM full|soft VRAM gate' "$d/fill.log" 2>/dev/null; then
    ok "$tag fill process reached the VRAM wall ($(grep -a '^FILL_READY' "$d/fill.out" | tail -1))"
  else
    bad "$tag fill process did not reach the VRAM wall"; tail -2 "$d/fill.out" 2>/dev/null | sed 's/^/  /'; grep -a 'REFUSED\|gate' "$d/fill.log" 2>/dev/null | tail -2 | sed 's/^/  /'
  fi
  if [ "$FILL_RELEASED" = 1 ] && grep -q '^RELEASED' "$d/fill.out" 2>/dev/null; then
    ok "$tag fill released held textures for the verification blit ($(grep -a '^RELEASED' "$d/fill.out" | tail -1))"
  else
    bad "$tag fill did not release held textures for the verification blit"; tail -2 "$d/fill.out" 2>/dev/null | sed 's/^/  /'
  fi
}

check_reclaim() { # tag size sparse|plain
  local tag=$1 size=$2 kind=$3 d="$WORK/$1"
  /usr/bin/python3 - "$d/target.log" "$d/park.log" "$size" "$kind" <<'PY' && ok "$tag cross-process reclaim: park freed >=35 MB, target saw ack and retried into VRAM" || bad "$tag cross-process reclaim markers missing or wrong"
import re, sys
tlog = open(sys.argv[1], encoding="utf-8", errors="replace").read()
plog = open(sys.argv[2], encoding="utf-8", errors="replace").read()
size, kind = sys.argv[3], sys.argv[4]
# The plugin logs the sparse (res3) buffer path as "sparse private buffer" and the plain path as "private buffer".
label = "sparse private buffer" if kind == "sparse" else "private buffer"
ok = True
def err(msg):
    global ok
    print("  " + msg); ok = False
if "vk: cross-process pressure reclaim: ON (Darwin notifications" not in tlog:
    err("target log has no cross-process ON marker")
m = re.search(r"vk: cross-process pressure reclaim: signaled other NVMTL processes; freed (\d+) MB in another process after (\d+) ms for a " + size + r"-byte " + re.escape(label), tlog)
if not m:
    err("target log has no cross-process signal/ack marker for the %s-byte %s buffer" % (size, kind))
elif int(m.group(1)) < 1:
    err("target cross-process ack freed %s MB (expected >= 1)" % m.group(1))
if re.search(r"vk: pressure reclaim: freed \d+ MB \(", tlog):
    err("target log shows a LOCAL reclaim (parked cache should belong to the park process)")
retry = ("vk: pressure reclaim: %s-byte %s retried into VRAM after freeing parked cache" % (size, label))
if retry not in tlog:
    err("target retry-into-VRAM marker missing: " + retry)
if re.search(r"private buffer of " + size + r" bytes REFUSED VRAM", tlog):
    err("target still logged REFUSED VRAM for the %s-byte buffer" % size)
pm = re.search(r"vk: cross-process pressure reclaim: another NVMTL process is at the VRAM wall - freed (\d+) MB \((\d+) MB parked empty pool blocks, (\d+) parked Private buffers\)", plog)
if not pm:
    err("park log has no cross-process request/reclaim marker")
else:
    total, pool, park = map(int, pm.groups())
    if total < 35 or pool < 32 or park < 1:
        err("park reclaim counts too small: total=%d pool=%d park=%d" % (total, pool, park))
    else:
        print("  park receiver: %s" % pm.group(0))
if "buffer park: VRAM wall refused - drained 1 parked Private buffers" not in plog:
    err("park log has no buffer-park drain marker")
if not ok: sys.exit(1)
PY
}

check_control() { # tag size sparse|plain
  local tag=$1 size=$2 kind=$3 d="$WORK/$1"
  if grep -aq 'vk: cross-process pressure reclaim: signaled other NVMTL processes' "$d/target.log" 2>/dev/null \
     || grep -aq 'vk: cross-process pressure reclaim: another NVMTL process is at the VRAM wall' "$d/park.log" 2>/dev/null; then
    bad "$tag control: cross-process reclaim ran despite NVMTL_NO_XPROC_RECLAIM=1"; grep -a 'cross-process pressure reclaim:' "$d/target.log" "$d/park.log" 2>/dev/null | head -3 | sed 's/^/  /'
  else
    ok "$tag control: no cross-process reclaim with the kill switch"
  fi
  grep -aq 'vk: cross-process pressure reclaim: OFF (NVMTL_NO_XPROC_RECLAIM=1 or NVMTL_NO_PRESSURE_RECLAIM=1)' "$d/target.log" 2>/dev/null \
    && ok "$tag control: target logged the cross-process OFF marker" \
    || bad "$tag control: target did not log the cross-process OFF marker"
  if grep -aq 'retried into VRAM after freeing parked cache' "$d/target.log" 2>/dev/null; then
    bad "$tag control: target logged a retry-into-VRAM marker"
  else
    ok "$tag control: no retry-into-VRAM marker"
  fi
  if grep -aq "private buffer of $size bytes REFUSED VRAM" "$d/target.log" 2>/dev/null; then
    ok "$tag control: old system-memory fallback marker present"
  else
    bad "$tag control: expected REFUSED VRAM fallback marker for the $size-byte target"; grep -a 'private buffer' "$d/target.log" 2>/dev/null | head -3 | sed 's/^/  /'
  fi
  if [ "$kind" = plain ]; then
    if grep -aq 'newBufferWithLength:524288 private: VRAM refused' "$d/target.log" 2>/dev/null; then
      ok "$tag control: old system-memory placement marker present"
    else
      bad "$tag control: expected newBufferWithLength private VRAM-refused placement marker"
    fi
  fi
}

echo "== 2) cross-process reclaim: 2 MiB sparse res3 Private buffer in another process =="
run_case xproc_sparse sparse ""
echo "  rc=$TARGET_RC $(grep -aE 'PARKED|created target|target blit|RESULT' "$WORK/xproc_sparse/target.out" 2>/dev/null | tr '\n' ' ')"
check_common xproc_sparse
check_reclaim xproc_sparse 2097152 sparse

echo "== 3) cross-process reclaim: 512 KiB plain Private buffer in another process =="
run_case xproc_plain plain ""
echo "  rc=$TARGET_RC $(grep -aE 'PARKED|created target|target blit|RESULT' "$WORK/xproc_plain/target.out" 2>/dev/null | tr '\n' ' ')"
check_common xproc_plain
check_reclaim xproc_plain 524288 plain

echo "== 4) control: NVMTL_NO_XPROC_RECLAIM=1, 2 MiB sparse (old fallback, no cross-process reclaim) =="
run_case control_sparse sparse "NVMTL_NO_XPROC_RECLAIM=1"
echo "  rc=$TARGET_RC $(grep -aE 'created target|target blit|RESULT' "$WORK/control_sparse/target.out" 2>/dev/null | tr '\n' ' ')"
check_common control_sparse
check_control control_sparse 2097152 sparse

echo "== 5) control: NVMTL_NO_XPROC_RECLAIM=1, 512 KiB plain (old placement, no cross-process reclaim) =="
run_case control_plain plain "NVMTL_NO_XPROC_RECLAIM=1"
echo "  rc=$TARGET_RC $(grep -aE 'created target|target blit|RESULT' "$WORK/control_plain/target.out" 2>/dev/null | tr '\n' ' ')"
check_common control_plain
check_control control_plain 524288 plain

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
