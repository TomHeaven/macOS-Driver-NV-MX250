#!/bin/bash
# Disable automation on this machine (does not remove the NVIDIA test drivers).
# - pauses the job runner
# - unloads and removes the LaunchAgent
# - removes /etc/sudoers.d/nvauto and /usr/local/sbin/nvauto-root (if the helper is still installed)
# Run as the normal user: bash ~/sys/Nvidia驱动/auto/disable_auto.sh
source "$(cd "$(dirname "$0")" && pwd)/bin/lib.sh"
touch "$STATE/PAUSE"
rm -f "$STATE/pending_reboot"
atomic_write "$STATE/phase" "idle"
uid=$(id -u)
launchctl bootout "gui/$uid/com.tomheaven.nvauto" 2>/dev/null || true
launchctl bootout "gui/$uid/com.tomheaven.nvauto.status" 2>/dev/null || true
launchctl bootout "gui/$uid/com.tomheaven.nvauto.display" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.tomheaven.nvauto.plist"
rm -f "$HOME/Library/LaunchAgents/com.tomheaven.nvauto.status.plist"
rm -f "$HOME/Library/LaunchAgents/com.tomheaven.nvauto.display.plist"
# Stop a fallback caffeinate started by postboot.sh (the launchd one is gone after bootout).
pkill -f '^/usr/bin/caffeinate -d -i -u$' 2>/dev/null || true
if helper_ready; then
    sudo -n "$ROOT_HELPER" uninstall-auto || log "WARNING: could not uninstall root helper automatically"
elif [ -x "$ROOT_HELPER" ] || [ -f /etc/sudoers.d/nvauto ]; then
    log "root helper/sudoers still present; remove once with sudo:"
    log "  sudo rm -f /etc/sudoers.d/nvauto /usr/local/sbin/nvauto-root"
fi
log "automation disabled (PAUSE created, LaunchAgent removed)"
log "driver files and results are untouched; to remove the driver installation run: bash $AUTO/restore_system.sh --yes"
