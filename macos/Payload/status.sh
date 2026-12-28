#!/bin/sh
# Exit 0 when interception is ready, 10 when stopped, 11 when incomplete,
# 12 while waiting for a network, 13 while a tunnel is in use.
WAIT_FILE=/var/run/zapret-macos.waiting
PID_FILE=/var/run/zapret-macos.engine.pid
READY_FILE=/var/run/zapret-macos.ready
JOB=system/io.github.furmish.zapretmac
ANCHOR=com.apple/zapret-macos

engine_pids() {
    /usr/bin/pgrep -f '^/Library/Application Support/ZapretMac/bin/utunws( |$)'
}

# Catch orphaned workers after launchd has already removed the job. Restrict
# the watcher match to the installed path and our own runtime arguments.
worker_pids() {
    /usr/bin/pgrep -f '^/Library/Application Support/ZapretMac/bin/(utunws( |$)|network-watch [0-9]+ [0-9]+ /var/run/zapret-macos[.](uploads|voice)( |$))'
}

if [ "${1:-}" = --worker-pids ]; then
    worker_pids
    exit $?
fi
if [ "${1:-}" = --engine-pids ]; then
    engine_pids
    exit $?
fi

pf_ready() {
    /sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q '^Status: Enabled' || return 1
    # The anchor's contents alone do not prove that the main ruleset calls it.
    /sbin/pfctl -sr 2>/dev/null | /usr/bin/grep -Eq '^anchor "com[.]apple/([*]|zapret-macos)"([[:space:]]|$)' || return 1
    rules=$(/sbin/pfctl -a "$ANCHOR" -sr 2>/dev/null) || return 1
    for proto in tcp udp; do
        printf '%s\n' "$rules" | /usr/bin/grep -Eq "route-to .*utun50.*proto $proto " || return 1
    done
}

if [ "${1:-}" = --pf-only ]; then
    pf_ready
    exit $?
fi
if ! job=$(/bin/launchctl print "$JOB" 2>/dev/null); then
    if worker_pids >/dev/null 2>&1; then exit 11; fi
    if /sbin/pfctl -a "$ANCHOR" -sr 2>/dev/null | /usr/bin/grep -q 'route-to .*utun50'; then exit 11; fi
    exit 10
fi
supervisor=$(printf '%s\n' "$job" | /usr/bin/awk '$1=="pid" && $2=="=" {print $3; exit}')
if [ -n "$supervisor" ] && [ ! -e "$READY_FILE" ] && [ -s "$WAIT_FILE" ] &&
   read -r owner reason < "$WAIT_FILE" && [ "$owner" = "$supervisor" ]; then
    case "$reason" in network) exit 12 ;; vpn) exit 13 ;; esac
fi
pid=$(/bin/cat "$PID_FILE" 2>/dev/null) || exit 11
case "$pid" in ''|*[!0-9]*) exit 11 ;; esac
[ "$pid" -gt 1 ] && kill -0 "$pid" 2>/dev/null || exit 11
engine_pids | /usr/bin/grep -qx "$pid" || exit 11
[ -n "$supervisor" ] && [ "$(/bin/ps -p "$pid" -o ppid= | /usr/bin/tr -d '[:space:]')" = "$supervisor" ] || exit 11
[ "$(/bin/cat "$READY_FILE" 2>/dev/null)" = "$pid" ] || exit 11
/sbin/ifconfig utun50 2>/dev/null | /usr/bin/grep -q 'inet 10[.]77[.]0[.]1 --> 10[.]77[.]0[.]2' || exit 11
pf_ready || exit 11
# A network change can revoke readiness during the PF queries.
[ "$(/bin/cat "$READY_FILE" 2>/dev/null)" = "$pid" ] && kill -0 "$pid" 2>/dev/null || exit 11
