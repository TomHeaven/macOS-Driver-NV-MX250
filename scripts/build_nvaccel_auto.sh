#!/bin/bash
# Build + ad-hoc sign NVAccel.kext (macOS 15, x86_64) and stage it for nvauto.
# Usage: build_nvaccel_auto.sh [build-out-dir]
# Respects STAGE (set by run_preboot.sh); default <repo>/auto/staging.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$ROOT/src/nullmoth-nvidia-macos-driver"
OGKM="$ROOT/src/ogkm-610.57.04"
OUT=${1:-$ROOT/work/nvaccel-build-auto}
STAGE=${STAGE:-$ROOT/auto/staging}

# accel_build.sh reads the RM -D flags from $OGKM/src/nvidia/_out/Darwin_x86_64/compile_cmds.sh. The 610.57.04 source
# snapshot ships without that build output dir; without the file its RMDEFS array is empty and bash 3.2 fails under
# `set -u`. Provide the one define the RM headers need.
mkdir -p "$OGKM/src/nvidia/_out/Darwin_x86_64"
[ -f "$OGKM/src/nvidia/_out/Darwin_x86_64/compile_cmds.sh" ] || \
    printf '%s\n' 'clang -DNV_DARWIN -c dummy.c' > "$OGKM/src/nvidia/_out/Darwin_x86_64/compile_cmds.sh"

cd "$REPO"
OGKM="$OGKM" bash build/accel_build.sh "$REPO/kexts/NVRM" "$OUT"
K="$OUT/NVAccel.kext"
codesign --force -s - "$K"
codesign -v --strict "$K"
mkdir -p "$STAGE/kexts"
rm -rf "$STAGE/kexts/NVAccel.kext"
ditto "$K" "$STAGE/kexts/NVAccel.kext"
shasum -a 256 "$STAGE/kexts/NVAccel.kext/Contents/MacOS/NVAccel" | tee "$STAGE/kexts/NVAccel.sha256"
