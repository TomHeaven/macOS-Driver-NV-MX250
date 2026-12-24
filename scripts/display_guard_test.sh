#!/bin/bash
# Display keep-awake guard regression (TODO 24b: idle display-off -> black panel -> forced reboot).
#
# The auto-login session's display turns off after ~5 min idle on this Hackintosh (even with displaysleep=0);
# waking it can leave the panel black (2026-12-24 07:38 and 13:22). The automation therefore keeps a
# persistent LaunchAgent com.tomheaven.nvauto.display running `caffeinate -d -i -u` (PreventUserIdleDisplaySleep
# + PreventUserIdleSystemSleep, -u wakes a sleeping panel at start) and postboot.sh starts a fallback if it is missing.
#
# Checks:
#  1) the repo + installed LaunchAgent plist lint and are loaded/running in the Aqua session;
#  2) a caffeinate process with -d -i -u is alive and owns the display assertions;
#  3) the console session is unlocked and the panel is powered on (IODisplayWrangler CurrentPowerState=4);
#     ScreenCap preflight is run through the same python launcher as the visible tests (TCC attributes a
#     directly bash-launched helper to /bin/bash, a platform binary, which is always denied). A denied
#     preflight is reported as an explicit SKIP (visible tests will TCC_SKIP); it is not a display-guard failure;
#  4) a soak window (--soak-seconds, default 120 s) with NO "Display is turned off" event in pmset's log while
#     the panel stays powered on, the session stays unlocked and the guard stays alive.
#  5) postboot.sh and disable_auto.sh wire the guard (syntax + markers).
#
# Exit 0 + "RESULT OK" only if every check passes.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
RES="${RES:-$ROOT/auto/results/current}"
SOAK=120
while [ $# -gt 0 ]; do
    case "$1" in
        --soak-seconds) SOAK="${2:-120}"; shift 2;;
        *) echo "unknown argument: $1" >&2; exit 2;;
    esac
done
mkdir -p "$RES"
fail=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
chk() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }

LABEL=com.tomheaven.nvauto.display
uid=$(id -u)
plist_repo="$ROOT/auto/$LABEL.plist"
plist_inst="$HOME/Library/LaunchAgents/$LABEL.plist"

display_power() {
    ioreg -c IODisplayWrangler -r -d1 2>/dev/null | sed -n 's/.*"CurrentPowerState"=\([0-9]*\).*/\1/p' | head -1
}
screen_locked() {
    local n
    n=$(ioreg -n Root -d1 2>/dev/null | grep -c 'CGSSessionScreenIsLocked"=Yes' || true)
    [ "${n:-0}" -gt 0 ] && echo 1 || echo 0
}
guard_pids() { pgrep -x caffeinate 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
last_off_line() { pmset -g log 2>/dev/null | grep 'Display is turned off' | tail -1 || true; }

echo "== 1. LaunchAgent files and runtime state =="
if [ -f "$plist_repo" ] && plutil -lint "$plist_repo" >/dev/null 2>&1; then ok "repo plist lints: $plist_repo"; else bad "repo plist missing/invalid: $plist_repo"; fi
if [ -f "$plist_inst" ] && plutil -lint "$plist_inst" >/dev/null 2>&1; then ok "installed plist lints: $plist_inst"; else bad "installed plist missing/invalid: $plist_inst (run auto/install_launchagent.sh)"; fi
if grep -q '<string>/usr/bin/caffeinate</string>' "$plist_repo" 2>/dev/null && grep -q '<string>-d</string>' "$plist_repo" 2>/dev/null \
   && grep -q '<string>-i</string>' "$plist_repo" 2>/dev/null && grep -q '<string>-u</string>' "$plist_repo" 2>/dev/null \
   && grep -q '<key>KeepAlive</key>' "$plist_repo" 2>/dev/null && grep -q '<key>RunAtLoad</key>' "$plist_repo" 2>/dev/null; then
    ok "plist runs /usr/bin/caffeinate -d -i -u with RunAtLoad + KeepAlive"
else bad "plist does not run /usr/bin/caffeinate -d -i -u with RunAtLoad + KeepAlive"; fi
lp=$(launchctl print "gui/$uid/$LABEL" 2>/dev/null || true)
if printf '%s' "$lp" | grep -q 'state = running'; then
    lpid=$(printf '%s' "$lp" | awk -F'= ' '/^\t*pid = /{print $2; exit}' | tr -d ' ')
    ok "LaunchAgent $LABEL loaded and running (pid ${lpid:-?})"
    if [ -n "${lpid:-}" ] && printf '%s' "$(guard_pids)" | grep -qw "$lpid"; then ok "LaunchAgent pid $lpid is a live caffeinate"; else bad "LaunchAgent pid ${lpid:-?} not found among caffeinate processes ($(guard_pids))"; fi
else
    bad "LaunchAgent $LABEL is not loaded/running (launchctl print gui/$uid/$LABEL)"
fi

echo "== 2. caffeinate process and power assertions =="
pids=$(guard_pids)
if [ -n "$pids" ]; then ok "caffeinate running (pid $pids)"; else bad "no caffeinate process running"; fi
cmdline=$(ps -o command= -p "$(pgrep -x caffeinate 2>/dev/null | head -1)" 2>/dev/null || true)
case "$cmdline" in
    */caffeinate\ -d\ -i\ -u*) ok "caffeinate command line: $cmdline";;
    *) bad "caffeinate command line lacks -d -i -u: '${cmdline:-<none>}'";;
