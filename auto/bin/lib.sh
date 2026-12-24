#!/bin/bash
# Shared environment + job loading for the nvauto automation kit.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
AUTO="$ROOT/auto"
BIN="$AUTO/bin"
JOBS="$AUTO/jobs"
PENDING="$JOBS/pending"
DONE="$JOBS/done"
STATE="$AUTO/state"
RESULTS="$AUTO/results"
STAGE="$AUTO/staging"
KNOWN="$AUTO/known-good"
LOGS="$AUTO/logs"
PROMPTS="$AUTO/prompts"
ROOT_HELPER=/usr/local/sbin/nvauto-root
export ROOT AUTO BIN JOBS PENDING DONE STATE RESULTS STAGE KNOWN LOGS PROMPTS

mkdir -p "$PENDING" "$DONE" "$STATE" "$RESULTS" "$STAGE" "$LOGS"
# Optional user configuration overrides (AUTO_MAX_AGENT_ITERATIONS, WIFI_LAST_SSID, ...).
[ -f "$AUTO/config.env" ] && source "$AUTO/config.env"
: "${AUTO_MAX_AGENT_ITERATIONS:=5}"

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { printf '[%s] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; exit 1; }

atomic_write() {  # atomic_write <file> <text>
    local f=$1; shift
    mkdir -p "$(dirname "$f")"
    printf '%s\n' "$*" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
}

# Load a job descriptor (bash key=value file) and fill defaults.
load_job() {  # load_job <jobfile>
    local f=$1
    [ -f "$f" ] || die "job file not found: $f"
    JOB_FILE=$f
    # shellcheck disable=SC1090
    source "$f"
    [ -n "${JOB_ID:-}" ] || die "job has no JOB_ID: $f"
    case "$JOB_ID" in *[!A-Za-z0-9._-]*) die "invalid JOB_ID '$JOB_ID'";; esac
    : "${JOB_MODE:=kext}"
    : "${JOB_BUILD:=}"
    : "${JOB_KEXT:=}"
    : "${JOB_NVK:=0}"
    : "${JOB_PLUGIN:=0}"
    : "${JOB_REBUILD_AUXKC:=0}"
    : "${JOB_SYNC_USB_EFI:=0}"
    : "${JOB_REBOOT:=1}"
    : "${JOB_TEST:=mtlprobe}"
    : "${JOB_TEST_TIMEOUT:=90}"
    : "${JOB_TEST_CMD:=}"
    : "${JOB_PASS_REGEX:=RESULT OK}"
    : "${JOB_WAIT_NVACCEL:=1}"
    : "${JOB_READY_TIMEOUT:=120}"
    : "${JOB_ENSURE_WIFI:=1}"
    : "${JOB_WIFI_SSID:=}"
    : "${JOB_ACTION:=stop}"
    : "${JOB_MAX_BOOTS:=2}"
    : "${JOB_AGENT_PROMPT:=iterate}"
    : "${JOB_NOTES:=}"
}

helper_run() {  # run the restricted root helper through sudo -n
    [ -x "$ROOT_HELPER" ] || die "root helper missing: run: sudo bash $AUTO/install_root_helper.sh"
    sudo -n "$ROOT_HELPER" "$@"
}

helper_ready() {
    [ -x "$ROOT_HELPER" ] && sudo -n "$ROOT_HELPER" check >/dev/null 2>&1
}
