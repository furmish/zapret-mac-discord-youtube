#!/bin/sh

JOB=system/io.github.furmish.zapretmac
ANCHOR=com.apple/zapret-macos
TOKEN_FILE=/var/run/zapret-macos.pf-token
KEEPINIT_FILE=/var/db/zapret-macos.keepinit
CONFIG_FILE=/var/run/zapret-macos.conf
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd) || exit 1
status=0

# bootout can return before launchd finishes tearing down a generation.
# Don't race the supervisor's EXIT trap or a pending KeepAlive restart.
loaded() { /bin/launchctl print "$JOB" >/dev/null 2>&1; }
if loaded || [ -e /Library/LaunchDaemons/io.github.furmish.zapretmac.plist ]; then
    /bin/launchctl disable "$JOB" >/dev/null || status=1
fi
attempt=0
while loaded; do
    if [ "$attempt" -ge 60 ]; then
        printf '%s\n' 'Сетевая служба ZapretMac всё ещё загружена.' >&2
        exit 1
    fi
    if [ $((attempt % 10)) -eq 0 ]; then
        /bin/launchctl bootout "$JOB" >/dev/null 2>&1 || true
    fi
    attempt=$((attempt + 1))
    /bin/sleep 0.1
done
/bin/rm -f /var/run/zapret-macos.events /var/run/zapret-macos.waiting /var/run/zapret-macos.ready /var/run/zapret-macos.engine.pid /var/run/zapret-macos.uploads /var/run/zapret-macos.voice /var/run/zapret-macos.voice.peers /var/run/zapret-macos.voice.peers.tmp
# A concurrent cleanup can already have removed the anchor. Accept an
# empty ruleset, but never report success if unloading left rules behind.
for anchor in "$ANCHOR/uploads" "$ANCHOR/voice" "$ANCHOR"; do
    what=rules
    if [ "$anchor" = "$ANCHOR" ]; then what=all; fi
    flushed=0
    /sbin/pfctl -a "$anchor" -F "$what" >/dev/null 2>&1 && flushed=1
    if rules=$(/sbin/pfctl -a "$anchor" -sr 2>/dev/null); then
        [ -n "$rules" ] || continue
    elif [ "$flushed" = 1 ]; then
        continue
    fi
    printf '%s\n' "Не удалось очистить правила PF ZapretMac ($anchor)." >&2
    status=1
done
workers() { /bin/sh "$SCRIPT_DIR/status.sh" --worker-pids; }
for pid in $(workers); do
    kill -TERM "$pid" 2>/dev/null || true
done

if [ -s "$TOKEN_FILE" ]; then
    TOKEN=$(/bin/cat "$TOKEN_FILE" 2>/dev/null || true)
    # A token from before a reboot (or another PF user releasing it) can be
    # stale while PF is already disabled. That is success: only keep the
    # error when PF is still enabled after the release attempt.
    if [ -n "$TOKEN" ] && ! /sbin/pfctl -X "$TOKEN" >/dev/null 2>&1 &&
       ! /sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q '^Status: Disabled'; then
        printf '%s\n' 'Не удалось снять удержание PF ZapretMac.' >&2
        status=1
    else
        /bin/rm -f "$TOKEN_FILE" || status=1
    fi
fi
if [ -e "$KEEPINIT_FILE" ]; then
    KEEPINIT=$(/bin/cat "$KEEPINIT_FILE" 2>/dev/null || true)
    case "$KEEPINIT" in
        *[!0-9]*|'')
            printf '%s\n' 'Не удалось прочитать исходное значение TCP keepinit.' >&2
            status=1
            ;;
        *)
            if /usr/sbin/sysctl -w "net.inet.tcp.keepinit=$KEEPINIT" >/dev/null; then
                /bin/rm -f "$KEEPINIT_FILE" || status=1
            else
                status=1
            fi
            ;;
    esac
fi

# Give the kernel time to release the tunnel after the engine exits.
attempt=0
while workers >/dev/null 2>&1 ||
      /sbin/ifconfig utun50 2>/dev/null | /usr/bin/grep -q 'inet 10[.]77[.]0[.]1 --> 10[.]77[.]0[.]2'; do
    attempt=$((attempt + 1))
    if [ "$attempt" -eq 10 ]; then
        for pid in $(workers); do
            kill -KILL "$pid" 2>/dev/null || true
        done
    fi
    if [ "$attempt" -ge 30 ]; then
        printf '%s\n' 'Движок или туннель ZapretMac всё ещё активен.' >&2
        exit 1
    fi
    /bin/sleep 0.1
done
if loaded; then
    printf '%s\n' 'Сетевая служба ZapretMac всё ещё загружена.' >&2
    exit 1
fi
/bin/rm -f "$CONFIG_FILE" || status=1
exit "$status"
