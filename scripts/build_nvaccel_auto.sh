#!/bin/bash
# Build + ad-hoc sign NVAccel.kext (macOS 15, x86_64) and stage it for nvauto.
# Usage: build_nvaccel_auto.sh [build-out-dir]
# Respects STAGE (set by run_preboot.sh); default <repo>/auto/staging.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$ROOT/src/nullmoth-nvidia-macos-driver"
OGKM="$ROOT/src/ogkm-610.57.04"
FLAVOR=${NVMTL_FLAVOR:-release}
OUT_ARG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --flavor) [ $# -ge 2 ] || { echo "STOP: --flavor needs release|debug"; exit 2; }; FLAVOR=$2; shift 2 ;;
        --flavor=*) FLAVOR=${1#*=}; shift ;;
        -h|--help) echo "Usage: build_nvaccel_auto.sh [--flavor release|debug] [out-dir]"; exit 0 ;;
        -*) echo "STOP: unknown option $1"; exit 2 ;;
        *) [ -z "$OUT_ARG" ] || { echo "STOP: multiple out-dir arguments"; exit 2; }; OUT_ARG=$1; shift ;;
    esac
done
case "$FLAVOR" in release|debug) ;; *) echo "STOP: flavor must be release or debug (got '$FLAVOR')"; exit 2 ;; esac
if [ -n "$OUT_ARG" ]; then OUT="$OUT_ARG"
elif [ "$FLAVOR" = release ]; then OUT="$ROOT/work/nvaccel-build-auto"
else OUT="$ROOT/work/nvaccel-build-debug"; fi
if [ -n "${STAGE:-}" ]; then STAGE_DIR="$STAGE"
elif [ "$FLAVOR" = release ]; then STAGE_DIR="$ROOT/auto/staging"
else STAGE_DIR="$ROOT/tmp/nvmtl-build/debug-stage"; fi
if [ "$FLAVOR" = debug ]; then NVDEBUG=1; else NVDEBUG=0; fi

# accel_build.sh reads the RM -D flags from $OGKM/src/nvidia/_out/Darwin_x86_64/compile_cmds.sh. The 610.57.04 source
# snapshot ships without that build output dir; without the file its RMDEFS array is empty and bash 3.2 fails under
# `set -u`. Provide the one define the RM headers need.
mkdir -p "$OGKM/src/nvidia/_out/Darwin_x86_64"
[ -f "$OGKM/src/nvidia/_out/Darwin_x86_64/compile_cmds.sh" ] || \
    printf '%s\n' 'clang -DNV_DARWIN -c dummy.c' > "$OGKM/src/nvidia/_out/Darwin_x86_64/compile_cmds.sh"

cd "$REPO"
OGKM="$OGKM" NVDEBUG="$NVDEBUG" bash build/accel_build.sh "$REPO/kexts/NVRM" "$OUT"
K="$OUT/NVAccel.kext"
codesign --force -s - "$K"
codesign -v --strict "$K"
mkdir -p "$STAGE_DIR/kexts"
rm -rf "$STAGE_DIR/kexts/NVAccel.kext"
ditto "$K" "$STAGE_DIR/kexts/NVAccel.kext"
shasum -a 256 "$STAGE_DIR/kexts/NVAccel.kext/Contents/MacOS/NVAccel" | tee "$STAGE_DIR/kexts/NVAccel.sha256"

echo "flavor $FLAVOR -> $STAGE_DIR/kexts/NVAccel.kext"