esac
asserts=$(pmset -g assertions 2>/dev/null || true)
echo "$asserts" | grep -E 'PreventUserIdleDisplaySleep|PreventUserIdleSystemSleep|UserIsActive|InternalPreventDisplaySleep|delayDisplayOff|caffeinate|Idle sleep preventers' | sed 's/^/  /'
if printf '%s\n' "$asserts" | grep -qE '^[[:space:]]*PreventUserIdleDisplaySleep[[:space:]]+[1-9]'; then ok "PreventUserIdleDisplaySleep is held"; else bad "PreventUserIdleDisplaySleep is not held"; fi
if printf '%s\n' "$asserts" | grep -qE 'caffeinate\):.*PreventUserIdleDisplaySleep'; then ok "PreventUserIdleDisplaySleep owned by caffeinate"; else bad "PreventUserIdleDisplaySleep is not owned by caffeinate"; fi
# caffeinate -u declares user activity (it wakes a sleeping panel at start) but does not keep holding a
# UserIsActive assertion; only PreventUserIdleDisplaySleep is required to stay in the assertion list.
if printf '%s\n' "$asserts" | grep -qE 'caffeinate\):.*PreventUserIdleSystemSleep'; then ok "PreventUserIdleSystemSleep owned by caffeinate"; else bad "PreventUserIdleSystemSleep is not owned by caffeinate"; fi

echo "== 3. Visible session state =="
pw=$(display_power)
[ "$pw" = 4 ] && ok "IODisplayWrangler CurrentPowerState=4 (panel on)" || bad "IODisplayWrangler CurrentPowerState=${pw:-?} (expected 4)"
lk=$(screen_locked)
[ "$lk" = 0 ] && ok "console session not locked" || bad "console session is locked (CGSSessionScreenIsLocked=Yes)"
scout=$("$PY" "$ROOT/tools/screencap_io.py" --preflight 2>&1); scrc=$?
if [ "$scrc" = 0 ] && printf '%s' "$scout" | grep -q 'SCREENCAP_PERMISSION=1'; then
    ok "ScreenCap preflight passes via $PY launcher"
else
    # Environment condition for the visible tests, not a display-guard failure: report explicitly (never silently).
    echo "SKIP: ScreenCap preflight denied (rc=$scrc: ${scout:0:120}); visible capture tests will report TCC_SKIP/LOCKED_SKIP"
fi
ff=$(pmset -g log 2>/dev/null | grep -c 'Display is turned off' || true)
fo=$(pmset -g log 2>/dev/null | grep -c 'Display is turned on' || true)
echo "  pmset log: Display off lines=$ff, on lines=$fo; last off: ${baseline_off:-$(last_off_line)}"

echo "== 4. Soak ${SOAK}s with no display-off / lock / guard exit =="
base_off=$(last_off_line)
start=$(date +%s)
off_events=0; bad_polls=0; polls=0
while :; do
    now=$(date +%s)
    el=$((now - start))
    [ "$el" -ge "$SOAK" ] && break
    polls=$((polls + 1))
    pw=$(display_power); lk=$(screen_locked); gp=$(guard_pids)
    cur=$(last_off_line)
    if [ "$cur" != "$base_off" ]; then
        off_events=$((off_events + 1))
        echo "  [t+${el}s] NEW display-off event: $cur"
        base_off="$cur"
    fi
    if [ "$pw" != 4 ] || [ "$lk" != 0 ] || [ -z "$gp" ]; then
        bad_polls=$((bad_polls + 1))
        echo "  [t+${el}s] state: power=${pw:-?} locked=$lk caffeinate='${gp}'"
    fi
    sleep 2
done
el=$(( $(date +%s) - start ))
if [ "$polls" -ge 5 ] && [ "$el" -ge "$SOAK" ]; then ok "soak ran ${el}s (${polls} polls)"; else bad "soak too short (${el}s, ${polls} polls)"; fi
[ "$off_events" = 0 ] && ok "no 'Display is turned off' event during ${el}s soak" || bad "${off_events} display-off event(s) during soak"
[ "$bad_polls" = 0 ] && ok "panel stayed on, session unlocked and guard alive for all ${polls} polls" || bad "${bad_polls}/${polls} polls saw panel off, lock or missing guard"
pw=$(display_power); lk=$(screen_locked); gp=$(guard_pids)
[ "$pw" = 4 ] && ok "post-soak panel power state 4" || bad "post-soak panel power state ${pw:-?}"
[ "$lk" = 0 ] && ok "post-soak session unlocked" || bad "post-soak session locked"
[ -n "$gp" ] && ok "post-soak guard alive (pid $gp)" || bad "post-soak guard gone"

echo "== 5. Harness wiring =="
if bash -n "$ROOT/auto/bin/postboot.sh" 2>/dev/null && grep -q 'display guard: caffeinate not running; starting fallback' "$ROOT/auto/bin/postboot.sh" && grep -q 'display.txt' "$ROOT/auto/bin/postboot.sh"; then
    ok "postboot.sh has the display guard fallback + display.txt state collection"
else bad "postboot.sh missing display guard wiring"; fi
if bash -n "$ROOT/auto/disable_auto.sh" 2>/dev/null && grep -q 'com.tomheaven.nvauto.display' "$ROOT/auto/disable_auto.sh" && grep -q 'com.tomheaven.nvauto.display' "$ROOT/auto/install_launchagent.sh"; then
    ok "install_launchagent.sh installs and disable_auto.sh removes the display agent"
else bad "install/disable scripts do not wire the display agent"; fi
if grep -q 'com.tomheaven.nvauto.display' "$ROOT/auto/install_launchagent.sh"; then :; else bad "install_launchagent.sh missing display agent"; fi

echo
if [ "$fail" = 0 ]; then
    echo "RESULT OK"
    exit 0
fi
echo "RESULT FAIL"
exit 1
