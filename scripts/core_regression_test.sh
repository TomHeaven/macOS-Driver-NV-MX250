#!/bin/bash
# test98: session-safe core regression for the installed known-good NVRM/NVMTL stack (test99: match the
# staged NVRMLegacy build when present and require objGrowFails published as 0 from boot).
# Release-safe, test-only: no build/install/reboot, no sudo, no network, no TCC, no GUI automation.
# It never kills, relaunches or otherwise touches running applications (PowerPoint / settings app may be open),
# so it can be used for unattended sanity checks while the desktop is in use. The GUI/PowerPoint suites
# (deck45_regression_test.sh, image_pool_test.sh, video/*) remain the end-to-end user-path regressions.
#
#   1) installed NVRMLegacy / NVAccel / NVK / NVMTLDriver match auto/known-good/latest/manifest.sha256
#      (when the current job staged a new NVRMLegacy, NVK or plugin build, the installed binary is
#      matched against auto/staging/kexts/NVRMLegacy.sha256, auto/staging/nvmtl/libvulkan_nouveau.dylib
#      or auto/staging/plugin/NVMTLDriver.sha256 instead - the manifest still holds the pre-install binary);
#      NVRMLegacy + NVAccel + plugin bundle verify with codesign; NVMTLDriver carries the release flavor,
#      the PowerPoint schedule-policy rule and the image-pool / fusion / async-upload markers.
#   2) live driver state: debug.nvaccel_headless=1; the NVRMLegacy ioreg node publishes its table diagnostics;
#      ctxStatus/chanStatus/tsgStatus/memStatus/vaStatus/cdV0/cdV1/virtGrowFails/dmaGrowFails/hostRoRmErr/
#      hostRoOutErr are 0 and objGrowFails is published as 0 from boot (test99); test163: the map/host-import tables
#      grow on demand from kMapInit(1024)/kHostInit(256) up to kMaxMaps(16384)/kMaxHostMem(4096), with mapCap/
#      hostMemCap/mapLimitHits/hostMemLimitHits/mapGrowFails/hostMemGrowFails published from boot and 0; mapCount <=
#      mapCap and hostMemCount <= hostMemCap; no Kernel-*.panic report is newer than the current boot.
#   3) probes (outputs in $RES/core_*): hostmem_probe (NVOS02 host import), mtlprobe (compute fill + render
#      clear/blit readback + IOSurface system-memory readback), nvmtltest (bytesNoCopy zero-copy, VA cache /
#      copy-engine DMA, surface-in async + deferred, blit->surface fusion) - all RESULT OK and no
#      device lost / channel FAULTED / MMU fault / VRAM refusal / spill markers.
#   4) leak check: after the probes exit, NVRMLegacy objConns returns to baseline (+<=1) and
#      objCount/mapCount/hostMemCount/virtCount/dmaCount return within +16 of the pre-probe baseline;
#      growFails and the status keys stay 0.
#   5) session safety: any Microsoft PowerPoint process present before the run is still alive afterwards;
#      no new PowerPoint/probe crash report (.ips) or panic appears during the run.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
mkdir -p "$RES"
fail=0
chk() { # $1 = test result (0 ok), $2 = message
  if [ "$1" = 0 ]; then echo "PASS: $2"; else echo "FAIL: $2"; fail=1; fi
}
num() { printf '%s\n' "$1" | sed -n "s/.*\"$2\" = \([0-9][0-9]*\).*/\1/p" | head -1; }
diag() { ioreg -r -c NVRMLegacy -l -w 0 2>/dev/null | grep -E '"(objCount|objCap|objHighWater|objGrowFails|objConns|virtCount|virtCap|virtHighWater|virtGrowFails|dmaCount|dmaCap|dmaHighWater|dmaGrowFails|mapCount|mapCap|mapHighWater|hostMemCount|hostMemCap|hostMemHighWater|hostMemAllocs|mapLimitHits|hostMemLimitHits|mapGrowFails|hostMemGrowFails|hostRoImports|hostRoCopies|hostRoRmErr|hostRoOutErr|ctxStatus|chanStatus|tsgStatus|memStatus|vaStatus|cdV0|cdV1)"' || true
}

echo "== 1) installed artifacts vs known-good manifest =="
/usr/bin/python3 - "$ROOT" <<'PY'
import hashlib, os, re, sys
root = sys.argv[1]
man = open(os.path.join(root, "auto/known-good/latest/manifest.sha256"), encoding="utf-8").read()
want = {}
for line in man.splitlines():
    m = re.match(r"^([0-9a-f]{64})\s+\*?(\S+)$", line.strip())
    if m:
        want[m.group(2).lstrip("./")] = m.group(1)
