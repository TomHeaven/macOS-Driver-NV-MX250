#!/bin/bash
# Pre-boot phase: build -> validate staging -> backup known-good -> install -> AuxKC -> reboot (or inline test).
# Usage: run_preboot.sh [job-id-or-file]
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

[ -e "$STATE/PAUSE" ] && [ "${FORCE:-0}" != 1 ] && die "automation paused ($STATE/PAUSE); run: $BIN/nvauto resume"
if [ -e "$STATE/pending_reboot" ] && [ "${FORCE:-0}" != 1 ]; then
    die "previous job '$(cat "$STATE/pending_reboot")' did not reach post-boot completion; inspect $RESULTS, then run: $BIN/nvauto retry (or rollback-known-good)"
fi

JOB_FILE=""
if [ $# -ge 1 ] && [ -n "$1" ]; then
    if [ -f "$PENDING/$1.job" ]; then JOB_FILE="$PENDING/$1.job"
    elif [ -f "$PENDING/$1" ]; then JOB_FILE="$PENDING/$1"
    elif [ -f "$1" ]; then JOB_FILE="$1"
    else die "unknown job: $1"; fi
else
    JOB_FILE=$(ls -1 "$PENDING"/*.job 2>/dev/null | head -1 || true)
    [ -n "$JOB_FILE" ] || die "no pending jobs in $PENDING"
fi

load_job "$JOB_FILE"
log "preboot job=$JOB_ID mode=$JOB_MODE"

# Attempt limit (protects against reboot storms).
attempts_file="$STATE/attempts_$JOB_ID"
attempts=$(( $(cat "$attempts_file" 2>/dev/null || echo 0) + 1 ))
[ "$attempts" -le "$JOB_MAX_BOOTS" ] || die "job $JOB_ID exceeded JOB_MAX_BOOTS=$JOB_MAX_BOOTS"
atomic_write "$attempts_file" "$attempts"
log "attempt $attempts/$JOB_MAX_BOOTS"

# Fresh staging for this job.
rm -rf "$STAGE"
mkdir -p "$STAGE/kexts" "$STAGE/nvmtl" "$STAGE/plugin" "$STAGE/usb-efi"

# 1. Build (userland, from repo root; must populate $STAGE if it installs anything).
cd "$ROOT"
if [ -n "$JOB_BUILD" ]; then
    log "build: $JOB_BUILD"
    if ! env -u SUDO_USER ROOT="$ROOT" AUTO="$AUTO" STAGE="$STAGE" bash -c "$JOB_BUILD"; then
        die "build failed; nothing installed and no reboot"
    fi
else
    log "no JOB_BUILD command (job must pre-populate staging? continuing)"
fi

# 2. Validate staged artifacts.
for k in $JOB_KEXT; do
    case "$k" in NVRMLegacy|NVAccel) ;; *) die "kext not allowed for auto-install: $k";; esac
    [ -d "$STAGE/kexts/$k.kext" ] || die "staged kext missing: $STAGE/kexts/$k.kext"
    codesign -v --strict "$STAGE/kexts/$k.kext" || die "staged kext signature invalid: $k"
done
if [ "$JOB_NVK" = 1 ]; then
    [ -f "$STAGE/nvmtl/libvulkan_nouveau.dylib" ] || die "staged legacy NVK missing"
fi
if [ "$JOB_PLUGIN" = 1 ]; then
    [ -d "$STAGE/plugin/NVMTLDriver.bundle" ] || die "staged NVMTLDriver.bundle missing"
fi
if [ "$JOB_SYNC_USB_EFI" = 1 ]; then
    [ -d "$STAGE/usb-efi/EFI/OC" ] || die "staged USB EFI OC dir missing: $STAGE/usb-efi/EFI/OC"
fi

helper_ready || die "root helper not installed/authorized; run once: sudo bash $AUTO/install_root_helper.sh"

# 3. Backup the current working installation before touching it.
helper_run backup-known-good || log "WARNING: backup-known-good failed (continuing)"

# 4. Install.
for k in $JOB_KEXT; do
    helper_run install-kext "$k" || die "install-kext $k failed"
done
if [ "$JOB_NVK" = 1 ]; then
    helper_run install-nvk || die "install-nvk failed"
fi
if [ "$JOB_PLUGIN" = 1 ]; then
    helper_run install-plugin || die "install-plugin failed"
fi
if [ "$JOB_REBUILD_AUXKC" = 1 ]; then
    helper_run apply-auxkc || die "apply-auxkc failed; nothing rebooted"
fi
if [ "$JOB_SYNC_USB_EFI" = 1 ]; then
    helper_run sync-usb-efi || die "sync-usb-efi failed"
fi

# 5. Mark current job; keep a copy of its descriptor.
cp "$JOB_FILE" "$STATE/current.job"
atomic_write "$STATE/current" "$JOB_ID"
mkdir -p "$RESULTS/$JOB_ID"
{
    echo "job_id=$JOB_ID"
    echo "job_file=$JOB_FILE"
    echo "started=$(date '+%Y-%m-%d %H:%M:%S')"
    echo "attempt=$attempts"
    echo "job_mode=$JOB_MODE"
    echo "reboot=$JOB_REBOOT"
    echo "notes=$JOB_NOTES"
} > "$RESULTS/$JOB_ID/preboot.txt"
cp "$JOB_FILE" "$RESULTS/$JOB_ID/job.job"

if [ "$JOB_REBOOT" = 1 ]; then
    atomic_write "$STATE/pending_reboot" "$JOB_ID"
    atomic_write "$STATE/phase" "post"
    rm -f "$PENDING/$JOB_ID.job"
    cp "$JOB_FILE" "$DONE/$JOB_ID.job" 2>/dev/null || true
    log "installed; rebooting now (post-boot agent will run job $JOB_ID)"
    sync
    exec sudo -n "$ROOT_HELPER" reboot
else
    atomic_write "$STATE/phase" "inline"
    rm -f "$PENDING/$JOB_ID.job"
    cp "$JOB_FILE" "$DONE/$JOB_ID.job" 2>/dev/null || true
    log "no-reboot job: running post-boot phase inline"
    exec "$BIN/postboot.sh" --inline
fi
