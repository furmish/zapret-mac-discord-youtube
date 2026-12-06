#!/bin/sh
set -eu

DATA_ROOT=$1
BASE='/Library/Application Support/ZapretMac'
ANCHOR=com.apple/zapret-macos
TOKEN_FILE=/var/run/zapret-macos.pf-token
KEEPINIT_FILE=/var/db/zapret-macos.keepinit
ENGINE_PID=
WATCHDOG_PID=

case "$DATA_ROOT" in
    /Users/*/'Library/Application Support/ZapretMac') ;;
    *) exit 1 ;;
esac

if [ -s "$KEEPINIT_FILE" ]; then
    /usr/sbin/sysctl -w net.inet.tcp.keepinit=7000 >/dev/null
fi

clear_intercept() {
    /sbin/pfctl -a "$ANCHOR" -F all >/dev/null 2>&1 || true
}

release_pf_token() {
    if [ -s "$TOKEN_FILE" ]; then
        TOKEN=$(/bin/cat "$TOKEN_FILE" 2>/dev/null || true)
        if [ -n "$TOKEN" ]; then /sbin/pfctl -X "$TOKEN" >/dev/null 2>&1 || true; fi
        /bin/rm -f "$TOKEN_FILE"
    fi
}

cleanup() {
    trap - EXIT INT TERM HUP
    clear_intercept
    if [ -n "$WATCHDOG_PID" ]; then kill "$WATCHDOG_PID" >/dev/null 2>&1 || true; fi
    if [ -n "$ENGINE_PID" ]; then kill "$ENGINE_PID" >/dev/null 2>&1 || true; fi
    if [ -n "$WATCHDOG_PID" ]; then wait "$WATCHDOG_PID" >/dev/null 2>&1 || true; fi
    if [ -n "$ENGINE_PID" ]; then wait "$ENGINE_PID" >/dev/null 2>&1 || true; fi
    release_pf_token
}

trap cleanup EXIT INT TERM HUP
clear_intercept
/usr/bin/pkill -9 -x utunws >/dev/null 2>&1 || true

PHYSICAL_IFACE=$(/sbin/route -n get default | /usr/bin/awk '/interface:/{print $2; exit}')
GATEWAY=$(/sbin/route -n get default | /usr/bin/awk '/gateway:/{print $2; exit}')
if [ -z "$PHYSICAL_IFACE" ] || [ -z "$GATEWAY" ]; then exit 1; fi
/sbin/ping -c 1 -t 1 "$GATEWAY" >/dev/null 2>&1 || true
GATEWAY_MAC=$(/usr/sbin/arp -n "$GATEWAY" | /usr/bin/awk '/ at /{print $4; exit}')
case "$GATEWAY_MAC" in
    *:*:*:*:*:*) ;;
    *) exit 1 ;;
esac

gateway6_on_interface() {
    /sbin/route -n get -inet6 default 2>/dev/null | /usr/bin/awk -v iface="$PHYSICAL_IFACE" '
        /gateway:/ {gateway = $2}
        /interface:/ {dev = $2}
        END {if (dev == iface) print gateway}'
}
GATEWAY6=$(gateway6_on_interface)
GATEWAY6_MAC=
if [ -n "$GATEWAY6" ]; then
    /sbin/ping6 -c 1 -W 1000 "$GATEWAY6" >/dev/null 2>&1 || true
    GATEWAY6_MAC=$(/usr/sbin/ndp -n "$GATEWAY6" 2>/dev/null | /usr/bin/awk -v iface="$PHYSICAL_IFACE" '
        $3 == iface && $2 ~ /^([[:xdigit:]]{1,2}:){5}[[:xdigit:]]{1,2}$/ {print $2; exit}')
fi

STRATEGY=$(/usr/bin/tr -d '[:space:]' <"$DATA_ROOT/selected-strategy" 2>/dev/null || true)
if ! printf '%s\n' "$STRATEGY" | /usr/bin/grep -Eq '^general(-[a-z0-9]+)*$' || [ ! -f "$BASE/strategies/$STRATEGY.conf.in" ]; then
    STRATEGY=general-simple-fake
fi

if [ -L "$DATA_ROOT" ] || [ -L "$DATA_ROOT/lists" ] || [ ! -d "$DATA_ROOT/lists" ]; then exit 1; fi
RUNTIME_LISTS="$BASE/lists"
/bin/mkdir -p "$RUNTIME_LISTS"
for NAME in list-general.txt list-general-user.txt list-google.txt list-exclude.txt list-exclude-user.txt ipset-all.txt ipset-exclude.txt ipset-exclude-user.txt; do
    SOURCE_LIST="$DATA_ROOT/lists/$NAME"
    if [ -L "$SOURCE_LIST" ] || [ ! -f "$SOURCE_LIST" ]; then exit 1; fi
    /usr/bin/install -m 0644 "$SOURCE_LIST" "$RUNTIME_LISTS/$NAME"
done
/usr/sbin/chown -R root:wheel "$RUNTIME_LISTS"
/bin/chmod 755 "$RUNTIME_LISTS"

IPSET_MODE=$(/usr/bin/tr -d '[:space:]' <"$DATA_ROOT/ipset-mode" 2>/dev/null || true)
case "$IPSET_MODE" in
    loaded) IPSET="$RUNTIME_LISTS/ipset-all.txt" ;;
    any) IPSET="$BASE/ipset-any.txt" ;;
    *) IPSET="$BASE/ipset-none.txt" ;;
esac

WS_MODE=$(cat "$DATA_ROOT/youtube-ws" 2>/dev/null || true)
case "$WS_MODE" in disabled|ws-fake|ws-disorder|ws-disorder2) ;; *) WS_MODE=ws-disorder ;; esac
if [ "$WS_MODE" != disabled ]; then export ZAPRET_OBSERVE_TLS=1; fi
GAME_MODE=$(cat "$DATA_ROOT/game-filter" 2>/dev/null || true)
GAME_TCP=12
GAME_UDP=12
case "$GAME_MODE" in tcp|all) GAME_TCP=$(/bin/sh "$BASE/game-ports.sh" "$DATA_ROOT/game-ports-tcp") ;; esac
case "$GAME_MODE" in udp|all) GAME_UDP=$(/bin/sh "$BASE/game-ports.sh" "$DATA_ROOT/game-ports-udp") ;; esac
/bin/sh "$BASE/render-profile.sh" "$BASE" "$RUNTIME_LISTS" "$IPSET" "$STRATEGY" "$WS_MODE" "$GAME_TCP" "$GAME_UDP" > /var/run/zapret-macos.conf


# Both logs only grow, and every strategy change restarts the engine, so
# drop the oldest history once a log gets large. Rewrite each file in
# place: launchd holds an append descriptor on zapret.log, and replacing
# the file would send its later writes to an unlinked inode.
for LOG in "$BASE/engine.log" "$BASE/zapret.log"; do
    SIZE=$(/usr/bin/stat -f %z "$LOG" 2>/dev/null || echo 0)
    if [ "$SIZE" -gt 1048576 ]; then
        TAIL=$(/usr/bin/tail -c 262144 "$LOG" 2>/dev/null) &&
            printf '%s\n' "$TAIL" > "$LOG"
    fi
done
unset TAIL

export ZAPRET_IFACE="$PHYSICAL_IFACE"
export ZAPRET_GATEWAY_MAC="$GATEWAY_MAC"
export ZAPRET_GATEWAY6_MAC="$GATEWAY6_MAC"
export ZAPRET_UTUN_UNIT=51
"$BASE/bin/utunws" @/var/run/zapret-macos.conf >>"$BASE/engine.log" 2>&1 &
ENGINE_PID=$!

I=0
while ! /sbin/ifconfig utun50 >/dev/null 2>&1; do
    I=$((I + 1))
    if ! kill -0 "$ENGINE_PID" 2>/dev/null || [ "$I" -gt 100 ]; then exit 1; fi
    sleep 0.1
done
/sbin/ifconfig utun50 10.77.0.1 10.77.0.2 netmask 255.255.255.255 up
"$BASE/watchdog.sh" $$ "$ENGINE_PID" &
WATCHDOG_PID=$!

if /sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q '^Status: Disabled'; then
    TOKEN=$(/sbin/pfctl -E 2>&1 | /usr/bin/awk '/Token :/ { print $3 }')
    if [ -n "$TOKEN" ]; then /bin/echo "$TOKEN" >"$TOKEN_FILE"; fi
fi

PF_TCP="80,443,2053,2083,2087,2096,8443,$(printf '%s' "$GAME_TCP" | tr '-' ':')"
PF_UDP="443,19294:19344,50000:50100,$(printf '%s' "$GAME_UDP" | tr '-' ':')"
# Intercept traffic owned by real login accounts only. "> root" also matched
# system daemons on UIDs 1-499, such as mDNSResponder and networkd, which are
# never the target of a bypass strategy. Reinjection does not rely on this
# clause: the engine writes frames through BPF and its own raw sends, neither
# of which is evaluated against this anchor.
write_rules() {
    family=$1
    peer=$2
    printf '%s\n' \
      "pass out quick route-to (utun50 $peer) $family proto tcp from any to any port {$PF_TCP} user { >= 500 } no state" \
      "pass out quick route-to (utun50 $peer) $family proto udp from any to any port {$PF_UDP} user { >= 500 } no state"
}
if [ -n "$GATEWAY6_MAC" ]; then
    /sbin/ifconfig utun50 inet6 fd77:7a70:7265::1 fd77:7a70:7265::2 prefixlen 128 alias
fi
{
    write_rules inet 10.77.0.2
    if [ -n "$GATEWAY6_MAC" ]; then write_rules inet6 fd77:7a70:7265::2; fi
} | /sbin/pfctl -a "$ANCHOR" -f -

# The gateway MAC and interface are captured once and baked into the pf
# rules and the engine environment, so they cannot be updated in place.
# Both exits below are deliberate failures: the plist sets KeepAlive with
# SuccessfulExit=false, so a non-zero status is what makes launchd rebuild
# the whole setup. Leaving either path as a success would silently keep
# routing through a stale gateway after the network changed.
# A clean stop goes through stop.sh, which disables the job first, so
# these restarts never fight an intentional shutdown.
while kill -0 "$ENGINE_PID" 2>/dev/null; do
    sleep 2
    CURRENT_IFACE=$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/interface:/{print $2; exit}')
    CURRENT_GATEWAY=$(/sbin/route -n get default 2>/dev/null | /usr/bin/awk '/gateway:/{print $2; exit}')
    if [ "$CURRENT_IFACE" != "$PHYSICAL_IFACE" ] || [ "$CURRENT_GATEWAY" != "$GATEWAY" ] || [ "$(gateway6_on_interface)" != "$GATEWAY6" ]; then exit 1; fi
done
exit 1
