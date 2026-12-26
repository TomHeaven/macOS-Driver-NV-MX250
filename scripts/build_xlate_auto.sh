#!/bin/bash
# Build libnvmtl_translate.dylib (Rust AIR->SPIR-V translator) and overlay it into the staged
# NVMTLDriver.bundle. Run after scripts/build_nvmtl_plugin_auto.sh (STAGE points at auto/staging).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAGE="${STAGE:-$ROOT/auto/staging}"
W="$ROOT/src/nullmoth-nvidia-macos-driver/translator/wrapper"
TC="$ROOT/tmp/tc"
[ -x "$TC/bin/cargo" ] || { echo "STOP: Rust toolchain missing at $TC/bin/cargo"; exit 2; }
[ -d "$W" ] || { echo "STOP: translator wrapper missing at $W"; exit 2; }
B="$STAGE/plugin/NVMTLDriver.bundle"
[ -d "$B/Contents/MacOS" ] || { echo "STOP: staged NVMTLDriver.bundle missing at $B (run build_nvmtl_plugin_auto.sh first)"; exit 2; }
export PATH="$TC/bin:$PATH"
export CARGO_HOME="$TC/cargo" RUSTUP_HOME="$TC/rustup"
export CARGO_TARGET_DIR="$ROOT/tmp/translator-build"
# Match the translator crate's [profile.release] incremental = true so a prior CLI build's
# metal2vulkan rlib (and its spirv-tools-sys static library) is reused instead of rebuilt.
export CARGO_INCREMENTAL=1
mkdir -p "$CARGO_TARGET_DIR"
echo "building translator wrapper (offline) ..."
cargo build --offline --release --manifest-path "$W/Cargo.toml" > "$ROOT/tmp/translator_wrapper_build.log" 2>&1 || {
  echo "STOP: translator build failed:"; tail -30 "$ROOT/tmp/translator_wrapper_build.log"; exit 4; }
D="$CARGO_TARGET_DIR/release/libnvmtl_translate.dylib"
[ -f "$D" ] || { echo "STOP: $D missing"; exit 4; }
cp "$D" "$B/Contents/MacOS/libnvmtl_translate.dylib"
strip -S "$B/Contents/MacOS/libnvmtl_translate.dylib" 2>/dev/null || true
install_name_tool -id @rpath/libnvmtl_translate.dylib "$B/Contents/MacOS/libnvmtl_translate.dylib" 2>/dev/null || true
chmod 755 "$B/Contents/MacOS/libnvmtl_translate.dylib"
codesign --force --deep -s - "$B"
codesign --verify --deep --strict "$B"
# Re-signing the bundle after replacing the translator can change the main binary's ad-hoc signature,
# so refresh the staged plugin hash too (core_regression_test compares the installed binary to it).
shasum -a 256 "$B/Contents/MacOS/NVMTLDriver" | tee "$STAGE/plugin/NVMTLDriver.sha256"
shasum -a 256 "$B/Contents/MacOS/libnvmtl_translate.dylib" | tee "$STAGE/plugin/libnvmtl_translate.sha256"
echo "translator staged: $B/Contents/MacOS/libnvmtl_translate.dylib"
