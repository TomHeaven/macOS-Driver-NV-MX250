#!/bin/bash
# Post-boot verification for the shortened headless wait (NVAccel early exit):
#   1) debug.nvaccel_headless=1 and NVAccelHeadless=Yes in ioreg
#   2) kernel log shows MetalPluginName restored early (waited <= 4 s, expected 2 s) instead of the 60 s deadline
#   3) the early reason is the missing legacy display stack (NVRM/NVRMDisplay/NVRMFB absent) or empty connectors
#   4) mtlprobe still passes on NVMTL/NVK
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0

echo "== debug.nvaccel_headless =="
HEADLESS=$(sysctl -n debug.nvaccel_headless 2>/dev/null || echo '<absent>')
echo "debug.nvaccel_headless=$HEADLESS"
[ "$HEADLESS" = "1" ] || { echo "FAIL: debug.nvaccel_headless expected 1"; fail=1; }

echo "== ioreg NVAccelHeadless =="
if ioreg -r -c NVAccel -l -w 0 2>/dev/null | grep '"NVAccelHeadless" = Yes' >/dev/null; then
    echo "NVAccelHeadless=Yes"
else
    echo "FAIL: NVAccelHeadless property missing"; fail=1
fi

echo "== headless check boot timing =="
if [ ! -f "$RES/kernel.log" ]; then
    # postboot collects kernel.log only after custom tests finish; build the same boot-wide view here when run inline
    mkdir -p "$RES" 2>/dev/null || true
    /usr/bin/log show --last boot --info --debug --style compact --predicate 'process == "kernel"' \
        > "$RES/kernel.log" 2>/dev/null || true
fi
if [ -f "$RES/kernel.log" ]; then
    grep -a "headless check:" "$RES/kernel.log" | sort -u | head -6
    LINE=$(grep -a "MetalPluginName restored WITHOUT arming" "$RES/kernel.log" | head -1)
    if [ -z "$LINE" ]; then
        echo "FAIL: no 'MetalPluginName restored' line in kernel.log"; fail=1
    else
        WAITED=$(printf '%s\n' "$LINE" | sed -n 's/.*after \([0-9][0-9]*\) s.*/\1/p')
        echo "waited=${WAITED:-?}s"
        if [ -n "$WAITED" ] && [ "$WAITED" -le 4 ]; then
            echo "PASS: headless wait shortened (${WAITED}s <= 4s, expected 2s)"
        else
            echo "FAIL: headless wait is still ${WAITED:-?}s (expected <= 4s, target 2s)"; fail=1
        fi
        case "$LINE" in
            *"no NVIDIA display stack (NVRM/NVRMDisplay/NVRMFB absent)"*|*"no display on any NVIDIA connector"*)
                echo "PASS: early-exit reason is a headless/legacy build" ;;
            *) echo "FAIL: unexpected early-exit reason: $LINE"; fail=1 ;;
        esac
    fi
else
    echo "FAIL: $RES/kernel.log missing"; fail=1
fi

echo "== mtlprobe sanity =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
    NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
      "$RUN_TIMEOUT" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
    if grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; cat "$RES/mtlprobe.txt"; fail=1; fi
else
    echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
