#!/bin/bash
# Add applbkl=1 to the USB EFI OpenCore config.plist boot-args (idempotent, with backup).
# Why: WhateverGreen's default APPLBKL_DETECT disables the AppleBacklight patches once a
# discrete GPU (MX250) is visible on PCI; applbkl=1 (APPLBKL_ON) forces them back on so the
# internal panel exposes brightness/linear-brightness and CoreBrightness can control it.
# Usage: sudo bash ~/sys/Nvidia驱动/scripts/apply_bootarg_applbkl.sh [diskXs1]
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "请用 sudo 运行：sudo bash $0 [diskXs1]" >&2; exit 1; }

dev="${1:-}"
if [ -z "$dev" ]; then
    for d in /dev/disk*s1; do
        [ -b "$d" ] || continue
        info=$(diskutil info "$d" 2>/dev/null || true)
        if echo "$info" | grep -q 'Partition Type:.*EFI' && \
           echo "$info" | grep -q 'Device Location:.*External' && \
           echo "$info" | grep -q 'Disk Size:.*209.7 MB'; then
            dev="$d"
            break
        fi
    done
fi
[ -n "$dev" ] || { echo "找不到 USB EFI 分区，请手动传入，例如：sudo bash $0 disk2s1" >&2; exit 1; }
echo "USB EFI 分区：$dev"

if ! mount | grep -q ' on /Volumes/EFI '; then
    diskutil mount "$dev" >/dev/null
fi
CFG=/Volumes/EFI/EFI/OC/config.plist
[ -f "$CFG" ] || { echo "找不到 $CFG" >&2; exit 1; }

KEY=':NVRAM:Add:7C436110-AB2A-4BBB-A880-FE41995C9F82:boot-args'
cur=$(/usr/libexec/PlistBuddy -c "Print $KEY" "$CFG" 2>/dev/null || true)
echo "当前 boot-args: $cur"
case " $cur " in
    *" applbkl=1 "*)
        echo "boot-args 中已包含 applbkl=1，无需修改"
        ;;
    *)
        stamp=$(date +%Y%m%d_%H%M%S)
        backup="$CFG.bak_applbkl_$stamp"
        cp -p "$CFG" "$backup"
        echo "已备份 config.plist -> $backup"
        if [ -n "$cur" ]; then
            /usr/libexec/PlistBuddy -c "Set $KEY $cur applbkl=1" "$CFG"
        else
            /usr/libexec/PlistBuddy -c "Add $KEY string applbkl=1" "$CFG"
        fi
        plutil -lint "$CFG" >/dev/null
        new=$(/usr/libexec/PlistBuddy -c "Print $KEY" "$CFG")
        echo "新的 boot-args: $new"
        case " $new " in
            *" applbkl=1 "*) ;;
            *) echo "写入后校验失败" >&2; exit 1 ;;
        esac
        ;;
esac
sync
diskutil unmount /Volumes/EFI >/dev/null 2>&1 || true
echo "完成。重启后生效（可用 ioreg -r -c AppleBacklightDisplay 查看 IODisplayParameters 是否出现 brightness 键）。"
