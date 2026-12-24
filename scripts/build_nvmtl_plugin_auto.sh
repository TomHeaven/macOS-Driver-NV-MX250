#!/bin/bash
# Build + ad-hoc sign NVMTLDriver.bundle (Metal plugin) and stage it for nvauto.
# Usage: build_nvmtl_plugin_auto.sh [out-dir]
#
# The plugin source targets the macOS 15/26 SDKs, but this Mac's Command Line Tools carry the macOS 14.4 SDK.
# Missing newer-SDK declarations are supplied at compile time from scripts/nvmtl_sdk14/compat.h, and the macOS 26
# Metal 4 layer (NVMTLMetal4.m, which imports <Metal/MTL4CommandQueue.h>) is replaced by
# scripts/nvmtl_sdk14/NVMTLMetal4_stub.m for the build: Metal 4 is off on macOS 15 anyway (nvmtl_m4_enabled() checks
# that the MTL4 classes exist at run time, and they do not). All other code (Metal 3, MetalFX temporal/denoised/FG
# hooks, NVK integration) is the unmodified source. The bundle is assembled around the built binary from the
# currently installed NVMTLDriver.bundle (Info.plist, translate/air/decoder runtime dylibs, sass cache).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$ROOT/src/nullmoth-nvidia-macos-driver"
SRC="$REPO/plugin"
COMPAT="$ROOT/scripts/nvmtl_sdk14"
BUILD="$ROOT/tmp/nvmtl-build"
OUT=${1:-$BUILD/out}
STAGE=${STAGE:-$ROOT/auto/staging}
INSTALLED=/Library/GPUBundles/NVMTLDriver.bundle

SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX14.4.sdk
[ -d "$SDK" ] || SDK="$(xcrun --show-sdk-path)"
VULKAN_INC="$ROOT/src/mesa-git/include"
[ -f "$VULKAN_INC/vulkan/vulkan_core.h" ] || { echo "STOP: Vulkan headers missing at $VULKAN_INC"; exit 2; }
[ -d "$INSTALLED" ] || { echo "STOP: installed NVMTLDriver.bundle missing at $INSTALLED (bundle template)"; exit 2; }

rm -rf "$BUILD/plugin" "$OUT"
mkdir -p "$BUILD/plugin" "$OUT"
cp -R "$SRC/." "$BUILD/plugin/"
cp "$COMPAT/NVMTLMetal4_stub.m" "$BUILD/plugin/NVMTLMetal4.m"

# Build-only compatibility edits for the macOS 14.4 SDK: properties that only exist in the newer Metal protocols
# being @dynamic would be errors here; @dynamic emits no code, so dropping them changes nothing at run time.
python3 - "$BUILD/plugin" <<'PY'
import sys, os
d = sys.argv[1]
def sub(path, old, new):
    p = os.path.join(d, path)
    s = open(p).read()
    if old not in s:
        raise SystemExit("STOP: build-only compat edit not found in %s: %r" % (path, old[:60]))
    open(p, "w").write(s.replace(old, new, 1))
sub("NVMTLDevice.m", "sparseTileSizeInBytes, supportsPlacementSparse;", "sparseTileSizeInBytes;")
sub("NVMTLObjects.m", "@dynamic sparseBufferTier;\n", "")
sub("NVMTLObjects.m",
    "@dynamic allocatedSize, maxTotalThreadgroupsPerMeshGrid, maxTotalThreadsPerMeshThreadgroup, maxTotalThreadsPerObjectThreadgroup, meshThreadExecutionWidth, objectThreadExecutionWidth, reflection;",
    "@dynamic maxTotalThreadgroupsPerMeshGrid, maxTotalThreadsPerMeshThreadgroup, maxTotalThreadsPerObjectThreadgroup, meshThreadExecutionWidth, objectThreadExecutionWidth;")
sub("NVMTLObjects.m", "@dynamic gpuResourceID;\n", "")
sub("NVMTLObjects.m", "@dynamic allocatedSize, reflection;\n", "")
PY

