#!/bin/bash
# Build libnvmtl_translate.dylib (Rust AIR->SPIR-V translator) and overlay it into the staged
# NVMTLDriver.bundle. Run after scripts/build_nvmtl_plugin_auto.sh (STAGE points at the staged bundle).
# Usage: build_xlate_auto.sh [--flavor release|debug]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/tmp/nvmtl-build"
FLAVOR=${NVMTL_FLAVOR:-release}
while [ $# -gt 0 ]; do
    case "$1" in
        --flavor) [ $# -ge 2 ] || { echo "STOP: --flavor needs release|debug"; exit 2; }; FLAVOR=$2; shift 2 ;;
        --flavor=*) FLAVOR=${1#*=}; shift ;;
        -h|--help) echo "Usage: build_xlate_auto.sh [--flavor release|debug]"; exit 0 ;;
        *) echo "STOP: unknown argument $1"; exit 2 ;;
    esac
done
case "$FLAVOR" in release|debug) ;; *) echo "STOP: flavor must be release or debug (got '$FLAVOR')"; exit 2 ;; esac
if [ -n "${STAGE:-}" ]; then STAGE_DIR="$STAGE"
elif [ "$FLAVOR" = release ]; then STAGE_DIR="$ROOT/auto/staging"
else STAGE_DIR="$BUILD/debug-stage"; fi
W="$ROOT/src/nullmoth-nvidia-macos-driver/translator/wrapper"
TC="$ROOT/tmp/tc"
[ -x "$TC/bin/cargo" ] || { echo "STOP: Rust toolchain missing at $TC/bin/cargo"; exit 2; }
[ -d "$W" ] || { echo "STOP: translator wrapper missing at $W"; exit 2; }
B="$STAGE_DIR/plugin/NVMTLDriver.bundle"
[ -d "$B/Contents/MacOS" ] || { echo "STOP: staged NVMTLDriver.bundle missing at $B (run build_nvmtl_plugin_auto.sh first)"; exit 2; }
export PATH="$TC/bin:$PATH"
export CARGO_HOME="$TC/cargo" RUSTUP_HOME="$TC/rustup"
export CARGO_TARGET_DIR="$ROOT/tmp/translator-build"
export CARGO_INCREMENTAL=1
mkdir -p "$CARGO_TARGET_DIR"
echo "building translator wrapper (offline, flavor $FLAVOR) ..."
if [ "$FLAVOR" = release ]; then
    cargo build --offline --release --manifest-path "$W/Cargo.toml" > "$ROOT/tmp/translator_wrapper_build.log" 2>&1 || {
      echo "STOP: translator build failed:"; tail -30 "$ROOT/tmp/translator_wrapper_build.log"; exit 4; }
    D="$CARGO_TARGET_DIR/release/libnvmtl_translate.dylib"
else
    cargo build --offline --manifest-path "$W/Cargo.toml" > "$ROOT/tmp/translator_wrapper_build.log" 2>&1 || {
      echo "STOP: translator debug build failed:"; tail -30 "$ROOT/tmp/translator_wrapper_build.log"; exit 4; }
    D="$CARGO_TARGET_DIR/debug/libnvmtl_translate.dylib"
fi
[ -f "$D" ] || { echo "STOP: $D missing"; exit 4; }
cp "$D" "$B/Contents/MacOS/libnvmtl_translate.dylib"
if [ "$FLAVOR" = release ]; then strip -S "$B/Contents/MacOS/libnvmtl_translate.dylib" 2>/dev/null || true; fi
install_name_tool -id @rpath/libnvmtl_translate.dylib "$B/Contents/MacOS/libnvmtl_translate.dylib" 2>/dev/null || true
chmod 755 "$B/Contents/MacOS/libnvmtl_translate.dylib"
codesign --force --deep -s - "$B"
codesign --verify --deep --strict "$B"
# Re-signing the bundle after replacing the translator can change the main binary's ad-hoc signature,
# so refresh the staged plugin hash too (core_regression_test compares the installed binary to it).
shasum -a 256 "$B/Contents/MacOS/NVMTLDriver" | tee "$STAGE_DIR/plugin/NVMTLDriver.sha256"
shasum -a 256 "$B/Contents/MacOS/libnvmtl_translate.dylib" | tee "$STAGE_DIR/plugin/libnvmtl_translate.sha256"
echo "translator staged ($FLAVOR): $B/Contents/MacOS/libnvmtl_translate.dylib"
