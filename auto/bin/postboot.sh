#!/bin/bash
# Post-boot phase (LaunchAgent at login, or inline for no-reboot jobs):
# wait for readiness -> run tests -> collect logs -> write results -> next action.
# Usage: postboot.sh [--inline]
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"

INLINE=0
[ "${1:-}" = "--inline" ] && INLINE=1

[ -f "$STATE/phase" ] || exit 0
phase=$(cat "$STATE/phase" 2>/dev/null || echo idle)
if [ "$INLINE" = 1 ]; then
    [ "$phase" = "inline" ] || exit 0
else
    [ "$phase" = "post" ] || exit 0
    if [ -e "$STATE/PAUSE" ]; then log "paused; LaunchAgent post-boot skipped"; exit 0; fi
fi

LOCK="$STATE/postboot.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
    oldpid=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
        log "post-boot already running (pid $oldpid)"; exit 0
    fi
    # Stale lock from a previous boot / interrupted agent-triggered reboot: take it over.
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || { log "cannot acquire post-boot lock"; exit 0; }
fi
printf '%s\n' "$$" > "$LOCK/pid"
LOCK_HELD=1
release_lock() { LOCK_HELD=0; rm -rf "$LOCK" 2>/dev/null || true; }
trap 'if [ "${LOCK_HELD:-1}" = 1 ]; then rm -rf "$LOCK" 2>/dev/null || true; fi' EXIT

JOB_ID=$(cat "$STATE/current" 2>/dev/null || true)
[ -n "$JOB_ID" ] || { log "no current job"; exit 0; }
load_job "$STATE/current.job"
RES="$RESULTS/$JOB_ID"
mkdir -p "$RES"
log "postboot job=$JOB_ID inline=$INLINE"

# --- 0.1 Keep the panel awake (display-off / wake-black-screen mitigation) --
# The idle display turns off after ~5 min on this machine even with displaysleep=0, and waking it can
# leave the panel black until a forced reboot (2026-12-24 07:38 and 13:22; TODO 24b). The persistent
# LaunchAgent com.tomheaven.nvauto.display holds caffeinate -d -i -u (PreventUserIdleDisplaySleep);
# if it is not running (older install / agent not loaded) start a detached fallback for this job.
if ! pgrep -x caffeinate >/dev/null 2>&1; then
    log "display guard: caffeinate not running; starting fallback caffeinate -d -i -u"
    (/usr/bin/caffeinate -d -i -u >/dev/null 2>&1 &) || true
    sleep 1
fi

# --- 0. Wait until the system is ready -------------------------------------
if [ "$INLINE" = 0 ]; then
    # Let the GUI session/login settle before tests (auto-login has just completed).
    sleep 3
fi
if [ "$JOB_WAIT_NVACCEL" = 1 ]; then
    bootargs=$(nvram boot-args 2>/dev/null || true)
    if printf '%s' "$bootargs" | grep -q 'nvaccel=1'; then
        log "waiting for debug.nvaccel_headless=1 (up to ${JOB_READY_TIMEOUT}s)"
        end=$((SECONDS + JOB_READY_TIMEOUT))
        while [ "$SECONDS" -lt "$end" ]; do
            [ "$(sysctl -n debug.nvaccel_headless 2>/dev/null || true)" = "1" ] && break
            sleep 2
        done
        [ "$(sysctl -n debug.nvaccel_headless 2>/dev/null || true)" = "1" ] || log "WARNING: debug.nvaccel_headless did not become 1"
    else
        log "boot-args have no nvaccel=1; sleeping 5s instead of waiting for NVAccel"
        sleep 5
    fi
    sleep 2
fi

