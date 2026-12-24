#!/bin/bash
# Rebuild and publish /Library/KernelCollections/AuxiliaryKernelExtensions.kc from /Library/Extensions
# (same procedure as NullMoth package/install.sh), needed after changing a kext binary in
# /Library/Extensions (scripts/patch_resman_nvlog.py): plain `kmutil load -p` only tries to load the
# old AuxKC copy when the kext is already in the collection.
#
# Builds with `kmutil create --allow-missing-kdk` (works without a KDK; the KDK note applies to
# kmutil install). Keeps every kext the current AuxKC has (Apple-identifier kexts such as
# AppleMobileDevice are passed explicitly with -p when the repository-only build drops them).
# Backs up the old collection once to /Library/NullMoth/legacyrm/AuxiliaryKernelExtensions.kc.orig.
# Needs sudo. Run: sudo bash scripts/rebuild_auxkc.sh
set -uo pipefail
fail() { echo "STOP: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || fail "run with sudo"
KB=/System/Library/KernelCollections/BootKernelExtensions.kc
KS=/System/Library/KernelCollections/SystemKernelExtensions.kc
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
EXT=/Library/Extensions
[ -f "$KB" ] && [ -f "$KS" ] && [ -f "$KC" ] && [ -d "$EXT" ] || fail "missing kernel collections or $EXT"
T=$(mktemp -d /var/tmp/auxkc-rebuild.XXXXXX) || fail "mktemp"
trap 'rm -rf "$T"' EXIT

kmutil inspect -a x86_64 -A "$KC" 2>/dev/null | awk -F'\t' 'NF>=3 && $1 ~ /\./ {print $1 "\t" $3}' > "$T/old.txt"
[ -s "$T/old.txt" ] || fail "cannot list current AuxKC"

build() {  # build <out.kc> [extra kmutil args...]
  local out=$1; shift
  # every kext this kit owns is named explicitly: a repository-only sweep dropped some (e.g. NVDAStartupWeb on
  # 2026-12-22), and Apple-identifier kexts are left out of repository builds as well
  local va=()
  for k in NVDAStartupWeb NVDAResmanWeb NVDAGM100HalWeb NVDAGP100HalWeb NVRMLegacy NVAccel; do
    [ -d "$EXT/$k.kext" ] && va+=(-p "$EXT/$k.kext")
  done
  kmutil create -n aux --volume-root / --allow-missing-kdk -B "$KB" -S "$KS" --repository "$EXT" "${va[@]}" "$@" -A "$out" -z > "$T/kmutil.log" 2>&1
}
ids_of() { kmutil inspect -a x86_64 -A "$1" 2>/dev/null | awk -F'\t' 'NF>=3 && $1 ~ /\./ {print $1}' | sort -u; }
missing_ids() { local f=$T/new.ids; ids_of "$1" > "$f"; comm -23 "$T/old.ids" "$f"; }

awk -F'\t' '{print $1}' "$T/old.txt" | sort -u > "$T/old.ids"

# Update the KextPolicy database BEFORE kmutil create (explicitly approved for this Hackintosh dev machine):
# a changed ad-hoc/unsigned kext CDHash otherwise makes syspolicyd/KextManagerUI treat the kext as an
# unapproved "kext upgrade" as soon as the rebuild flow starts and show the manual "allow in System
# Settings" prompt. Recording the new CDHash and ensuring an allowed kext_policy row exists first makes
# the upgrade appear already approved. Run again after publishing as a final safety net.
KPDB=/var/db/SystemPolicyConfiguration/KextPolicy
sync_kext_policy() {
  [ -f "$KPDB" ] && [ -x /usr/bin/sqlite3 ] || return 0
  for k in NVDAStartupWeb NVDAResmanWeb NVDAGM100HalWeb NVDAGP100HalWeb NVRMLegacy NVAccel; do
    p="$EXT/$k.kext"; [ -d "$p" ] || continue
    id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$p/Contents/Info.plist" 2>/dev/null)
    ch=$(codesign -dvvv "$p" 2>&1 | awk -F= '/^CDHash=/{print $2; exit}')
    [ -n "$id" ] && case "$ch" in
      *[!0-9a-f]*|'') echo "   note: could not read $k CDHash" ;;
      *)
        /usr/bin/sqlite3 "$KPDB" \
          "update kext_load_history_v3 set cdhash='$ch', last_seen=datetime('now') where path='$p' and bundle_id='$id' and ifnull(team_id,'')='';" 2>/dev/null \
          || echo "   note: could not update kext_load_history_v3 for $k"
        /usr/bin/sqlite3 "$KPDB" \
          "insert or ignore into kext_policy (team_id,bundle_id,allowed,developer_name,flags) values (NULL,'$id',1,'Unidentified - $k',0); update kext_policy set allowed=1 where team_id is null and bundle_id='$id';" 2>/dev/null \
          || echo "   note: could not ensure kext_policy allowed row for $k"
        echo "   policy synced: $k CDHash $ch"
        ;;
    esac
  done
}
sync_kext_policy

