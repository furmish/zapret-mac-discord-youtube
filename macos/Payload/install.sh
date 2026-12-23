#!/bin/sh
set -eu

SOURCE=$1
DATA_ROOT=$2
DEST='/Library/Application Support/ZapretMac'
PLIST=/Library/LaunchDaemons/io.github.furmish.zapretmac.plist
LEGACY_PLIST=/Library/LaunchDaemons/io.github.flowseal.zapretmac.plist
LEGACY_JOB=system/io.github.flowseal.zapretmac
ANCHOR=com.apple/zapret-macos
KEEPINIT_FILE=/var/db/zapret-macos.keepinit

case "$DATA_ROOT" in
    /Users/*/'Library/Application Support/ZapretMac') ;;
    *) echo 'invalid user data path'; exit 1 ;;
esac

# Wait for the previous launchd generation before altering its runtime state.
if /bin/launchctl print system/io.github.furmish.zapretmac >/dev/null 2>&1; then
    /bin/launchctl bootout system/io.github.furmish.zapretmac
fi
if /bin/launchctl print system/io.github.furmish.zapretmac >/dev/null 2>&1; then
    echo 'Previous ZapretMac service is still loaded' >&2
    exit 1
fi
# The previous identifier's job must not survive next to the new one.
if /bin/launchctl print "$LEGACY_JOB" >/dev/null 2>&1; then
    /bin/launchctl bootout "$LEGACY_JOB"
fi
if /bin/launchctl print "$LEGACY_JOB" >/dev/null 2>&1; then
    echo 'Previous ZapretMac service is still loaded' >&2
    exit 1
fi
/bin/rm -f "$LEGACY_PLIST"
/sbin/pfctl -a "$ANCHOR" -F all >/dev/null 2>&1 || true
/sbin/pfctl -a "$ANCHOR/uploads" -F rules >/dev/null 2>&1 || true
/sbin/pfctl -a "$ANCHOR/voice" -F rules >/dev/null 2>&1 || true
/bin/rm -f /var/run/zapret-macos.events /var/run/zapret-macos.waiting /var/run/zapret-macos.ready /var/run/zapret-macos.engine.pid /var/run/zapret-macos.uploads /var/run/zapret-macos.voice /var/run/zapret-macos.voice.peers /var/run/zapret-macos.voice.peers.tmp
/bin/mkdir -p "$DEST"
# Keep runtime state that only exists in DEST: the copied lists and the logs
# (launchd appends to zapret.log; run.sh rotates engine.log). A plain
# --delete would empty them on every Start and lose the previous run's log.
/usr/bin/rsync -a --delete --exclude=/lists/ --exclude=/engine.log --exclude=/zapret.log "$SOURCE/" "$DEST/"
/usr/bin/touch "$DEST/ipset-any.txt"
/usr/sbin/chown -R root:wheel "$DEST"
/bin/chmod 755 "$DEST/install.sh" "$DEST/run.sh" "$DEST/restart.sh" "$DEST/stop.sh" "$DEST/test-strategies.sh" "$DEST/update-app.sh" "$DEST/bin/network-watch" "$DEST/bin/utunws" "$DEST/bin/voice-audit"
/usr/bin/sed "s|@DATA_ROOT@|$DATA_ROOT|g" "$DEST/io.github.furmish.zapretmac.plist.in" > "$PLIST"
/usr/sbin/chown root:wheel "$PLIST"
/bin/chmod 644 "$PLIST"
if [ ! -s "$KEEPINIT_FILE" ]; then
    /usr/sbin/sysctl -n net.inet.tcp.keepinit > "$KEEPINIT_FILE"
    /bin/chmod 600 "$KEEPINIT_FILE"
fi
/bin/launchctl enable system/io.github.furmish.zapretmac
I=0
while ! /bin/launchctl bootstrap system "$PLIST"; do
    I=$((I + 1))
    if [ "$I" -gt 10 ]; then
        /bin/sh "$DEST/stop.sh"
        exit 1
    fi
    sleep 0.5
done

I=0
while :; do
    state=0
    /bin/sh "$DEST/status.sh" || state=$?
    case "$state" in 0|12|13) break ;; esac
    I=$((I + 1))
    if [ "$I" -gt 100 ]; then
        /bin/sh "$DEST/stop.sh"
        echo 'utunws did not stay running' >&2
        /usr/bin/tail -40 "$DEST/engine.log" >&2 2>/dev/null || true
        exit 1
    fi
    sleep 0.1
done
