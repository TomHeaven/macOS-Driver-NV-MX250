#!/bin/bash
# Refresh auto/status-data.js every 30 seconds for status_panel.html.
# Started at login by ~/Library/LaunchAgents/com.tomheaven.nvauto.status.plist.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
AUTO_DIR=$(cd "$HERE/.." && pwd)
LOG="$AUTO_DIR/logs/status_watch.err.log"
mkdir -p "$AUTO_DIR/logs"
while true; do
    /usr/bin/python3 "$HERE/status_snapshot.py" --js "$AUTO_DIR/status-data.js" >>"$LOG" 2>&1 || true
    sleep 30
done
