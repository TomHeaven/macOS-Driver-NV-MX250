#!/bin/bash
# Install/reload the user LaunchAgent that runs the post-boot test phase after auto-login.
# Run as the normal user (no sudo): bash ~/sys/Nvidia驱动/auto/install_launchagent.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DEST_DIR="$HOME/Library/LaunchAgents"
mkdir -p "$DEST_DIR" "$HERE/logs"
uid=$(id -u)
install_one() {
    local label=$1 src=$2 dest="$DEST_DIR/$1.plist"
    cp "$src" "$dest"
    chmod 644 "$dest"
    plutil -lint "$dest" >/dev/null
    launchctl bootout "gui/$uid/$label" 2>/dev/null || true
    launchctl bootstrap "gui/$uid" "$dest"
    launchctl enable "gui/$uid/$label" 2>/dev/null || true
    echo "OK: installed $dest and bootstrapped $label"
    echo "    state: $(launchctl print "gui/$uid/$label" 2>/dev/null | awk -F'= ' '/state =/{print $2; exit}')"
}
install_one com.tomheaven.nvauto "$HERE/com.tomheaven.nvauto.plist"
install_one com.tomheaven.nvauto.status "$HERE/com.tomheaven.nvauto.status.plist"
# Keep the panel awake while automation is installed: an idle display turns off after ~5 min on this
# Hackintosh and waking it can leave the panel black (forced reboots 2026-12-24 07:38 and 13:22).
install_one com.tomheaven.nvauto.display "$HERE/com.tomheaven.nvauto.display.plist"
