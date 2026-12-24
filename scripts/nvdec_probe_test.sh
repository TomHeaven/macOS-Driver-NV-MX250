#!/bin/bash
# test43/44/46: NVRMLegacy opt-in NVDEC probe (selector 10 arms one pid).
#  1) installed NVRMLegacy signature
#  2) runs the barcode video playback with PowerPoint's pid armed: classlist gets 0xc2b0, the synthetic
#     Turing usermode object + Volta work-submit token controls are answered, and the nvd264 client's NVDEC
#     object allocation (class 0xc2b0) reaches the 387 RM. PowerPoint stderr is captured for nvd264 verbose lines.
#     test46: NVRMLegacy publishes the RM's NV_RmDisableBspLoad=1 override on IODeviceTree:/options at start so the
#     GP100HAL BSP/NVDEC engine preinit returns NV_OK and class 0xc2b0 / engine NVDEC0 stay in the class/engine DB.
#  3) prints the probe ioreg properties (nvdec* only from the probe connection), override state and stderr excerpt
#  4) mtlprobe sanity (NVK path unchanged)
# PASS (RESULT OK) = probe fired (classlist offered/kept 0xc2b0), nvd264 reached the NVDEC object allocation (any
# status: 0 = RM accepted -> video order must also pass; non-zero = RM refused, recorded), mtlprobe RESULT OK.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
KEXT=/Library/Extensions/NVRMLegacy.kext
fail=0
mkdir -p "$RES"

echo "== installed NVRMLegacy =="
shasum -a 256 "$KEXT/Contents/MacOS/NVRMLegacy" || fail=1
if codesign --verify --strict "$KEXT"; then echo "codesign: ok"; else echo "FAIL: codesign verify"; fail=1; fi
if strings -a "$KEXT/Contents/MacOS/NVRMLegacy" | grep "nvdec probe" >/dev/null; then
  echo "probe code: present"
else
  echo "FAIL: installed NVRMLegacy lacks the test43 NVDEC probe"; fail=1
fi

echo "== RM RmDisableBspLoad override =="
OPTS="$RES/iooptions.txt"
ioreg -p IODeviceTree -n options -l -w 0 > "$OPTS" 2>/dev/null || true
if grep -q '"NV_RmDisableBspLoad"' "$OPTS"; then
  echo "override property: NV_RmDisableBspLoad present on IODeviceTree:/options"
else
  echo "override property: NV_RmDisableBspLoad NOT visible on IODeviceTree:/options"
fi
NVLOG_EARLY="$RES/kernel.log"
if [ -f "$NVLOG_EARLY" ]; then
  echo "kernel override lines:"
  grep -E "Override 'NV_RmDisableBspLoad' active" "$NVLOG_EARLY" | head -4 | sed 's/^/  /' || true
fi

echo "== barcode video playback + NVDEC probe (16 s) =="
OUT="$RES/video_order"
mkdir -p "$OUT"
VID_RC=0
python3 "$ROOT/scripts/ppt_video_order.py" --name nvdecprobe --seconds 16 --outdir "$OUT" \
        --nvdec-probe --attempts 2 --settle-timeout 180 || VID_RC=$?
echo "video_order rc=$VID_RC (0 = barcode frames in order with >=300 frames)"

echo "== NVRMLegacy ioreg diagnostics (probe properties) =="
IOREG="$RES/nvrml_ioreg.txt"
ioreg -c NVRMLegacy -l -w 0 > "$IOREG" 2>/dev/null || true
prop() { sed -n "s/.*\"$1\" = \([^,}]*\).*/\1/p" "$IOREG" | head -1; }
DIAG_KEYS="bspLoadOverride rmOverrideErr nvdecProbePid nvdecClassAdded nvdecClassPresent nvdecClassN nvdecUserd nvdecUserdMap nvdecMapErr nvdecPendMap nvdecVaStatus nvdecVaHandle nvdecCtxStatus nvdecCtxHMem nvdecMemStatus nvdecMemVA nvdecChanClass nvdecChanHandle nvdecChanStatus nvdecChanWin nvdecChanCandN nvdecChanVASpace nvdecChanCtxShare nvdecChanEngine nvdecBindEngine nvdecBindStatus nvdecBindObj nvdecBindBypass nvdecSchedStatus nvdecSchedBypass nvdecSchedObj nvdecTokIdx nvdecTok nvdecObjStatus nvdecObjHandle nvdecObjParent nvdecFailCls nvdecFailSt nvdecRefusedCmd"
for k in $DIAG_KEYS; do
  v=$(prop "$k")
  [ -n "$v" ] && echo "  $k = $v"