# --- 0.5 Ensure Wi-Fi is up (command-connect the last known network if needed) ---
wifi_device() {
    local d
    d=$(networksetup -listallhardwareports 2>/dev/null | awk '/Wi-Fi|AirPort/{f=1} f&&/Device:/{print $2; exit}')
    [ -n "$d" ] || d=en0
    printf '%s' "$d"
}
wifi_online() {
    local dev=$1 gw
    [ -n "$(ipconfig getifaddr "$dev" 2>/dev/null || true)" ] || return 1
    gw=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}')
    [ -n "$gw" ] || return 1
    ping -c 1 -t 2 "$gw" >/dev/null 2>&1 || ping -c 1 -t 2 223.5.5.5 >/dev/null 2>&1
}
wifi_current_ssid() {
    networksetup -getairportnetwork "$1" 2>/dev/null | sed -n 's/^Current Wi-Fi Network: //p'
}
wifi_conf_load() {
    WIFI_CONF_SSID=""; WIFI_CONF_PW_B64=""
    [ -f "$AUTO/wifi.env" ] || return 0
    WIFI_CONF_SSID=$(sed -n "s/^WIFI_SSID='\(.*\)'$/\1/p" "$AUTO/wifi.env" 2>/dev/null | head -1)
    WIFI_CONF_PW_B64=$(sed -n "s/^WIFI_PASSWORD_B64='\(.*\)'$/\1/p" "$AUTO/wifi.env" 2>/dev/null | head -1)
}
wifi_stored_password() {  # wifi_stored_password <ssid>
    wifi_conf_load
    [ -n "${WIFI_CONF_PW_B64:-}" ] && [ "$WIFI_CONF_SSID" = "$1" ] || return 1
    printf '%s' "$WIFI_CONF_PW_B64" | /usr/bin/base64 -D 2>/dev/null
}
wifi_associate() {  # wifi_associate <dev> <ssid>
    local dev=$1 ssid=$2 pw="" rc=0 out=""
    if ! pw=$(wifi_stored_password "$ssid"); then
        # Never call `security` from a LaunchAgent by default: the login keychain may be locked after
        # auto-login and `security -w` would pop a SecurityAgent username/password dialog. Passwords
        # for unattended reconnect come from auto/wifi.env; set WIFI_KEYCHAIN_FALLBACK=1 to allow the
        # keychain lookup (manual runs only).
        if [ "${WIFI_KEYCHAIN_FALLBACK:-0}" = 1 ]; then
            pw=$(security find-generic-password -D 'AirPort network password' -a "$ssid" -w 2>/dev/null || true)
        fi
    fi
    if [ -n "$pw" ]; then
        out=$(networksetup -setairportnetwork "$dev" "$ssid" "$pw" 2>&1) || rc=$?
    else
        out=$(networksetup -setairportnetwork "$dev" "$ssid" 2>&1) || rc=$?
    fi
    case "$out" in
        *"not authorized"*|*"must be root"*|*"Must be root"*|*"Error:"*|*"error:"*) rc=1 ;;
    esac
    if [ "$rc" != 0 ] && helper_ready; then
        # networksetup may need admin rights; run through the restricted root helper (password via 0600 file).
        local f="$STAGE/wifi.secret.$$"
        ( umask 077; printf '%s' "$pw" > "$f" )
        if [ -n "$pw" ]; then helper_run wifi-connect "$dev" "$ssid" "$f" >/dev/null 2>&1 || rc=$?
        else helper_run wifi-connect "$dev" "$ssid" >/dev/null 2>&1 || rc=$?; fi
        rm -f "$f"
    fi
    return "$rc"
}
ensure_wifi() {
    [ "$JOB_ENSURE_WIFI" = 1 ] || { log "Wi-Fi check disabled for this job"; return 0; }
    local dev ssid candidates=() attempt
    dev=$(wifi_device)
    if wifi_online "$dev"; then
        ssid=$(wifi_current_ssid "$dev" || true)
        [ -n "$ssid" ] && atomic_write "$STATE/last_wifi" "$ssid"
        log "Wi-Fi online on $dev${ssid:+ ($ssid)}"
        return 0
    fi
    log "Wi-Fi offline on $dev; attempting command reconnect"
    if [ -f "$STATE/last_wifi" ]; then
        ssid=$(head -1 "$STATE/last_wifi" 2>/dev/null || true)
        [ -n "$ssid" ] && candidates+=("$ssid")
    elif [ -n "${WIFI_LAST_SSID:-}" ]; then
        candidates+=("$WIFI_LAST_SSID")
    fi
    wifi_conf_load
    [ -n "$WIFI_CONF_SSID" ] && candidates+=("$WIFI_CONF_SSID")
    [ -n "$JOB_WIFI_SSID" ] && candidates+=("$JOB_WIFI_SSID")
    # Fallback: preferred networks, capped to the first few, skipping duplicates.
    while IFS= read -r line; do
        line=${line#$'\t'}
        [ -n "$line" ] || continue
        case " ${candidates[*]:-} " in *" $line "*) continue;; esac
        candidates+=("$line")
        [ "${#candidates[@]}" -ge 4 ] && break
    done < <(networksetup -listpreferredwirelessnetworks "$dev" 2>/dev/null | tail -n +2)
    [ "${#candidates[@]}" -gt 0 ] || { log "no candidate SSIDs for Wi-Fi reconnect"; return 1; }
    networksetup -setairportpower "$dev" on >/dev/null 2>&1 || true
    for attempt in 1 2 3; do
        for ssid in "${candidates[@]}"; do
            log "Wi-Fi connect attempt $attempt: $ssid"
            wifi_associate "$dev" "$ssid" || true
            for _ in 1 2 3 4 5 6; do
                sleep 2
                if wifi_online "$dev"; then
                    atomic_write "$STATE/last_wifi" "$ssid"
                    log "Wi-Fi reconnected: $ssid"
                    return 0
                fi
            done
        done
        [ "$attempt" = 1 ] && { networksetup -setairportpower "$dev" off >/dev/null 2>&1 || true; sleep 2; networksetup -setairportpower "$dev" on >/dev/null 2>&1 || true; sleep 3; }
    done
    log "WARNING: Wi-Fi reconnect failed (tests continue; agent/network actions will pause)"
    return 1
}
WIFI_OK=1
ensure_wifi || WIFI_OK=0