staged = ""
try:
    staged = open(os.path.join(root, "auto/staging/kexts/NVRMLegacy.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged = ""
if not re.match(r"^[0-9a-f]{64}$", staged or ""):
    staged = ""
staged_plugin = ""
try:
    staged_plugin = open(os.path.join(root, "auto/staging/plugin/NVMTLDriver.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged_plugin = ""
if not re.match(r"^[0-9a-f]{64}$", staged_plugin or ""):
    staged_plugin = ""
staged_accel = ""
try:
    staged_accel = open(os.path.join(root, "auto/staging/kexts/NVAccel.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged_accel = ""
if not re.match(r"^[0-9a-f]{64}$", staged_accel or ""):
    staged_accel = ""
staged_nvk = ""
try:
    staged_nvk = hashlib.sha256(open(os.path.join(root, "auto/staging/nvmtl/libvulkan_nouveau.dylib"), "rb").read()).hexdigest()
except OSError:
    staged_nvk = ""
items = [
    ("Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy", "/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy"),
    ("Extensions/NVAccel.kext/Contents/MacOS/NVAccel", "/Library/Extensions/NVAccel.kext/Contents/MacOS/NVAccel"),
    ("GPUBundles/nvmtl/libvulkan_nouveau.dylib", "/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib"),
    ("GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver", "/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"),
]
fail = 0
for rel, path in items:
    exp = want.get(rel)
    src = "known-good manifest"
    if rel == "Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy" and staged:
        exp = staged; src = "staged build"
    elif rel == "Extensions/NVAccel.kext/Contents/MacOS/NVAccel" and staged_accel:
        exp = staged_accel; src = "staged build"
    elif rel == "GPUBundles/nvmtl/libvulkan_nouveau.dylib" and staged_nvk:
        exp = staged_nvk; src = "staged NVK build"
    elif rel == "GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" and staged_plugin:
        exp = staged_plugin; src = "staged plugin build"
    if not exp:
        print("FAIL: manifest missing " + rel); fail = 1; continue
    try:
        h = hashlib.sha256(open(path, "rb").read()).hexdigest()
    except OSError as e:
        print("FAIL: cannot hash %s: %s" % (path, e)); fail = 1; continue
    if h == exp:
        print("PASS: installed %s matches %s (%s...)" % (os.path.basename(path), src, h[:12]))
    else:
        print("FAIL: installed %s sha %s != %s %s" % (os.path.basename(path), h[:12], src, exp[:12])); fail = 1
sys.exit(fail)
PY
chk $? "installed NVRMLegacy/NVAccel/NVK/NVMTLDriver match known-good manifest (or staged build)"

for k in /Library/Extensions/NVRMLegacy.kext /Library/Extensions/NVAccel.kext /Library/GPUBundles/NVMTLDriver.bundle; do
  if codesign --verify --strict "$k" >/dev/null 2>&1; then chk 0 "codesign: $(basename "$k")"; else chk 1 "codesign: $(basename "$k")"; fi
done
P=/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver
PSTR=$(strings -a "$P" 2>/dev/null)
miss=""
for pat in "NVMTL_FLAVOR=release" "Microsoft PowerPoint" \
           "vk: optimal image pool ON" "vk: large image pool ON" "vk: multisample image pool ON" \
           "G13 blit->surface readback fusion" "surface upload async (imported pages)"; do
  case "$PSTR" in *"$pat"*) : ;; *) miss="$miss [$pat]";; esac
done
if [ -z "$miss" ]; then chk 0 "NVMTLDriver release + schedule-policy + pool/fusion/async markers present"
else chk 1 "NVMTLDriver markers missing:$miss"; fi

echo "== 2) live driver state =="
HL=$(sysctl -n debug.nvaccel_headless 2>/dev/null || echo "")
if [ "$HL" = "1" ]; then chk 0 "debug.nvaccel_headless=1"; else chk 1 "debug.nvaccel_headless=${HL:-missing}"; fi

BOOT=$(sysctl -n kern.boottime 2>/dev/null | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
if [ -n "$BOOT" ]; then
  newpanic=0
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f (mtime $m > boot $BOOT)"; fi
  done
  chk "$newpanic" "no Kernel-*.panic report newer than the current boot"
else
  chk 1 "cannot read kern.boottime"
fi

D0=$(diag); printf '%s\n' "$D0" > "$RES/core_ioreg_before.txt"
if [ -z "$D0" ]; then
  chk 1 "NVRMLegacy ioreg node not found"
else
  chk 0 "NVRMLegacy ioreg node present"
fi
miss_keys=""
for key in objCount objCap objHighWater objConns virtCount virtCap virtHighWater dmaCount dmaCap dmaHighWater mapCount mapCap mapHighWater hostMemCount hostMemCap hostMemHighWater hostMemAllocs mapLimitHits hostMemLimitHits mapGrowFails hostMemGrowFails; do
  v=$(num "$D0" "$key")
  if [ -z "$v" ]; then miss_keys="$miss_keys $key"; fi
done
if [ -z "$miss_keys" ]; then chk 0 "NVRMLegacy table diagnostics published"; else chk 1 "NVRMLegacy ioreg keys missing:$miss_keys"; fi
for key in ctxStatus chanStatus tsgStatus memStatus vaStatus cdV0 cdV1 objGrowFails virtGrowFails dmaGrowFails mapGrowFails hostMemGrowFails mapLimitHits hostMemLimitHits hostRoRmErr hostRoOutErr; do
  v=$(num "$D0" "$key")
  # test99: every counter, including objGrowFails, is published as 0 from boot (test163 adds the map/host table keys).
  if [ "$v" = "0" ]; then
    chk 0 "ioreg $key=0"
  else
    chk 1 "ioreg $key=${v:-missing} (expected 0)"
  fi
done
MC=$(num "$D0" mapCount); HM=$(num "$D0" hostMemCount)
MCAP=$(num "$D0" mapCap); HCAP=$(num "$D0" hostMemCap)
# test163: on-demand tables start at kMapInit=1024 / kHostInit=256 and double on demand up to kMaxMaps=16384 /
# kMaxHostMem=4096; occupancy can never exceed the current capacity.
if [ -n "$MCAP" ] && [ "$MCAP" -ge 1024 ] && [ "$MCAP" -le 16384 ] && [ $((MCAP & (MCAP - 1))) = 0 ]; then chk 0 "mapCap=${MCAP} in [kMapInit 1024, kMaxMaps 16384] (power of two)"; else chk 1 "mapCap=${MCAP:-?} outside 1024..16384"; fi
if [ -n "$HCAP" ] && [ "$HCAP" -ge 256 ] && [ "$HCAP" -le 4096 ] && [ $((HCAP & (HCAP - 1))) = 0 ]; then chk 0 "hostMemCap=${HCAP} in [kHostInit 256, kMaxHostMem 4096] (power of two)"; else chk 1 "hostMemCap=${HCAP:-?} outside 256..4096"; fi
if [ -n "$MC" ] && [ -n "$MCAP" ] && [ "$MC" -le "$MCAP" ]; then chk 0 "mapCount=${MC} <= mapCap ${MCAP} <= kMaxMaps 16384"; else chk 1 "mapCount=${MC:-?} exceeds mapCap ${MCAP:-?}"; fi
if [ -n "$HM" ] && [ -n "$HCAP" ] && [ "$HM" -le "$HCAP" ]; then chk 0 "hostMemCount=${HM} <= hostMemCap ${HCAP} <= kMaxHostMem 4096"; else chk 1 "hostMemCount=${HM:-?} exceeds hostMemCap ${HCAP:-?}"; fi
echo "  tables: $(printf '%s\n' "$D0" | tr -d ' "' | tr '\n' ' ')"

BASE_OBJ=$(num "$D0" objCount); BASE_CONN=$(num "$D0" objConns)
BASE_MAP=$(num "$D0" mapCount); BASE_HM=$(num "$D0" hostMemCount)
BASE_VIRT=$(num "$D0" virtCount); BASE_DMA=$(num "$D0" dmaCount)

echo "== session safety snapshot =="
PPT_PIDS=$(pgrep -x "Microsoft PowerPoint" 2>/dev/null | sort | tr '\n' ' ')
echo "  PowerPoint pids before: ${PPT_PIDS:-none}"
DR="$HOME/Library/Logs/DiagnosticReports"
ls "$DR" 2>/dev/null | sort > "$RES/core_ips_before.txt"

echo "== 3) probes =="
MARK="$ROOT/auto/state/core_regression_inflight"
if [ -f "$MARK" ]; then
  echo "FAIL: previous core regression probe did not complete (GPU hang or panic?); skipping probes to avoid a panic loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1; SKIP_PROBES=1
else
  echo "attempt $(date '+%F %T')" > "$MARK"; SKIP_PROBES=0
fi

FAULT_RE="device lost|channel FAULTED|MMU fault|NVK_DEVICE_LOST|REFUSED VRAM|SPILLED to system memory|image create FAILED"
scan_faults() { # $1 = label, rest = files
  local label="$1"; shift
  local hit
  hit=$(grep -E -H "$FAULT_RE" "$@" 2>/dev/null | head -5)
  if [ -z "$hit" ]; then chk 0 "$label: no device-lost/fault/VRAM-refusal markers"; else echo "  $hit" | sed 's/^/  /'; chk 1 "$label: fault markers found"; fi
}

if [ "$SKIP_PROBES" = 0 ]; then
  OK_FLOW=1
  if [ -x "$ROOT/tmp/hostmem_probe" ]; then
    "$RUN_TIMEOUT" 60 "$ROOT/tmp/hostmem_probe" > "$RES/core_hostmem_probe.txt" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && grep -q "^RESULT OK" "$RES/core_hostmem_probe.txt"; then chk 0 "hostmem_probe: RESULT OK"; else chk 1 "hostmem_probe rc=$rc or no RESULT OK"; OK_FLOW=0; fi
    if grep -q "iter 2: NVOS02 host import -> status 0x0" "$RES/core_hostmem_probe.txt"; then chk 0 "hostmem_probe: 3 NVOS02 host import/free cycles status 0x0"; else chk 1 "hostmem_probe: NVOS02 cycles missing/refused"; OK_FLOW=0; fi
    scan_faults "hostmem_probe" "$RES/core_hostmem_probe.txt"
  else
    chk 1 "tmp/hostmem_probe missing"; OK_FLOW=0
  fi

  if [ -x "$ROOT/tmp/mtlprobe" ]; then
    rm -f "$RES/core_mtlprobe.log"
    NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/core_mtlprobe.log" \
      "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "$RES/core_mtlprobe.txt" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && grep -q "RESULT OK" "$RES/core_mtlprobe.txt"; then chk 0 "mtlprobe: RESULT OK"; else chk 1 "mtlprobe rc=$rc or no RESULT OK"; OK_FLOW=0; fi
    for line in "PASS compute fill" "PASS render clear + blit readback" "PASS IOSurface-backed texture clear visible in system memory"; do
      if grep -qF "$line" "$RES/core_mtlprobe.txt"; then chk 0 "mtlprobe: $line"; else chk 1 "mtlprobe: missing '$line'"; OK_FLOW=0; fi
    done
    scan_faults "mtlprobe" "$RES/core_mtlprobe.txt" "$RES/core_mtlprobe.log"
  else
    chk 1 "tmp/mtlprobe missing"; OK_FLOW=0
  fi

  if [ -x "$ROOT/tmp/nvmtltest" ]; then
    "$RUN_TIMEOUT" 150 "$ROOT/tmp/nvmtltest" > "$RES/core_nvmtltest.txt" 2>&1
    rc=$?
    if [ $rc -eq 0 ] && grep -q "^RESULT OK" "$RES/core_nvmtltest.txt"; then chk 0 "nvmtltest: RESULT OK"; else chk 1 "nvmtltest rc=$rc or no RESULT OK"; OK_FLOW=0; fi
    for line in "PASS newBufferWithBytesNoCopy keeps the caller's pages" \
                "PASS full 3000x2000 texture blit + surface-out visible in system memory" \
                "PASS surface-in async: every sampled frame matched the IOSurface contents" \
                "PASS surface-in async: immediate getBytes observed the pending upload" \
                "PASS surface-in deferred render: every frame's sampled pixels match the frame just written" \
                "PASS fusion: surface pages hold the source image after copy 0"; do
      if grep -qF "$line" "$RES/core_nvmtltest.txt"; then chk 0 "nvmtltest: $line"; else chk 1 "nvmtltest: missing '$line'"; OK_FLOW=0; fi
    done
    FUSN=$(grep -c "^PASS fusion:" "$RES/core_nvmtltest.txt" 2>/dev/null); FUSN=${FUSN:-0}
    if [ "$FUSN" -ge 3 ]; then chk 0 "nvmtltest: $FUSN fusion PASS lines"; else chk 1 "nvmtltest: only $FUSN fusion PASS lines"; OK_FLOW=0; fi
    scan_faults "nvmtltest" "$RES/core_nvmtltest.txt"
  else
    chk 1 "tmp/nvmtltest missing"; OK_FLOW=0
  fi
  mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || true
fi

# Re-run the three reviewed probes once with a fresh output prefix (test111): used only when the
# first leak sample drifted away from the pre-probe baseline because other NVRMLegacy clients on
# the desktop churned during the boot window.  A real probe leak repeats against the new baseline.
rerun_probes() { # $1 = output prefix under $RES; returns 0 iff all three probes RESULT OK + no fault markers
  local pfx="$RES/$1" rc ok=1
  if [ -x "$ROOT/tmp/hostmem_probe" ]; then
    "$RUN_TIMEOUT" 60 "$ROOT/tmp/hostmem_probe" > "${pfx}_hostmem_probe.txt" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && grep -q "^RESULT OK" "${pfx}_hostmem_probe.txt" || ok=0
  else ok=0; fi
  if [ -x "$ROOT/tmp/mtlprobe" ]; then
    rm -f "${pfx}_mtlprobe.log"
    NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="${pfx}_mtlprobe.log" \
      "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "${pfx}_mtlprobe.txt" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && grep -q "RESULT OK" "${pfx}_mtlprobe.txt" || ok=0
  else ok=0; fi
  if [ -x "$ROOT/tmp/nvmtltest" ]; then
    "$RUN_TIMEOUT" 150 "$ROOT/tmp/nvmtltest" > "${pfx}_nvmtltest.txt" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && grep -q "^RESULT OK" "${pfx}_nvmtltest.txt" || ok=0
  else ok=0; fi
  if grep -E -q "$FAULT_RE" "${pfx}_hostmem_probe.txt" "${pfx}_mtlprobe.txt" "${pfx}_mtlprobe.log" "${pfx}_nvmtltest.txt" 2>/dev/null; then
    ok=0
  fi
  [ "$ok" = 1 ]
}

echo "== 4) leak check after probes =="
if [ "$SKIP_PROBES" = 0 ] && [ -n "$BASE_CONN" ]; then
  ok_leak=1
  for _ in 1 2 3 4 5 6 7 8; do
    D1=$(diag)
    C1=$(num "$D1" objConns); O1=$(num "$D1" objCount); M1=$(num "$D1" mapCount)
    H1=$(num "$D1" hostMemCount); V1=$(num "$D1" virtCount); X1=$(num "$D1" dmaCount)
    G1=$(num "$D1" objGrowFails); VG1=$(num "$D1" virtGrowFails); DG1=$(num "$D1" dmaGrowFails)
    ok_leak=0
    [ -n "$C1" ] && [ "$C1" -le $((BASE_CONN + 1)) ] || ok_leak=1
    [ -n "$O1" ] && [ "$O1" -le $((BASE_OBJ + 16)) ] || ok_leak=1
    [ -n "$M1" ] && [ "$M1" -le $((BASE_MAP + 16)) ] || ok_leak=1
    [ -n "$H1" ] && [ "$H1" -le $((BASE_HM + 16)) ] || ok_leak=1
    [ -n "$V1" ] && [ "$V1" -le $((BASE_VIRT + 16)) ] || ok_leak=1
    [ -n "$X1" ] && [ "$X1" -le $((BASE_DMA + 16)) ] || ok_leak=1
    [ "$G1" = "0" ] || ok_leak=1
    [ "$VG1" = "0" ] && [ "$DG1" = "0" ] || ok_leak=1
    [ $ok_leak -eq 0 ] && break
    sleep 0.25
  done
  printf '%s\n' "$D1" > "$RES/core_ioreg_after.txt"
  echo "  before: conn=$BASE_CONN obj=$BASE_OBJ map=$BASE_MAP hostmem=$BASE_HM virt=$BASE_VIRT dma=$BASE_DMA"
  echo "  after:  conn=${C1:-?} obj=${O1:-?} map=${M1:-?} hostmem=${H1:-?} virt=${V1:-?} dma=${X1:-?}"
  if [ "$ok_leak" -eq 0 ]; then
    chk 0 "tables returned to baseline after probes (objConns <= +1, counts <= +16, growFails 0)"
  else
    echo "  note: counters drifted beyond baseline tolerance during the probe window (another desktop"
    echo "        client can churn the shared NVRMLegacy tables, especially right after boot); re-running"
    echo "        the three probes against the post-probe baseline to distinguish drift from a real leak"
    B2_CONN=${C1:-0}; B2_OBJ=${O1:-0}; B2_MAP=${M1:-0}; B2_HM=${H1:-0}; B2_VIRT=${V1:-0}; B2_DMA=${X1:-0}
    if rerun_probes core2; then
      ok_leak2=1
      for _ in 1 2 3 4 5 6 7 8; do
        D2=$(diag)
        C2=$(num "$D2" objConns); O2=$(num "$D2" objCount); M2=$(num "$D2" mapCount)
        H2=$(num "$D2" hostMemCount); V2=$(num "$D2" virtCount); X2=$(num "$D2" dmaCount)
        G2=$(num "$D2" objGrowFails); VG2=$(num "$D2" virtGrowFails); DG2=$(num "$D2" dmaGrowFails)
        ok_leak2=0
        [ -n "$C2" ] && [ "$C2" -le $((B2_CONN + 1)) ] || ok_leak2=1
        [ -n "$O2" ] && [ "$O2" -le $((B2_OBJ + 16)) ] || ok_leak2=1
        [ -n "$M2" ] && [ "$M2" -le $((B2_MAP + 16)) ] || ok_leak2=1
        [ -n "$H2" ] && [ "$H2" -le $((B2_HM + 16)) ] || ok_leak2=1
        [ -n "$V2" ] && [ "$V2" -le $((B2_VIRT + 16)) ] || ok_leak2=1
        [ -n "$X2" ] && [ "$X2" -le $((B2_DMA + 16)) ] || ok_leak2=1
        [ "$G2" = "0" ] || ok_leak2=1
        [ "$VG2" = "0" ] && [ "$DG2" = "0" ] || ok_leak2=1
        [ $ok_leak2 -eq 0 ] && break
        sleep 0.25
      done
      printf '%s\n' "$D2" > "$RES/core2_ioreg_after.txt"
      echo "  rerun base: conn=$B2_CONN obj=$B2_OBJ map=$B2_MAP hostmem=$B2_HM virt=$B2_VIRT dma=$B2_DMA"
      echo "  rerun after: conn=${C2:-?} obj=${O2:-?} map=${M2:-?} hostmem=${H2:-?} virt=${V2:-?} dma=${X2:-?}"
      chk "$ok_leak2" "probe re-run returned to the post-drift baseline (counts <= +16, growFails 0)"
      D1="$D2"
    else
      chk 1 "probe re-run failed (see $RES/core2_*); cannot attribute the first drift"
    fi
  fi
  for key in objGrowFails virtGrowFails dmaGrowFails; do
    v=$(num "$D1" "$key")
    if [ "$v" = "0" ]; then
      chk 0 "post-probe ioreg $key=0"
    else
      chk 1 "post-probe ioreg $key=${v:-missing}"
    fi
  done
fi
if [ "$SKIP_PROBES" = 0 ] && [ -n "${MARK:-}" ] && [ -f "$MARK" ]; then
  mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || true
fi

echo "== 5) session safety =="
still=0
for p in $PPT_PIDS; do
  if ps -p "$p" >/dev/null 2>&1; then :; else still=1; echo "  PowerPoint pid $p is gone"; fi
done
if [ -n "$PPT_PIDS" ]; then chk "$still" "pre-existing PowerPoint process(es) still alive (pid ${PPT_PIDS% })"; else echo "  note: PowerPoint not running before this run; nothing to preserve"; fi
if [ -d "$DR" ]; then
  ls "$DR" 2>/dev/null | sort > "$RES/core_ips_after.txt"
  comm -13 "$RES/core_ips_before.txt" "$RES/core_ips_after.txt" > "$RES/core_ips_new.txt" || true
  bad_ips=$(grep -Ei "Microsoft PowerPoint|mtlprobe|nvmtltest|hostmem_probe|NVMTL" "$RES/core_ips_new.txt" 2>/dev/null || true)
  if [ -z "$bad_ips" ]; then chk 0 "no new PowerPoint/probe crash report (.ips) during the run"; else echo "$bad_ips" | sed 's/^/  /'; chk 1 "new crash report(s) during the run"; fi
fi
newp=0
if [ -n "$BOOT" ]; then
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newp=1; echo "  new panic: $f"; fi
  done
fi
chk "$newp" "no Kernel-*.panic report appeared during the run"

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
