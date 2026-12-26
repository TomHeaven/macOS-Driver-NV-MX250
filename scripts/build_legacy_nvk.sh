#!/bin/bash
# build_legacy_nvk.sh [out-dir]
# Build the legacy-RM NVK (libvulkan_nouveau.dylib) on the MateBook: Mesa 90a959eb (26.3.0-rc3) + NullMoth 3.1
# patch chain + nvk-legacy-rm, with the self-built toolchain under tmp/tc (LLVM 22.1.8, SPIRV-Tools, SPIRV-LLVM-Translator
# 22.1.9, Rust 1.100.1, bindgen 0.72.1, cbindgen 0.29.4, meson 1.13.0, ninja 1.13.2).
# Output: <out-dir>/libvulkan_nouveau.dylib, BUILD.txt, build.log (default out-dir: tmp/tc/nvk-legacy-out).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TC=$ROOT/tmp/tc
OUT=${1:-$TC/nvk-legacy-out}
REPO=$ROOT/src/nullmoth-nvidia-macos-driver
MESA=$ROOT/src/mesa-git
OGKM=$ROOT/src/ogkm-610.57.04
[ -x "$TC/llvm22/bin/llvm-config" ] || { echo "STOP: no LLVM 22 install at $TC/llvm22"; exit 2; }
[ -f "$TC/spirv/lib/pkgconfig/SPIRV-Tools.pc" ] || { echo "STOP: no SPIRV-Tools install at $TC/spirv"; exit 2; }
[ -f "$TC/spirv-translator/lib/pkgconfig/LLVMSPIRVLib.pc" ] || { echo "STOP: no SPIRV-LLVM-Translator install at $TC/spirv-translator"; exit 2; }
[ -x "$TC/rusttools/bin/bindgen" ] || { echo "STOP: no bindgen at $TC/rusttools/bin"; exit 2; }
[ -x "$TC/rusttools/bin/cbindgen" ] || { echo "STOP: no cbindgen at $TC/rusttools/bin"; exit 2; }
export NVK_PATH="$TC/bin:$TC/rusttools/bin:$TC/spirv-translator/bin"
export SDKROOT="$(xcrun --show-sdk-path)"
export PATH="$NVK_PATH:$PATH"
export RUSTUP_HOME="$TC/rustup" CARGO_HOME="$TC/cargo" LIBCLANG_PATH="$TC/llvm22/lib"
export PKG_CONFIG_PATH="$TC/spirv/lib/pkgconfig:$TC/spirv-translator/lib/pkgconfig:$TC/sysroot/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export NVK_SYSROOT="$TC/sysroot"
export NVK_JOBS=${NVK_JOBS:-6}
export NVK_FLOOR=${NVK_FLOOR:-15.0}
export NVK_EXTRA_PATCHES="nvk-legacy-rm nvk-legacy-sync nvk-legacy-ctrl nvk-gpu-util nvk-copy-ce nvk-va-cache${NVK_EXTRA_PATCHES:+ $NVK_EXTRA_PATCHES}"
mkdir -p "$OUT"
bash "$REPO/build/build_nvk.sh" "$MESA" "$OGKM" "$OUT" 3.1