# --- 1. Collect system state ------------------------------------------------
{
    echo "job_id=$JOB_ID"
    echo "collected=$(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "boottime=$(sysctl -n kern.boottime 2>/dev/null)"
    echo "uptime=$(uptime)"
    echo "nvaccel_headless=$(sysctl -n debug.nvaccel_headless 2>/dev/null || echo '<absent>')"
    echo "bootargs=$(nvram boot-args 2>/dev/null | sed 's/^.*boot-args[[:space:]]*//')"
    echo "display_guard_pid=$(pgrep -x caffeinate 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
} > "$RES/meta.txt"
{
    echo "guard_pid=$(pgrep -x caffeinate 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
    echo "guard_cmd=$(ps -o command= -p "$(pgrep -x caffeinate 2>/dev/null | head -1)" 2>/dev/null || true)"
    echo "screen_locked=$(ioreg -n Root -d1 2>/dev/null | grep -c 'CGSSessionScreenIsLocked"=Yes' || true)"
    echo "display_power=$(ioreg -c IODisplayWrangler -r -d1 2>/dev/null | sed -n 's/.*"CurrentPowerState"=\([0-9]*\).*/\1/p' | head -1)"
    echo "--- pmset assertions (display/sleep) ---"
    pmset -g assertions 2>/dev/null | grep -E "PreventUserIdleDisplaySleep|PreventSystemSleep|PreventUserIdleSystemSleep|UserIsActive|InternalPreventDisplaySleep|caffeinate|delayDisplayOff|Idle sleep preventers" || true
    echo "--- recent display power events ---"
    pmset -g log 2>/dev/null | grep -E "Display is turned (off|on)" | tail -6 || true
} > "$RES/display.txt"
{
    sysctl -a 2>/dev/null | grep -E '^debug\.(nvaccel|nvrm)' || true
    echo "--- pmset ---"
    pmset -g 2>/dev/null || true
} > "$RES/sysctl-pmset.txt"
{
    kmutil showloaded 2>/dev/null | grep -iE 'nvidia|nvrmlegacy|nvaccel|airportitlwm' || true
} > "$RES/showloaded.txt"
ioreg -p IOService -l -w 0 > "$RES/ioreg.txt" 2>/dev/null || true

