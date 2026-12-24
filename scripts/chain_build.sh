#!/bin/bash
# chain_build.sh: unattended continuation of the legacy-NVK toolchain build after LLVM 22.1.8 + Clang finishes.
# Waits for the LLVM install, then builds SPIRV-Tools (resume), SPIRV-LLVM-Translator 22.1.9, and finally the legacy NVK.
# Logs under tmp/tc/chain-*.log; prints CHAIN_DONE or CHAIN_FAILED <step>.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TC=$ROOT/tmp/tc
S=$TC/src
LOG=$TC/chain.log
: > "$LOG"
say() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }
export PATH="$TC/bin:$TC/rusttools/bin:$TC/llvm22/bin:$TC/spirv-translator/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export RUSTUP_HOME="$TC/rustup" CARGO_HOME="$TC/cargo" LIBCLANG_PATH="$TC/llvm22/lib"
export PKG_CONFIG_PATH="$TC/spirv/lib/pkgconfig:$TC/spirv-translator/lib/pkgconfig:$TC/sysroot/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

say "waiting for LLVM 22 install and cbindgen"
until [ -x "$TC/llvm22/bin/llvm-config" ] && [ -f "$TC/llvm22/lib/libclang-cpp.dylib" ] && [ -x "$TC/rusttools/bin/cbindgen" ] && [ -x "$TC/rusttools/bin/bindgen" ]; do sleep 15; done
while pgrep -f 'ninja .*llvm22-build' >/dev/null 2>&1; do sleep 10; done
sleep 5
say "LLVM ready: $("$TC/llvm22/bin/llvm-config" --version)"
ls "$TC/llvm22/lib" | grep -E '^lib(LLVM|clang-cpp|clang\.dylib|libclang)' | tee -a "$LOG"

say "step 1: SPIRV-Tools build+install"
cmake --build "$TC/spirv-tools-build" -j 6 > "$TC/chain-spirv.log" 2>&1 && cmake --install "$TC/spirv-tools-build" >> "$TC/chain-spirv.log" 2>&1
rc=$?; say "SPIRV-Tools rc=$rc"; [ $rc = 0 ] || { say CHAIN_FAILED spirv-tools; exit 1; }
[ -f "$TC/spirv/lib/pkgconfig/SPIRV-Tools.pc" ] || { say CHAIN_FAILED spirv-tools-pc; exit 1; }

say "step 2: SPIRV-LLVM-Translator 22.1.9 configure+build+install"
rm -rf "$TC/spirv-translator-build"
cmake -S "$S/SPIRV-LLVM-Translator-22.1.9" -B "$TC/spirv-translator-build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$TC/spirv-translator" \
  -DLLVM_DIR="$TC/llvm22/lib/cmake/llvm" \
  -DLLVM_EXTERNAL_SPIRV_HEADERS_SOURCE_DIR="$S/SPIRV-Headers-5c6004e758e0c80185ef2cee93ae5c10fa342a5b" \
  -DLLVM_SPIRV_INCLUDE_TESTS=OFF -DLLVM_SPIRV_BUILD_EXTERNAL=YES \
  > "$TC/chain-translator.log" 2>&1 && \
  cmake --build "$TC/spirv-translator-build" -j 6 >> "$TC/chain-translator.log" 2>&1 && \
  cmake --install "$TC/spirv-translator-build" >> "$TC/chain-translator.log" 2>&1
rc=$?; say "translator rc=$rc"; [ $rc = 0 ] || { tail -20 "$TC/chain-translator.log" | tee -a "$LOG"; say CHAIN_FAILED translator; exit 1; }
[ -f "$TC/spirv-translator/lib/pkgconfig/LLVMSPIRVLib.pc" ] || { say CHAIN_FAILED translator-pc; exit 1; }
grep -E '^Version:' "$TC/spirv-translator/lib/pkgconfig/LLVMSPIRVLib.pc" | tee -a "$LOG"

say "step 3: legacy NVK (Mesa 90a959eb + 3.1 chain + nvk-legacy-rm)"
rm -rf "$TC/nvk-legacy-out"
nice -n 5 bash "$ROOT/scripts/build_legacy_nvk.sh" "$TC/nvk-legacy-out" > "$TC/chain-nvk.log" 2>&1
rc=$?; say "nvk rc=$rc"; [ $rc = 0 ] || { tail -25 "$TC/chain-nvk.log" | tee -a "$LOG"; say CHAIN_FAILED nvk; exit 1; }
[ -f "$TC/nvk-legacy-out/libvulkan_nouveau.dylib" ] || { say CHAIN_FAILED nvk-output; exit 1; }
say "NVK built: $(shasum -a 256 "$TC/nvk-legacy-out/libvulkan_nouveau.dylib" | cut -d' ' -f1) $(stat -f %z "$TC/nvk-legacy-out/libvulkan_nouveau.dylib") bytes"
say CHAIN_DONE
