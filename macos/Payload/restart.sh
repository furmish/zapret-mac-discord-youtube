#!/bin/sh
set -eu

PLIST=/Library/LaunchDaemons/io.github.furmish.zapretmac.plist
JOB=system/io.github.furmish.zapretmac
BASE='/Library/Application Support/ZapretMac'
PID_FILE=/var/run/zapret-macos.engine.pid
if [ ! -f "$PLIST" ]; then exit 0; fi
WAIT_FILE=/var/run/zapret-macos.waiting
old_owner=
if [ -s "$WAIT_FILE" ]; then read -r old_owner reason < "$WAIT_FILE" || true; fi
OLD_PID=$(/bin/cat "$PID_FILE" 2>/dev/null || true)
/bin/launchctl enable "$JOB"
if /bin/launchctl print "$JOB" >/dev/null 2>&1; then
    /bin/launchctl kickstart -k "$JOB"
else
    /bin/launchctl bootstrap system "$PLIST"
fi

# Ignore markers from the previous generation while kickstart is in flight.
attempt=0
while :; do
    state=0
    /bin/sh "$BASE/status.sh" || state=$?
    case "$state" in
        0) [ "$(/bin/cat "$PID_FILE" 2>/dev/null || true)" != "$OLD_PID" ] && break ;;
        12|13) if read -r owner reason < "$WAIT_FILE" && [ "$owner" != "$old_owner" ]; then break; fi ;;
    esac
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 120 ]; then
        printf '%s\n' 'Запрет: движок не восстановил перехват после перезапуска.' >&2
        exit 1
    fi
    sleep 0.1
done