# --- 2. Run the test --------------------------------------------------------
TEST_RC=0
PASS=0
TEST_NAME="$JOB_TEST"
case "$JOB_TEST" in
    mtlprobe)
        probe="$ROOT/tmp/mtlprobe"
        if [ ! -x "$probe" ]; then
            echo "mtlprobe binary missing at $probe" > "$RES/mtlprobe.txt"
            TEST_RC=127
        else
            rm -f "$RES/nvmtl-probe.log"
            # Legacy RM can leave mtlprobe exiting in the kernel after printing its result; bound its runtime
            # so postboot still collects logs and starts the next automation round.
            NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
                "$BIN/run_timeout.py" "$JOB_TEST_TIMEOUT" "$probe" > "$RES/mtlprobe.txt" 2>&1 || TEST_RC=$?
            if grep -qE "$JOB_PASS_REGEX" "$RES/mtlprobe.txt"; then PASS=1; fi
        fi
        ;;
    custom)
        if [ -z "$JOB_TEST_CMD" ]; then
            echo "JOB_TEST=custom but JOB_TEST_CMD empty" > "$RES/custom-test.txt"
            TEST_RC=2
        else
            ( cd "$ROOT" && env ROOT="$ROOT" AUTO="$AUTO" RES="$RES" bash -c "$JOB_TEST_CMD" ) > "$RES/custom-test.txt" 2>&1 || TEST_RC=$?
            # Pass requires both exit 0 and a line STARTING with the marker: a nested "mtlprobe: RESULT OK"
            # inside a failing test script must not turn the job green (test41 false PASS).
            if [ "$TEST_RC" = 0 ] && grep -qE "^(${JOB_PASS_REGEX})" "$RES/custom-test.txt"; then PASS=1; fi
        fi
        ;;
    none)
        PASS=1
        ;;
    *)
        echo "unknown JOB_TEST=$JOB_TEST" > "$RES/test-error.txt"
        TEST_RC=2
        ;;
esac

# Collect kernel + userland driver logs AFTER the test (so mtlprobe's own messages are included).
# After a reboot the uptime is ~1-2 minutes, so "--last boot" is fast; inline jobs use a short window
# (an inline run happens later in the session, where the whole boot log could be very large).
if [ "$INLINE" = 1 ]; then LOGBOOT=(--last 10m); else LOGBOOT=(--last boot); fi
/usr/bin/log show "${LOGBOOT[@]}" --info --debug --style compact --predicate 'process == "kernel"' \
    > "$RES/kernel.log" 2>/dev/null || true
/usr/bin/log show "${LOGBOOT[@]}" --info --debug --style compact \
    --predicate '(eventMessage CONTAINS[c] "NVMTL" OR eventMessage CONTAINS[c] "NVRMLegacy" OR eventMessage CONTAINS[c] "NVAccel" OR process == "mtlprobe")' \
    > "$RES/userland-nv.log" 2>/dev/null || true

# --- 3. Compact summary.json + human summary.md ----------------------------
export NV_JOB_ID="$JOB_ID" NV_PASS="$PASS" NV_TEST_RC="$TEST_RC" NV_TEST_NAME="$TEST_NAME" \
       NV_ACTION="$JOB_ACTION" NV_NOTES="$JOB_NOTES" NV_RES_DIR="$RES" NV_FAIL_REGEX="$JOB_PASS_REGEX"
/usr/bin/python3 - <<'PY'
import json, os, re, time
res = os.environ["NV_RES_DIR"]
def tail_filter(path, pat, n=30):
    try:
        lines = open(path, errors="ignore").read().splitlines()
    except OSError:
        return []
    rx = re.compile(pat)
    hits = [l[:260] for l in lines if rx.search(l)]
    return hits[-n:]
keys = tail_filter(os.path.join(res, "kernel.log"), r"NVRMLegacy|NVAccel:")
summary = {
    "job_id": os.environ["NV_JOB_ID"],
    "timestamp": time.strftime("%Y-%m-%d %H:%M:%S %z"),
    "test": os.environ["NV_TEST_NAME"],
    "pass": bool(int(os.environ["NV_PASS"])),
    "test_exit": int(os.environ["NV_TEST_RC"]),
    "pass_regex": os.environ["NV_FAIL_REGEX"],
    "action": os.environ["NV_ACTION"],
    "notes": os.environ["NV_NOTES"],
    "result_dir": res,
    "files": sorted(x for x in os.listdir(res)),
    "key_kernel_lines": keys,
}
with open(os.path.join(res, "summary.json"), "w") as f:
    json.dump(summary, f, indent=2, ensure_ascii=False)
