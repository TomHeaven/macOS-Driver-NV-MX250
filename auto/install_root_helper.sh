#!/bin/bash
# One-time root setup for the nvauto automation kit:
#   - installs /usr/local/sbin/nvauto-root (restricted helper)
#   - installs /etc/sudoers.d/nvauto allowing user 'tomheaven' to run ONLY that helper without a password
# Run: sudo bash ~/sys/Nvidia驱动/auto/install_root_helper.sh
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "STOP: run with sudo: sudo bash $0" >&2; exit 1; }
SRC="$HERE/root/nvauto-root"
[ -f "$SRC" ] || { echo "STOP: missing $SRC" >&2; exit 1; }
USER_NAME=${SUDO_USER:-tomheaven}
[ "$USER_NAME" = "root" ] && USER_NAME=tomheaven

install -d -m 755 /usr/local/sbin
install -m 755 -o root -g wheel "$SRC" /usr/local/sbin/nvauto-root
tmp=$(mktemp /tmp/nvauto.sudoers.XXXXXX)
printf '%s ALL=(root) NOPASSWD: /usr/local/sbin/nvauto-root *\n' "$USER_NAME" > "$tmp"
chmod 440 "$tmp"; chown root:wheel "$tmp"
if ! /usr/sbin/visudo -cf "$tmp" >/dev/null; then
    rm -f "$tmp"
    echo "STOP: visudo rejected the generated sudoers rule; nothing installed to /etc/sudoers.d" >&2
    exit 1
fi
install -d -m 755 /etc/sudoers.d
install -m 440 -o root -g wheel "$tmp" /etc/sudoers.d/nvauto
rm -f "$tmp"
echo "OK: installed /usr/local/sbin/nvauto-root + /etc/sudoers.d/nvauto for $USER_NAME"
echo "Test as $USER_NAME: sudo -n /usr/local/sbin/nvauto-root check"
