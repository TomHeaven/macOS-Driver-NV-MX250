#!/bin/bash
# Large host-visible buffer import regression (normal Metal API only, no root):
# The plugin maps host-visible buffers above 4 MiB (Shared buffers and texture-upload staging buffers) as
# driver-owned mmap pages imported through VK_EXT_external_memory_host instead of the legacy RM system-memory
# vkAllocateMemory + MapMemory path. NVMTL_NO_HOST_IMPORT=1 restores the old allocation as the A/B control.
# Modes:
#   default  PASS data; log has the import policy marker, one "large host-visible buffer of ... imported as
#            driver-owned pages" line per >4 MiB buffer (including three 39,897,088-byte ones: two Shared + staging),
#            no import line for the exact 4 MiB pooled buffer, no fault markers; creation/upload times are much lower
#   control  NVMTL_NO_HOST_IMPORT=1: PASS data; log has the RM-allocation policy marker and no host-page import
#            line; its 40 MiB Shared creation and first 40 MiB upload are slower than default's
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/host_buffer_test"
SRC="$ROOT/scripts/host_buffer_probe.m"
BIN="$WORK/host_buffer_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
val() { # file line-tag field
    awk -v pfx="$2 " -v k="$3" 'index($0, pfx)==1 { for (i=1;i<=NF;i++) { split($i,a,"="); if (a[1]==k) v=a[2] } } END { print v }' "$1"
}
run_mode() { # tag extra_env
    local tag=$1 extra=$2
    local log="$WORK/$tag.log" out="$WORK/$tag.out"
    rm -f "$log" "$out"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" $extra "$BIN" > "$out" 2> "$WORK/$tag.err"
    local rc=$?
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    for p in shared-40MiB shared-edge-4198404 shared-pooled-4mib shared-pooled-64k shared-bytes-8mib tex-40mb-upload; do
        grep -q "^PASS $p\$" "$out" || bad "$tag $p did not pass"
    done
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err"; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$log" "$WORK/$tag.err" | head -5
    fi
}

run_mode default ""
grep -q "large host-visible buffers (> 4 MiB) are imported as driver-owned host pages (NVMTL_NO_HOST_IMPORT=unset)" "$WORK/default.log" \
    || bad "default log missing host-import policy marker"
n40=$(grep -ac "large host-visible buffer of 39897088 bytes imported as driver-owned pages" "$WORK/default.log" || true)
[ "$n40" -ge 3 ] || { bad "default log: expected >=3 imported 39897088-byte host buffers (2 Shared + 1 staging), got $n40"; grep -a "large host-visible buffer of" "$WORK/default.log" | head -10; }
grep -aq "large host-visible buffer of 4198404 bytes imported as driver-owned pages" "$WORK/default.log" \
    || bad "default log missing imported 4198404-byte boundary buffer"
grep -aq "large host-visible buffer of 8388608 bytes imported as driver-owned pages" "$WORK/default.log" \
    || bad "default log missing imported 8388608-byte Shared buffer"
if grep -aq "large host-visible buffer of 4194304 bytes imported" "$WORK/default.log"; then
    bad "default log imported the exact 4 MiB pooled buffer"
fi
if grep -aq "large host-visible buffers use the system-memory allocation" "$WORK/default.log"; then
    bad "default log has the RM-allocation control marker"
fi

run_mode control "NVMTL_NO_HOST_IMPORT=1"
grep -q "large host-visible buffers use the system-memory allocation (NVMTL_NO_HOST_IMPORT=1)" "$WORK/control.log" \
    || bad "control log missing RM-allocation policy marker"
if grep -aq "large host-visible buffer of .* imported as driver-owned pages" "$WORK/control.log"; then
    bad "control log still imported large host-visible buffers"; grep -a "large host-visible buffer of" "$WORK/control.log" | head -5
fi
if grep -aq "driver-owned host pages imported" "$WORK/control.log"; then
    bad "control log has a driver-owned import marker"
fi

# Timing: imported pages must be substantially faster than the RM system-memory allocation for both Shared creation
# and the first texture upload (whose staging buffer is allocated on that call).
python3 - "$WORK/default.out" "$WORK/control.out" <<'PY'
import sys, re
def parse(path):
    d = {}
    for line in open(path):
        parts = line.split()
        if not parts: continue
        tag = parts[0]
        kv = dict(p.split("=", 1) for p in parts[1:] if "=" in p)
        d[tag] = kv
    return d
dflt, ctrl = parse(sys.argv[1]), parse(sys.argv[2])
try:
    d40 = float(dflt["SHARED40"]["create0_ms"]) + float(dflt["SHARED40"]["create1_ms"])
    c40 = float(ctrl["SHARED40"]["create0_ms"]) + float(ctrl["SHARED40"]["create1_ms"])
    dt0 = float(dflt["TEXUPLOAD"]["r0_ms"])
    ct0 = float(ctrl["TEXUPLOAD"]["r0_ms"])
    dt1 = float(dflt["TEXUPLOAD"]["r1_ms"])
    ct1 = float(ctrl["TEXUPLOAD"]["r1_ms"])
except KeyError as e:
    print("FAIL: missing timing field", e); raise SystemExit(1)
print("TIMING shared40 default=%.1f ms control=%.1f ms ratio=%.2f" % (d40, c40, d40 / c40 if c40 else 0))
print("TIMING tex-r0 default=%.1f ms control=%.1f ms ratio=%.2f" % (dt0, ct0, dt0 / ct0 if ct0 else 0))
print("TIMING tex-r1 default=%.1f ms control=%.1f ms ratio=%.2f" % (dt1, ct1, dt1 / ct1 if ct1 else 0))
ok = True
if not (d40 < 0.65 * c40 and (c40 - d40) >= 50.0):
    print("FAIL: default 40 MiB Shared creation not >=35%% / 50 ms faster than control"); ok = False
if not (dt0 < 0.65 * ct0 and (ct0 - dt0) >= 40.0):
    print("FAIL: default first 40 MiB texture upload not >=35%% / 40 ms faster than control"); ok = False
if not (dt1 < 1.8 * max(ct1, 1.0) + 20.0):
    print("FAIL: default steady-state upload regressed sharply vs control"); ok = False
raise SystemExit(0 if ok else 1)
PY
[ "$?" = 0 ] || FAIL=1

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