md = [f"# Job {summary['job_id']}", "",
      f"- result: {'PASS' if summary['pass'] else 'FAIL'}",
      f"- time: {summary['timestamp']}",
      f"- test: {summary['test']} (exit {summary['test_exit']})",
      f"- action: {summary['action']}",
      f"- notes: {summary['notes']}", "",
      "## key kernel lines"]
md += ["    " + x for x in keys[-20:]] or ["(none)"]
with open(os.path.join(res, "summary.md"), "w") as f:
    f.write("\n".join(md) + "\n")
print("SUMMARY", summary["job_id"], "PASS" if summary["pass"] else "FAIL", "exit", summary["test_exit"])
PY

# --- 4. State cleanup -------------------------------------------------------
atomic_write "$STATE/heartbeat" "$(date +%s)"
rm -f "$STATE/pending_reboot"
atomic_write "$STATE/phase" "idle"
atomic_write "$STATE/last_result" "$JOB_ID"
log "result written: $RES/summary.json"
# The test phase is over: release the lock before any next action, so an agent (or an inline
# submit --run from the agent) can start another post-boot phase without seeing a live lock.
release_lock

# --- 5. Next action ---------------------------------------------------------
case "$JOB_ACTION" in
    stop)
        log "action=stop; leaving session running"
        ;;
    next)
        if [ -e "$STATE/PAUSE" ]; then log "paused; not starting next job"; exit 0; fi
        if [ -n "$(ls -1 "$PENDING"/*.job 2>/dev/null || true)" ]; then
            log "action=next; starting next pending job"
            sleep 3
            "$BIN/run_preboot.sh" || log "next job preboot failed"
        else
            log "action=next but no pending jobs"
        fi
        ;;
    agent)
        if [ -e "$STATE/PAUSE" ]; then log "paused; not launching agent"; exit 0; fi
        if [ "$WIFI_OK" != 1 ]; then
            ensure_wifi || { log "Wi-Fi unavailable; pausing agent loop (leftover results in $RES)"; touch "$STATE/PAUSE"; exit 0; }
            WIFI_OK=1
        fi
        iter=$(cat "$STATE/agent_iterations" 2>/dev/null || echo 0)
        max="${AUTO_MAX_AGENT_ITERATIONS:-5}"
        if [ "$iter" -ge "$max" ]; then
            log "agent iteration cap reached ($iter/$max); stopping"
            exit 0
        fi
        atomic_write "$STATE/agent_iterations" "$((iter + 1))"
        claude_bin="$HOME/.npm-global/bin/claude"
        [ -x "$claude_bin" ] || { log "claude CLI not found at $claude_bin; stopping"; exit 0; }
        [ -x "$BIN/claude_run.sh" ] || { log "claude_run.sh missing; stopping"; exit 0; }
        prompt_file="$PROMPTS/$JOB_AGENT_PROMPT.md"
        [ -f "$prompt_file" ] || prompt_file="$PROMPTS/iterate.md"
        prompt="$(cat "$prompt_file")

CURRENT_JOB_ID=$JOB_ID
RESULT_DIR=$RES
AUTO_DIR=$AUTO
ROOT_DIR=$ROOT
"
        log "action=agent; launching headless claude detached (iteration $((iter + 1))/$max)"
        cd "$ROOT"
        # Detach the agent in its own session so postboot (and an inline `submit --run` caller) returns
        # once the test result is written; otherwise the postboot stays alive for the whole agent run
        # and its lock blocks the agent's own inline next job (found at test42).
        /usr/bin/python3 - "$BIN/claude_run.sh" "$RES/agent.log" "$claude_bin" "$prompt" "$ROOT" <<'PY' || log "failed to launch claude agent"
import os, subprocess, sys
script, log, claude_bin, prompt, root = sys.argv[1:6]
env = dict(os.environ, CLAUDE_BIN=claude_bin)
with open(log, "ab") as f:
    p = subprocess.Popen([script, "-p", "--dangerously-skip-permissions", prompt],
                         stdin=subprocess.DEVNULL, stdout=f, stderr=subprocess.STDOUT,
                         cwd=root, env=env, start_new_session=True, close_fds=True)
print("claude agent pid", p.pid)
PY
        ;;
    *)
        log "unknown action '$JOB_ACTION'; stopping"
        ;;
esac
