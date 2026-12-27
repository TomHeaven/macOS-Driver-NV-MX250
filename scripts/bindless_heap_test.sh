#!/bin/bash
# Bindless heap slot regression (normal Metal API only, no root):
# The bindless heap (set 2) holds NVMTL_BINDLESS_SLOTS = 16384 entries per binding (was 131072; the descriptor pool and
# prefill are linear in slots: 131072 = 16.1 ms of NVK pool/update work alone vs 2.1 ms at 16384, measured with the raw
# Vulkan descriptor probe). Argument-buffer texture handles carry a heap slot in their low bits; the translator masks
# with slots - 1 (16383). This test checks the live heap size marker, runs a sampled->storage argument-buffer copy
# kernel and verifies every byte, and checks distinct slot handles for extra textures.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/bindless_heap_test"
SRC="$ROOT/scripts/bindless_heap_probe.m"
BIN="$WORK/bindless_heap_probe"
LOG="$WORK/run.log"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O1 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
for pass in 1 2; do
    local_log="$WORK/run$pass.log" local_out="$WORK/run$pass.out" local_err="$WORK/run$pass.err"
    rm -f "$local_log" "$local_out" "$local_err"
    env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$local_log" "$BIN" > "$local_out" 2> "$local_err"
    rc=$?
    echo "== bindless heap probe pass $pass (rc $rc) =="
    grep -E 'first pipeline creation|argument encoder length|argbuf copy|texture handles|extra textures|RESULT|^PASS|^FAIL' "$local_out" || cat "$local_out"
    [ "$rc" = 0 ] || bad "pass $pass exited $rc"
    grep -q '^RESULT OK$' "$local_out" || bad "pass $pass RESULT OK missing"
    for pat in '^PASS argbuf-kernel-ran$' '^PASS argbuf-copy-roundtrip$' '^PASS handles-distinct$' '^PASS slot-handles-distinct$'; do
        grep -q "$pat" "$local_out" || bad "pass $pass missing $pat"
    done
    grep -q "BINDLESS heap ready - set 2, 16384 sampled images" "$local_log" || bad "pass $pass log missing 16384-slot bindless heap marker"
    if grep -aq "BINDLESS heap FULL\|resid: NO SLOT" "$local_log"; then bad "pass $pass heap reported FULL or NO SLOT"; grep -a "BINDLESS heap FULL\|resid: NO SLOT" "$local_log" | head -3; fi
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$local_log" "$local_err"; then
        bad "pass $pass driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|FAILED' "$local_log" "$local_err" | head -5
    fi
done
# pass 1 pays the first-ever MSL/AIR/SPIR-V translation of copy_arg; pass 2 has warm caches, so its "first pipeline
# creation" isolates the per-process heap/pipeline setup (the 16384-slot heap target).
echo "pass 2 pipeline line: $(grep 'first pipeline creation' "$WORK/run2.out" || echo missing)"
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
