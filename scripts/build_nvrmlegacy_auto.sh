#!/bin/bash
# Build + ad-hoc sign NVRMLegacy.kext and stage it for nvauto.
# Usage: build_nvrmlegacy_auto.sh [build-out-dir]
# Respects STAGE (set by run_preboot.sh); default <repo>/auto/staging.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$ROOT/src/nullmoth-nvidia-macos-driver"
OGKM="$ROOT/src/ogkm-610.57.04"
OUT=${1:-$ROOT/work/nvrmlegacy-build-auto}
STAGE=${STAGE:-$ROOT/auto/staging}

cd "$REPO"
OGKM="$OGKM" bash build/build_nvrmlegacy.sh kexts "$OUT"
K="$OUT/NVRMLegacy.kext"
codesign --force -s - "$K"
codesign -v --strict "$K"
mkdir -p "$STAGE/kexts"
rm -rf "$STAGE/kexts/NVRMLegacy.kext"
ditto "$K" "$STAGE/kexts/NVRMLegacy.kext"
shasum -a 256 "$STAGE/kexts/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy" | tee "$STAGE/kexts/NVRMLegacy.sha256"
