#!/bin/bash
# Restore the machine to its pre-test system state:
#   - disable automation (PAUSE, remove LaunchAgent, remove root helper + sudoers)
#   - remove the NVIDIA test kexts from /Library/Extensions
#   - restore /Library/KernelCollections/AuxiliaryKernelExtensions.kc from
#     /Library/NullMoth/legacyrm/AuxiliaryKernelExtensions.kc.orig
#   - remove /Library/GPUBundles additions (NVMTLDriver.bundle, nvmtl, nvmtl-allow.txt)
# Does NOT modify the internal disk EFI. USB EFI boot-args/Kexts need the separate step documented in README.md.
# Run as the normal user: bash ~/sys/Nvidia驱动/auto/restore_system.sh --yes
source "$(cd "$(dirname "$0")" && pwd)/bin/lib.sh"

[ "${1:-}" = "--yes" ] || {
    echo "This will remove the NVIDIA test driver installation and restore the original AuxKC."
    echo "Re-run with: bash $0 --yes"
    exit 1
}
touch "$STATE/PAUSE"

if helper_ready; then
    helper_run restore-system || die "restore-system failed; system not fully restored"
elif [ "$(id -u)" = 0 ]; then
    bash "$AUTO/root/nvauto-root" restore-system || die "restore-system failed"
else
    die "root helper not installed. Run once with sudo: sudo bash $AUTO/root/nvauto-root restore-system"
fi

# Now remove the automation plumbing itself (LaunchAgent, helper, sudoers).
bash "$AUTO/disable_auto.sh"
log "system restore complete. Reboot when convenient."
