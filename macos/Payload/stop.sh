#!/bin/sh

JOB=system/io.github.furmish.zapretmac
ANCHOR=com.apple/zapret-macos
TOKEN_FILE=/var/run/zapret-macos.pf-token
KEEPINIT_FILE=/var/db/zapret-macos.keepinit
CONFIG_FILE=/var/run/zapret-macos.conf
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd) || exit 1
status=0

/bin/launchctl disable "$JOB" >/dev/null || status=1
if /bin/launchctl print "$JOB" >/dev/null 2>&1; then
    /bin/launchctl bootout "$JOB" >/dev/null 2>&1 || true
fi
# Never clear the shared anchor while launchd can still start a new process.
if /bin/launchctl print "$JOB" >/dev/null 2>&1; then
    printf '%s\n' 'Сетевая служба ZapretMac всё ещё загружена.' >&2
    exit 1
fi
/bin/rm -f /var/run/zapret-macos.events /var/run/zapret-macos.waiting /var/run/zapret-macos.ready /var/run/zapret-macos.engine.pid /var/run/zapret-macos.uploads /var/run/zapret-macos.voice /var/run/zapret-macos.voice.peers /var/run/zapret-macos.voice.peers.tmp
/sbin/pfctl -a "$ANCHOR/uploads" -F rules >/dev/null 2>&1 || true
/sbin/pfctl -a "$ANCHOR/voice" -F rules >/dev/null 2>&1 || true
/sbin/pfctl -a "$ANCHOR" -F all >/dev/null 2>&1 || {
    printf '%s\n' 'Не удалось очистить правила PF ZapretMac.' >&2
    status=1
}
for pid in $(/bin/sh "$SCRIPT_DIR/status.sh" --engine-pids); do
    kill -9 "$pid" 2>/dev/null || true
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
while /bin/sh "$SCRIPT_DIR/status.sh" --engine-pids >/dev/null 2>&1 ||
      /sbin/ifconfig utun50 2>/dev/null | /usr/bin/grep -q 'inet 10[.]77[.]0[.]1 --> 10[.]77[.]0[.]2'; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 30 ]; then
        printf '%s\n' 'Движок или туннель ZapretMac всё ещё активен.' >&2
        exit 1
    fi
    /bin/sleep 0.1
done
if /bin/launchctl print "$JOB" >/dev/null 2>&1; then
    printf '%s\n' 'Сетевая служба ZapretMac всё ещё загружена.' >&2
    exit 1
fi
/bin/rm -f "$CONFIG_FILE" || status=1
exit "$status"