build "$T/aux.kc" || { tail -15 "$T/kmutil.log" >&2; fail "kmutil create failed; nothing changed"; }
[ -s "$T/aux.kc" ] || fail "kmutil create produced no collection; nothing changed"
LOST=$(missing_ids "$T/aux.kc")
if [ -n "$LOST" ]; then
  echo "repository-only build dropped: $(echo $LOST | tr '\n' ' ')"
  PARGS=()
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    p=$(awk -F'\t' -v i="$id" '$1==i {print $2; exit}' "$T/old.txt")
    [ -d "$p" ] || fail "dropped kext $id has no bundle at '$p'; nothing changed"
    PARGS+=(-p "$p")
  done <<< "$LOST"
  rm -f "$T/aux2.kc"
  build "$T/aux2.kc" "${PARGS[@]}" || { tail -15 "$T/kmutil.log" >&2; fail "second kmutil create failed; nothing changed"; }
  [ -s "$T/aux2.kc" ] || fail "second kmutil create produced no collection; nothing changed"
  LOST2=$(missing_ids "$T/aux2.kc")
  [ -z "$LOST2" ] || fail "new collection still lacks: $(echo $LOST2 | tr '\n' ' '); nothing changed"
  mv -f "$T/aux2.kc" "$T/aux.kc"
fi

kmutil inspect -a x86_64 -A "$T/aux.kc" 2>/dev/null > "$T/new.txt"
for id in com.nvidia.NVDAStartupWeb com.nvidia.web.NVDAResmanWeb com.nvidia.web.NVDAGP100HalWeb com.nvidia.web.NVDAGM100HalWeb com.nullmoth.NVRMLegacy; do
  grep -qF "$id" "$T/new.txt" || fail "$id missing from the new collection; nothing changed"
done
if [ -d "$EXT/NVAccel.kext" ]; then
  grep -qF com.nullmoth.NVAccel "$T/new.txt" || fail "com.nullmoth.NVAccel missing from the new collection; nothing changed"
fi

# Final safety pass: record the new code hashes of the kit's kexts in the kext approval history
# (same as NullMoth package/install.sh). The database is SIP-protected and writable with
# csr-active-config 0x0A43.
sync_kext_policy

mkdir -p /Library/NullMoth/legacyrm && chmod 700 /Library/NullMoth/legacyrm || fail "cannot create backup folder"
if [ ! -f /Library/NullMoth/legacyrm/AuxiliaryKernelExtensions.kc.orig ]; then
  cp -p "$KC" /Library/NullMoth/legacyrm/AuxiliaryKernelExtensions.kc.orig || fail "cannot back up the current AuxKC"
fi
rm -f "$KC.new"
cp "$T/aux.kc" "$KC.new" && chown root:wheel "$KC.new" && chmod 744 "$KC.new" && mv -f "$KC.new" "$KC" || fail "cannot publish the new AuxKC"
echo "AuxKC rebuilt and published:"
kmutil inspect -a x86_64 -A "$KC" 2>/dev/null | awk -F'\t' 'NF>=3 && $1 ~ /^com\.(nvidia|nullmoth)/ {print "   " $1 " " $2}'
echo "OK - reboot the USB EFI now."
