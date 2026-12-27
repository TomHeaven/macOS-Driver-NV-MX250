#!/bin/bash
# Metal 3 feature compatibility regression (normal Metal API only, no root).
# Covers the Metal 3 feature surface the plugin/translator carries and the sparse-texture capability contract:
#   1) binary archive: fail-on-miss refusal for an empty archive, addComputePipelineFunctions, hit, serialize,
#      reopen from URL and hit again, a different kernel still refused
#   2) dynamic library: MTLLibraryTypeDynamic compile, newDynamicLibrary, serialize + newDynamicLibraryWithURL,
#      consumer linked through preloadedLibraries, kernel result verified, second pipeline with the reopened dylib
#   3) function pointer: visible_function_table kernel with [[visible]] linked functions, function handles,
#      newVisibleFunctionTableWithDescriptor, two dispatches swapping the slot and verifying both results
#   4) sparse textures: off by default -> device must report tile size (0,0,0) / 0 bytes from every query and
#      refuse a MTLHeapTypeSparse heap; NVMTL_SPARSE_TEXTURES=1 -> map/write/read, unmap, remap/write/read,
#      partial-region map/write/read, unmap, all command buffers complete and pixel values verified.
# Runs:
#   default (logged, no NVMTL_SPARSE_TEXTURES): 4 cases PASS (sparse_texture_disabled), feature logs present
#   sparse (logged, NVMTL_SPARSE_TEXTURES=1):   4 cases PASS (sparse_texture), sparse logs present, no driver loss
#   quiet (ordinary app env):                   4 cases PASS (sparse_texture_disabled), no driver fault
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/metal3_features_test"
SRC="$ROOT/scripts/metal3_features_probe.m"
BIN="$WORK/metal3_features_probe"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc \
    -framework Foundation -framework Metal -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
[ -s "$WORK/build.err" ] && { echo "FAIL: probe build warnings"; cat "$WORK/build.err"; FAIL=1; }

check_probe() { # tag out err log sparse_mode
    local tag=$1 out=$2 err=$3 log=$4 sparse=$5
    echo "== $tag =="
    cat "$out"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    grep -q '^SUMMARY pass=4 fail=0$' "$out" || bad "$tag SUMMARY not pass=4 fail=0"
    for c in binary_archive dynamic_library function_pointer; do
        grep -q "^CASE $c status=PASS " "$out" || bad "$tag case $c did not pass"
    done
    if [ "$sparse" = enabled ]; then
        grep -q "^CASE sparse_texture status=PASS " "$out" || bad "$tag case sparse_texture did not pass"
        grep -q "map=1 read1=1 unmap1=1 map2=1 read2=1 unmap2=1 partial=1/1/1" "$out" || bad "$tag sparse phases incomplete"
    else
        grep -q "^CASE sparse_texture_disabled status=PASS " "$out" || bad "$tag case sparse_texture_disabled did not pass"
        grep -q "tile=0x0 bytes=0 page_tile=0x0 page_bytes=0 heap=nil" "$out" || bad "$tag disabled sparse capability is not all zero/nil"
    fi
    if grep -q '^CASE .* status=FAIL' "$out"; then bad "$tag reported a FAIL case"; fi
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|Bind operation failed|UnmapMemoryDma' "$err" "$log" 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context|Bind operation failed|UnmapMemoryDma' "$err" "$log" 2>/dev/null | head -5
    fi
}

# 1) default logged run (sparse textures off)
LOG="$WORK/default.log" OUT="$WORK/default.out" ERR="$WORK/default.err"
rm -f "$LOG" "$OUT" "$ERR"
env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$LOG" \
    "$ROOT/auto/bin/run_timeout.py" 120 "$BIN" > "$OUT" 2> "$ERR"
check_probe default "$OUT" "$ERR" "$LOG" disabled
grep -aq "binary archive .*: added compute:ba_add#" "$LOG" || bad "default log missing binary archive add"
grep -aq "binary archive .*: serialized 1 key(s)" "$LOG" || bad "default log missing binary archive serialize"
grep -aq "newBinaryArchiveWithDescriptor: .*nvmtl_m3_archive.plist -> .*, 1 key(s)" "$LOG" || bad "default log missing binary archive reopen"
grep -aq "newDynamicLibrary: 2 exported function(s)" "$LOG" || bad "default log missing newDynamicLibrary"
grep -aq 'dylib: "call_dyn" extern(s) _Z8dyn_add1i,_Z8dyn_mul3i resolved from 1 module(s)' "$LOG" || bad "default log missing dylib link"
grep -aq 'link: "call_dyn" linked' "$LOG" || bad "default log missing call_dyn linked"
grep -aq 'link: "fp_call" reads a visible function table - 2 table candidate(s)' "$LOG" || bad "default log missing visible table link"
grep -aq "newVisibleFunctionTableWithDescriptor: 2 slot(s)" "$LOG" || bad "default log missing visible function table"
grep -aq "RTBIND visible table setFunction slot 0 <- fp_mul2 id 2" "$LOG" || bad "default log missing visible function table swap"
grep -aq "newHeapWithDescriptor: a sparse heap needs NVMTL_SPARSE_TEXTURES=1" "$LOG" || bad "default log missing sparse heap refusal"
if grep -aq "vk: sparse textures ON" "$LOG"; then bad "default run had sparse textures ON without the env"; fi
if grep -a "FAILED" "$LOG" | grep -vq 'translate fp_call (kernel) FAILED'; then bad "default log has a non-deferred translation failure"; grep -a "FAILED" "$LOG" | grep -v 'translate fp_call (kernel) FAILED' | head -5; fi

# 2) sparse textures enabled (logged)
LOG="$WORK/sparse.log" OUT="$WORK/sparse.out" ERR="$WORK/sparse.err"
rm -f "$LOG" "$OUT" "$ERR"
env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$LOG" NVMTL_SPARSE_TEXTURES=1 \
    "$ROOT/auto/bin/run_timeout.py" 120 "$BIN" > "$OUT" 2> "$ERR"
check_probe sparse "$OUT" "$ERR" "$LOG" enabled
grep -aq "vk: sparse textures ON (queue sparse 1, sparseBinding 1, sparseResidencyImage2D 1)" "$LOG" || bad "sparse log missing sparse textures ON marker"
grep -aq "newHeapWithDescriptor: SPARSE 8388608 bytes" "$LOG" || bad "sparse log missing sparse heap marker"
grep -aq "sparse heap: 256x256 texture, 1 level(s), block 128x128" "$LOG" || bad "sparse log missing sparse texture marker"
if grep -aqE "nvk-reason: [EW] " "$LOG"; then bad "sparse log has NVK error/warning"; grep -aE "nvk-reason: [EW] " "$LOG" | head -5; fi
if grep -aq "FAILED" "$LOG" | grep -vq 'translate fp_call (kernel) FAILED'; then bad "sparse log has a non-deferred translation failure"; grep -a "FAILED" "$LOG" | grep -v 'translate fp_call (kernel) FAILED' | head -5; fi

# 3) quiet run: ordinary app environment (no NVMTL_PROCESS_ENV / log path)
rm -f "$WORK/quiet.log" "$WORK/quiet.out" "$WORK/quiet.err"
env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH -u NVMTL_SPARSE_TEXTURES \
    "$ROOT/auto/bin/run_timeout.py" 120 "$BIN" > "$WORK/quiet.out" 2> "$WORK/quiet.err"
check_probe quiet "$WORK/quiet.out" "$WORK/quiet.err" "$WORK/quiet.log" disabled

if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
