#!/bin/bash
# install_metal_15.sh PKGROOT LEGACY_NVK
# Test #13 (2026-12-22): install the offscreen/Metal userland+accelerator pieces on top of the legacyrm kernel set.
#   * PKGROOT is the extracted NullMoth 3.4.1 driver package (pkgroot/ from nullmoth-nvidia-3.4.1.tar.gz)
#   * LEGACY_NVK is libvulkan_nouveau.dylib built from Mesa 90a959eb + the 3.1 patch chain + nvk-legacy-rm
# Installs (all as root):
#   /Library/Extensions/NVAccel.kext                (macOS 15 build from the package, ad-hoc signed here; package ships it unsigned)
#   /Library/GPUBundles/NVMTLDriver.bundle          (Metal driver plugin + libnvmtl_translate + air runtime, package copy)
#   /Library/GPUBundles/nvmtl/                      (package copy: Vulkan loader, nvk_icd.json, nvrm610.conf; legacy NVK replaces libvulkan_nouveau.dylib)
#   /Library/GPUBundles/nvmtl-allow.txt             (package copy; "*" + armed-only "!WindowServer")
#   aircache/ and spvcache/ under nvmtl (owned by _windowserver, as package/install.sh makes them)
# Then rebuilds the AuxKC with scripts/rebuild_auxkc.sh (which now requires com.nullmoth.NVAccel when the kext is present).
# Run as root: sudo bash scripts/install_metal_15.sh <pkgroot> <legacy libvulkan_nouveau.dylib>
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PKG=${1:?usage: install_metal_15.sh PKGROOT LEGACY_NVK}; NVK=${2:?usage: install_metal_15.sh PKGROOT LEGACY_NVK}
fail() { echo "STOP: $*" >&2; exit 1; }
step() { echo "== $*"; }
[ "$(id -u)" = 0 ] || fail "run as root (sudo)"
[ -d "$PKG/Library/NullMoth/kexts/15/NVAccel.kext" ] || fail "no NVAccel for macOS 15 in $PKG"
[ -d "$PKG/Library/GPUBundles/NVMTLDriver.bundle" ] || fail "no NVMTLDriver.bundle in $PKG"
[ -d "$PKG/Library/GPUBundles/nvmtl" ] || fail "no nvmtl folder in $PKG"
[ -f "$PKG/Library/GPUBundles/nvmtl-allow.txt" ] || fail "no nvmtl-allow.txt in $PKG"
[ -f "$NVK" ] || fail "legacy NVK not found: $NVK"
[ "$(lipo -archs "$NVK")" = "x86_64" ] || fail "legacy NVK is not x86_64"
strings -a "$NVK" | grep -F 'no NVAccel, NVRM or NVRMLegacy service' >/dev/null || fail "NVK lacks the nvk-legacy-rm marker (no NVRMLegacy fallback string)"
LE=/Library/Extensions; GB=/Library/GPUBundles
step "1. NVAccel.kext -> $LE (sign ad hoc)"
rm -rf "$LE/NVAccel.kext"
ditto "$PKG/Library/NullMoth/kexts/15/NVAccel.kext" "$LE/NVAccel.kext" || fail "copy NVAccel.kext"
chown -R root:wheel "$LE/NVAccel.kext" && chmod -R go-w "$LE/NVAccel.kext" || fail "permissions NVAccel.kext"
codesign --force -s - "$LE/NVAccel.kext" || fail "codesign NVAccel.kext"
codesign -v --strict "$LE/NVAccel.kext" || fail "NVAccel signature check"

step "2. GPUBundles (plugin, loader, legacy NVK, allow list)"
mkdir -p "$GB" || fail "mkdir $GB"
rm -rf "$GB/NVMTLDriver.bundle" "$GB/nvmtl"
ditto "$PKG/Library/GPUBundles/NVMTLDriver.bundle" "$GB/NVMTLDriver.bundle" || fail "copy NVMTLDriver.bundle"
ditto "$PKG/Library/GPUBundles/nvmtl" "$GB/nvmtl" || fail "copy nvmtl"
ditto "$PKG/Library/GPUBundles/nvmtl-allow.txt" "$GB/nvmtl-allow.txt" || fail "copy nvmtl-allow.txt"
ditto "$NVK" "$GB/nvmtl/libvulkan_nouveau.dylib" || fail "copy legacy NVK"
codesign --force -s - "$GB/nvmtl/libvulkan_nouveau.dylib" || fail "codesign legacy NVK"
codesign -v --strict "$GB/nvmtl/libvulkan_nouveau.dylib" || fail "legacy NVK signature check"
codesign --verify --deep --strict "$GB/NVMTLDriver.bundle" || fail "NVMTLDriver.bundle seal does not verify"
chown -R root:wheel "$GB/NVMTLDriver.bundle" "$GB/nvmtl" "$GB/nvmtl-allow.txt" || fail "chown GPUBundles"
chmod -R go-w,a+rX "$GB/NVMTLDriver.bundle" "$GB/nvmtl" || fail "chmod GPUBundles"
chmod 644 "$GB/nvmtl-allow.txt" || fail "chmod allow list"
mkdir -p "$GB/nvmtl/aircache" "$GB/nvmtl/spvcache" || fail "mkdir caches"
chown -R _windowserver:wheel "$GB/nvmtl/aircache" "$GB/nvmtl/spvcache" || fail "chown caches"
chmod 0755 "$GB/nvmtl/aircache" "$GB/nvmtl/spvcache" || fail "chmod caches"
echo "   legacy NVK sha256 $(shasum -a 256 "$GB/nvmtl/libvulkan_nouveau.dylib" | cut -d' ' -f1)"

step "3. AuxKC rebuild (includes NVAccel)"
bash "$HERE/rebuild_auxkc.sh" || fail "AuxKC rebuild failed; NVAccel left in $LE but not in the collection (remove it and rerun rebuild_auxkc.sh to roll back)"

step "4. summary"
echo "   kexts:"
kmutil inspect -a x86_64 -A /Library/KernelCollections/AuxiliaryKernelExtensions.kc 2>/dev/null | awk -F'\t' 'NF>=3 && $1 ~ /^com\.(nvidia|nullmoth)/ {print "   " $1 " " $2}'
ls -la "$GB" "$GB/nvmtl" | sed 's/^/   /'
echo "METAL_INSTALLED (NVAccel.kext + GPUBundles + legacy NVK); restart with the USB EFI (boot-args need nvaccel=1, nvrmlchan=1)."
