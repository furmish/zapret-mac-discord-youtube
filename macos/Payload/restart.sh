#!/bin/sh
set -eu

PLIST=/Library/LaunchDaemons/io.github.flowseal.zapretmac.plist
JOB=system/io.github.flowseal.zapretmac
BASE='/Library/Application Support/ZapretMac'
PID_FILE=/var/run/zapret-macos.engine.pid
if [ ! -f "$PLIST" ]; then exit 0; fi
OLD_PID=$(/bin/cat "$PID_FILE" 2>/dev/null || true)
/bin/launchctl enable "$JOB"
if /bin/launchctl print "$JOB" >/dev/null 2>&1; then
    /bin/launchctl kickstart -k "$JOB"
else
    /bin/launchctl bootstrap system "$PLIST"
fi

# Return success only when the replacement engine has configured PF.
attempt=0
while [ "$(/bin/cat "$PID_FILE" 2>/dev/null || true)" = "$OLD_PID" ] ||
      ! /bin/sh "$BASE/status.sh"; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 120 ]; then
        printf '%s\n' 'Запрет: движок не восстановил перехват после перезапуска.' >&2
        exit 1
    fi
    sleep 0.1
done
