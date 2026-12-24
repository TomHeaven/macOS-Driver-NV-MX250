#!/bin/bash
# install_nvrmlegacy_15.sh: install the rebuilt NVRMLegacy.kext (test #15: handle generation for the 387 RM's
# caller-chosen NvRmAlloc hObjectNew) and rebuild/publish the AuxKC.
# Run as root: sudo bash scripts/install_nvrmlegacy_15.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
K=${1:-$HERE/../work/nvrmlegacy-build-test15/NVRMLegacy.kext}
LE=/Library/Extensions
fail() { echo "STOP: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || fail "run with sudo"
[ -d "$K" ] || fail "missing $K"
codesign -v --strict "$K" || fail "kext is not signed: $K"
echo "== installing NVRMLegacy.kext (sha256 $(shasum -a 256 "$K/Contents/MacOS/NVRMLegacy" | cut -d' ' -f1))"
rm -rf "$LE/NVRMLegacy.kext"
ditto "$K" "$LE/NVRMLegacy.kext" || fail "ditto NVRMLegacy.kext"
chown -R root:wheel "$LE/NVRMLegacy.kext" && chmod -R go-w "$LE/NVRMLegacy.kext" || fail "permissions"
codesign -v --strict "$LE/NVRMLegacy.kext" || fail "installed kext signature check"
bash "$HERE/rebuild_auxkc.sh" || fail "AuxKC rebuild failed"
echo "OK - reboot with the USB EFI, wait ~70 s, then run: bash $HERE/run_test15.sh"
