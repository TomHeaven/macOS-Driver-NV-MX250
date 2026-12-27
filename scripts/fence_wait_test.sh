#!/bin/bash
# Fence-wait latency regression (normal Metal API only, no root):
# NVK's wait back-off polls a fence with usleep tiers by default; on macOS an ordinary thread's timer sleep is
# coalesced to several milliseconds (usleep(50) median ~0.8 ms / max ~3.6 ms, usleep(200) median ~10 ms), so
# waitUntilCompleted returned milliseconds after the GPU finished. Default (NVRM_WAIT_SPIN_MS=100) yield-polls short
# waits; NVRM_WAIT_SPIN_MS=0 restores the old usleep tiers as the control.
# Checks:
#   1) default: log marker (nvk prints it on stderr, so both .log and .err are searched) "nvrm: wait backoff yield-polls the fence for a short wait, then usleep(200) (NVRM_WAIT_SPIN_MS=100)",
#      kernel output verified, fence post latency (GPU end -> waitUntilCompleted return) and wall time are low
#   2) control (NVRM_WAIT_SPIN_MS=0): log marker "nvrm: wait backoff usleep tiers ... (NVRM_WAIT_SPIN_MS=0)",
#      kernel output verified, the old path is measurably slower (post latency and wall time)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/fence_wait_test"
SRC="$ROOT/scripts/fence_wait_probe.m"
BIN="$WORK/fence_wait_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
field() { # file key
    python3 - "$1" "$2" <<'PYEOF'
import re, sys
try: t = open(sys.argv[1], errors="replace").read()
except OSError: print(""); raise SystemExit
m = re.search(r"(?:^| )" + re.escape(sys.argv[2]) + r"=([-0-9.]+)", t)
print(m.group(1) if m else "")
PYEOF
}
run_mode() { # tag extra_env...
    local tag=$1; shift
    local log="$WORK/$tag.log" out="$WORK/$tag.out"
    rm -f "$log" "$out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$@" "$BIN" 40 100 > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q 'verify=ok' "$out" || bad "$tag kernel output not verified"
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$log" "$WORK/$tag.err" | head -5
    fi
}
run_mode default
grep -q "nvrm: wait backoff yield-polls the fence for a short wait, then usleep(200) (NVRM_WAIT_SPIN_MS=100)" "$WORK/default.log" "$WORK/default.err" \
    || bad "default log missing yield-poll wait-backoff marker"
run_mode control NVRM_WAIT_SPIN_MS=0
grep -q "nvrm: wait backoff usleep tiers (yield to 1 ms, usleep(50) to 20 ms, usleep(200)) (NVRM_WAIT_SPIN_MS=0)" "$WORK/control.log" "$WORK/control.err" \
    || bad "control log missing usleep-tier wait-backoff marker"

d_post=$(field "$WORK/default.out" post_mean); d_p90=$(field "$WORK/default.out" post_p90)
d_med=$(field "$WORK/default.out" post_med); d_wall=$(field "$WORK/default.out" wall_mean); d_gpu=$(field "$WORK/default.out" gpu_med)
d_ovh=$(field "$WORK/default.out" ovh_mean); d_ovhmed=$(field "$WORK/default.out" ovh_med)
c_post=$(field "$WORK/control.out" post_mean); c_p90=$(field "$WORK/control.out" post_p90)
c_med=$(field "$WORK/control.out" post_med); c_wall=$(field "$WORK/control.out" wall_mean); c_gpu=$(field "$WORK/control.out" gpu_med)
c_ovh=$(field "$WORK/control.out" ovh_mean); c_ovhmed=$(field "$WORK/control.out" ovh_med)
echo "default: gpu_med=$d_gpu post_med=$d_med post_mean=$d_post post_p90=$d_p90 ovh_med=$d_ovhmed ovh_mean=$d_ovh wall_mean=$d_wall"
echo "control: gpu_med=$c_gpu post_med=$c_med post_mean=$c_post post_p90=$c_p90 ovh_med=$c_ovhmed ovh_mean=$c_ovh wall_mean=$c_wall"
python3 - "$d_med" "$d_p90" "$d_ovhmed" "$d_gpu" "$c_med" "$c_p90" "$c_ovhmed" "$c_gpu" <<'PY' || bad "fence wait latency assertions failed"
import sys
dm, dp90, dovh, dg, cm, cp90, covh, cg = [float(x) for x in sys.argv[1:9]]
ok = True
def chk(name, cond, detail):
    global ok
    print("%s: %s (%s)" % ("PASS" if cond else "FAIL", name, detail))
    if not cond: ok = False
# Median/p90 comparisons instead of means: a single OS preemption during the 40 iterations (post_max 26-62 ms
# measured) moves the mean by >1 ms in either mode and made this test fail on a healthy driver.
chk("default post median low", dm <= 0.75, "%.2f ms <= 0.75 ms" % dm)
chk("default post p90 low", dp90 <= 1.50, "%.2f ms <= 1.50 ms" % dp90)
chk("default post p90 much below control", dp90 + 0.30 <= cp90, "%.2f vs %.2f ms" % (dp90, cp90))
# wall_med/mean carry the kernel's ~16 ms GPU time and its drift; ovh_med is wall minus that iteration's own GPU
# span (commit + fence wake), so the two modes compare cleanly without outliers dominating.
chk("default non-GPU overhead median much below control", dovh + 0.15 <= covh, "%.2f vs %.2f ms" % (dovh, covh))
chk("same kernel work both modes", 0.5 * cg <= dg <= 1.8 * cg + 3.0, "default gpu %.2f vs control %.2f ms" % (dg, cg))
sys.exit(0 if ok else 1)
PY
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