cd "$BUILD/plugin"
CL=(xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -isysroot "$SDK" -O1 -DNVMTL_RELEASE=1)
"${CL[@]}" -fobjc-arc -Wno-protocol -Wno-incomplete-implementation -I"$VULKAN_INC" -include "$COMPAT/compat.h" \
    -c NVMTLDevice.m -o "$OUT/NVMTLDevice.o" 2> "$OUT/NVMTLDevice.err"
"${CL[@]}" -I"$VULKAN_INC" -c nvmtl_dlss.c -o "$OUT/nvmtl_dlss.o" 2> "$OUT/nvmtl_dlss.err"
"${CL[@]}" -c dlss/elfhost.c -o "$OUT/elfhost.o" 2> "$OUT/elfhost.err"
"${CL[@]}" -c dlss/lnxlibc.c -o "$OUT/lnxlibc.o" 2> "$OUT/lnxlibc.err"
cat "$OUT"/*.err > "$OUT/build.err" || true
[ ! -s "$OUT/NVMTLDevice.err" ] || { echo "STOP: NVMTLDevice.m diagnostics:"; head -20 "$OUT/NVMTLDevice.err"; exit 5; }
xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -isysroot "$SDK" -bundle -o "$OUT/NVMTLDriver" \
    "$OUT/NVMTLDevice.o" "$OUT/nvmtl_dlss.o" "$OUT/elfhost.o" "$OUT/lnxlibc.o" \
    -framework Foundation -framework Metal -framework IOSurface -framework IOKit -framework CoreFoundation -framework MetalFX -liconv \
    2> "$OUT/link.err" || { echo "STOP: link failed:"; cat "$OUT/link.err"; exit 5; }
codesign --force -s - "$OUT/NVMTLDriver"
codesign -v --strict "$OUT/NVMTLDriver"

# Release-build markers and the fix being present.
STR="$OUT/strings.txt"; strings -a "$OUT/NVMTLDriver" > "$STR"
grep -q 'NVMTL_FLAVOR=release' "$STR" || { echo "STOP: missing release flavour marker"; exit 6; }
! grep -q 'NVMTL_FLAVOR=dev' "$STR" || { echo "STOP: dev flavour marker present in a release build"; exit 6; }
for pat in nvmtl-dump-request nvmtl-trace-request nvmtl-noseed nvmtl-passtime-request; do
    ! grep -q -- "$pat" "$STR" || { echo "STOP: dev request name $pat present in a release build"; exit 6; }
done
grep -q 'Microsoft PowerPoint' "$STR" || { echo "STOP: schedule policy fix (Microsoft PowerPoint) missing from the built plugin"; exit 6; }

# Assemble the bundle around the new binary from the installed bundle template.
mkdir -p "$STAGE/plugin"
rm -rf "$STAGE/plugin/NVMTLDriver.bundle"
mkdir -p "$STAGE/plugin/NVMTLDriver.bundle/Contents"
cp "$INSTALLED/Contents/Info.plist" "$STAGE/plugin/NVMTLDriver.bundle/Contents/Info.plist"
cp -R "$INSTALLED/Contents/MacOS" "$INSTALLED/Contents/Resources" "$STAGE/plugin/NVMTLDriver.bundle/Contents/"
rm -rf "$STAGE/plugin/NVMTLDriver.bundle/Contents/_CodeSignature"
cp "$OUT/NVMTLDriver" "$STAGE/plugin/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"
chmod 755 "$STAGE/plugin/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"
codesign --force --deep -s - "$STAGE/plugin/NVMTLDriver.bundle"
codesign --verify --deep --strict "$STAGE/plugin/NVMTLDriver.bundle"
echo "plugin NVMTLDriver sha256 $(shasum -a 256 "$OUT/NVMTLDriver" | cut -d' ' -f1)"
shasum -a 256 "$STAGE/plugin/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" | tee "$STAGE/plugin/NVMTLDriver.sha256"