done
ioreg -c NVRMLegacy -l -w 0 2>/dev/null | grep -E '"(objCount|objCap|objHighWater|objGrowFails)"' | sed 's/^/ /' || true

# Disarm the probe after the diagnostics dump; it is per-pid and the test process is gone, but leave no armed pid behind.
if [ -x "$ROOT/tmp/nvdec_probe" ]; then "$ROOT/tmp/nvdec_probe" 0 >/dev/null 2>&1 || true; fi
pkill -x "Microsoft PowerPoint" >/dev/null 2>&1 || true


echo "== PowerPoint nvd264 / nvdec-vt stderr excerpt =="
ERR="$OUT/nvdecprobe/ppt-stderr.txt"
if [ -f "$ERR" ]; then
  grep -E "nvdec-vt|nvd264|nvd265" "$ERR" | head -80 | tee "$RES/nvdec_stderr.txt"
  echo "(lines: $(grep -cE 'nvdec-vt|nvd264|nvd265' "$ERR"))"
else
  echo "NOTE: no ppt-stderr.txt captured"
fi
NVRMLLOG="$RES/kernel.log"
if [ -f "$NVRMLLOG" ]; then
  echo "== NVRMLegacy kernel log probe lines (previous boot's log may be what is collected) =="
  grep -E "nvdec probe" "$NVRMLLOG" | tail -40 || true
fi

class_added=$(prop nvdecClassAdded)
class_present=$(prop nvdecClassPresent)
class_n=$(prop nvdecClassN)
obj_status=$(prop nvdecObjStatus)
userd_map=$(prop nvdecUserdMap)
map_err=$(prop nvdecMapErr)
bind_st=$(prop nvdecBindStatus)
bind_engine=$(prop nvdecBindEngine)
chan_st=$(prop nvdecChanStatus)
if [ "$class_added" = "1" ]; then
  echo "probe: classlist +0xc2b0 offered to PowerPoint pid (n=$class_n)"
elif [ "$class_present" = "1" ]; then
  echo "probe: classlist natively contains 0xc2b0 (n=$class_n) - BSP/NVDEC engine present in RM"
else
  echo "FAIL: probe classlist step did not see 0xc2b0 (added=${class_added:-unset} present=${class_present:-unset} n=${class_n:-unset})"; fail=1
fi
if [ -n "$userd_map" ] && [ "$userd_map" != "0" ]; then
  echo "probe: synthetic usermode page mapped at 0x$userd_map"
else
  echo "FAIL: synthetic usermode MapMemory did not succeed (nvdecUserdMap unset, nvdecMapErr=${map_err:-?})"
  grep -n "usermode map ->" "$ERR" 2>/dev/null | head -3 || true
  fail=1
fi
if [ -n "$bind_st" ] || [ -n "$chan_st" ]; then
  echo "probe: nvd264 channel step: chanStatus=${chan_st:-?} bindStatus=${bind_st:-?} engine=${bind_engine:-?}"
fi
if [ -n "$obj_status" ]; then
  echo "probe: NVDEC object alloc reached the 387 RM -> status 0x$(printf '%x' "${obj_status:-0}" 2>/dev/null || echo "$obj_status")"
  if [ "$obj_status" = "0" ]; then
    if [ "$VID_RC" = "0" ]; then echo "probe: RM accepted class 0xc2b0 and video order passed"; else echo "FAIL: RM accepted 0xc2b0 but video order failed (rc=$VID_RC)"; fail=1; fi
  fi
else
  echo "FAIL: nvd264 did not reach the NVDEC object allocation (see nvd264 stderr excerpt / kernel log)"; fail=1
fi

echo "== mtlprobe sanity on installed plugin/NVK/NVRMLegacy =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
  rm -f "$RES/nvmtl-probe.log"
  NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
    "$ROOT/auto/bin/run_timeout.py" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
  if grep -q "^mtlprobe: RESULT OK" "$RES/mtlprobe.txt" || grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
else
  echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
