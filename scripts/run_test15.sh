#!/bin/bash
# run_test15.sh: collect test #15 results (no sudo needed). Prints the important lines; full logs under tmp/.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T="$ROOT/tmp"
echo "== boot: $(sysctl -n kern.boottime)  now: $(date)"
echo "== boot-args: $(nvram boot-args 2>/dev/null | sed 's/^.*boot-args[[:space:]]*//')"
echo "== debug.nvaccel_headless: $(sysctl -n debug.nvaccel_headless 2>&1)"
echo "== kexts:"
kmutil showloaded 2>/dev/null | grep -iE 'nvidia|nvrmlegacy|nvaccel' | tee "$T/showloaded_test15.txt"
echo "== kernel NVRMLegacy/NVAccel (unique):"
/usr/bin/log show --last boot --info --debug --style compact --predicate 'process == "kernel"' > "$T/boot_test15_kernel.txt" 2>/dev/null
grep -aE 'NVRMLegacy|NVAccel' "$T/boot_test15_kernel.txt" | grep -avE 'cfg\+0x|headless check: armed' | sort -u | tail -50 | cut -c1-240
ioreg -p IOService -l -w 0 > "$T/ioreg_test15.txt" 2>/dev/null
echo "== mtlprobe:"
cd "$T"
rm -f nvmtl-probe.log
NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$T/nvmtl-probe.log" NVRM_XNU_TRACE=1 ./mtlprobe 2>&1 | tail -70
echo "== nvmtl-probe.log:"
tail -40 "$T/nvmtl-probe.log" 2>&1 | cut -c1-240
